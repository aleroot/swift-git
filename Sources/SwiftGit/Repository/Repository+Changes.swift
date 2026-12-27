import Foundation

/// The state of one path, as `git status` would report it.
public struct StatusEntry: Sendable, Hashable, Identifiable {
    public let path: String
    /// Change recorded in the index and not yet committed (`HEAD` → index).
    public let staged: FileChange?
    /// Change in the working tree not yet staged (index → working tree),
    /// including untracked and conflicted files.
    public let unstaged: FileChange?
    /// For a path with an unresolved merge conflict, how the two sides disagree.
    /// `unstaged` then compares "our" side with the file on disk.
    public let conflict: Conflict?

    public var id: String { path }
    public var isUntracked: Bool { unstaged?.kind == .untracked }
    public var isConflicted: Bool { conflict != nil }
}

public struct Status: Sendable, Hashable {
    public let head: Head
    public let state: RepositoryState
    /// Paths that differ from `HEAD`, sorted by path.
    public let entries: [StatusEntry]

    public var isClean: Bool { entries.isEmpty }
}

extension Repository {
    /// The files that differ between two states, without their line-level
    /// diff: the cheap list to show first. See `patch(for:options:)`.
    public func changes(_ target: DiffTarget, options: DiffOptions = DiffOptions()) throws(GitError) -> [FileChange] {
        try Cancellation.run { () throws(GitError) -> [FileChange] in
            var changes: [FileChange]
            switch target {
            case .commit(let id):
                let commitID = try objects.peel(id, to: .commit)
                let commit = try objects.node(commitID)
                var parentTree: ObjectID?
                // The first commit of a shallow clone is shown as a root commit, as git shows it.
                if let parent = commit.parentIDs.first, !shallowCommits().contains(commitID) {
                    parentTree = try objects.node(parent).treeID
                }
                changes = try differ.changes(from: parentTree, to: commit.treeID)
            case .between(let old, let new):
                changes = try differ.changes(
                    from: try objects.peel(old, to: .tree), to: try objects.peel(new, to: .tree))
            case .staged:
                changes = try differ.changes(from: try tree(ofCommit: nil), to: try readIndex())
            case .unstaged:
                let index = try readIndex()
                changes = Self.changes(try scan(index, options), in: index)
            case .workingTree(let base):
                changes = try workingTreeChanges(since: base, in: try readIndex(), options: options)
            }
            return try options.select(detectRenames(in: filterSubmodules(changes), options: options))
        }
    }

    /// Recheck specific tracked files after a save, without listing the working tree.
    /// Supply exact repository-relative index paths. Directories are not expanded. Repeated
    /// paths count once. Untracked and unchanged files are absent. Results are in path order.
    /// Use `status()` to discover new files, renames, staged edits and changes elsewhere.
    public func unstagedChanges(forTrackedPaths paths: [String]) throws(GitError) -> [FileChange] {
        try Cancellation.run { () throws(GitError) -> [FileChange] in
            guard !paths.isEmpty else { return [] }
            let index = try readIndex()
            var options = DiffOptions()
            options.includeUntracked = false
            let scan = try scanner(options).changes(in: index, trackedPaths: paths)
            return filterSubmodules(Self.changes(scan, in: index))
        }
    }

    /// One set of filesystem lookups for the visible patches. Changes supplied by a
    /// caller may predate another save, so refresh IDs from the bytes used for those hunks.
    private struct PatchContext: Sendable {
        let loader: ContentLoader
        let prefixes: ObjectDatabase.PrefixLookup
        let refreshIDs: Bool

        init(_ repository: Repository, refreshIDs: Bool, snapshot: LooseObjectStore? = nil) {
            var source = repository.contentLoader()
            source.snapshot = snapshot
            loader = source
            prefixes = repository.objects.prefixLookup()
            self.refreshIDs = refreshIDs
        }
    }

    /// The line-level diff of one changed file.
    public func patch(for change: FileChange, options: DiffOptions = DiffOptions()) throws(GitError) -> FilePatch {
        try Cancellation.run { () throws(GitError) -> FilePatch in
            var single = options
            single.maximumDiffSize = .max
            return try patch(for: change, options: single, context: PatchContext(self, refreshIDs: true))
        }
    }

    private func patch(
        for change: FileChange, options: DiffOptions, context: PatchContext
    ) throws(GitError) -> FilePatch {
        var patch: FilePatch
        do throws(GitError) {
            patch = try readPatch(for: change, options: options, context: context)
        } catch {
            // One file that may not be read does not take the others with it.
            guard change.new?.source == .workingTree, error.isAccessDenied, case .io(let path, _) = error,
                let root = layout.workingDirectory, path == FileSystem.join(root, change.path)
            else { throw error }
            patch = FilePatch(change: change, hunks: [], isBinary: true, omission: .unreadable)
        }
        guard patch.omission != .diffTooLarge else { return patch }
        let zero = ObjectID(zeroOfByteCount: objectFormat.byteCount)
        patch.oldAbbreviation = abbreviation(of: patch.change.old.map(\.id) ?? zero, in: context.prefixes)
        patch.newAbbreviation = abbreviation(of: patch.change.new.map(\.id) ?? zero, in: context.prefixes)
        return patch
    }

    private func readPatch(
        for change: FileChange, options: DiffOptions, context: PatchContext
    ) throws(GitError) -> FilePatch {
        let loader = context.loader
        let oldPath = change.oldPath ?? change.path
        // Content that will not be diffed line by line is never loaded. Like git, the `diff`
        // attribute is for files: a symlink's target is always compared as text.
        let isFile = change.old?.mode.kind == .blob || change.new?.mode.kind == .blob
        let isDiffable = isFile ? loader.isDiffable(change.path) : nil
        let size = try max(loader.size(of: change.old, at: oldPath), loader.size(of: change.new, at: change.path))
        guard isDiffable != false, size <= options.maximumFileSize else {
            return FilePatch(
                change: try identified(change, content: nil), hunks: [], isBinary: true,
                omission: isDiffable == false ? nil : .fileTooLarge)
        }

        let old = try loader.bytes(of: change.old, at: oldPath)
        let new = try loader.bytes(of: change.new, at: change.path)
        let changesType = change.old != nil && change.new != nil && change.old?.mode.kind != change.new?.mode.kind
        let isBinary = isDiffable != true && (TextDiff.isBinary(old) || TextDiff.isBinary(new))
        if changesType || !isBinary {
            if TextDiff.exceedsLineLimit(old, options.maximumFileLines)
                || TextDiff.exceedsLineLimit(new, options.maximumFileLines)
            {
                return FilePatch(
                    change: try identified(change, content: new, refresh: context.refreshIDs), hunks: [],
                    isBinary: true, omission: .fileTooLarge)
            }
            // Every byte of a one-sided change appears in its hunk. UTF-8 repair and
            // a missing final newline can only increase the charged size.
            if !changesType, old.isEmpty || new.isEmpty,
                max(old.count, new.count) > max(0, options.maximumDiffSize)
            {
                return FilePatch(change: change, hunks: [], isBinary: true, omission: .diffTooLarge)
            }
        }
        let change = try identified(change, content: new, refresh: context.refreshIDs)
        if let oldKind = change.old?.mode.kind, let newKind = change.new?.mode.kind, oldKind != newKind {
            // A file that changed type is replaced wholesale, never line-matched, and each side
            // is text or not by itself: a binary file can turn into a symlink.
            func isBinary(_ bytes: [UInt8], _ kind: FileMode.Kind) -> Bool {
                let isDiffable = kind == .blob ? isDiffable : nil
                return isDiffable == false || (isDiffable != true && TextDiff.isBinary(bytes))
            }
            let oldIsBinary = isBinary(old, oldKind), newIsBinary = isBinary(new, newKind)
            var patch = FilePatch(
                change: change,
                hunks: (oldIsBinary ? [] : TextDiff.hunks(old: old, new: [], context: 0))
                    + (newIsBinary ? [] : TextDiff.hunks(old: [], new: new, context: 0)),
                isBinary: oldIsBinary || newIsBinary)
            patch.oldSideIsBinary = oldIsBinary
            patch.newSideIsBinary = newIsBinary
            return patch
        }
        let hunks = isBinary ? [] : TextDiff.hunks(old: old, new: new, context: options.contextLines)
        return FilePatch(change: change, hunks: hunks, isBinary: isBinary)
    }

    /// The shortest prefix of `id`, seven characters at least, that names no other object,
    /// like git's `--abbrev=7`. `nil` for a version that was never hashed.
    private func abbreviation(of id: ObjectID?, in prefixes: ObjectDatabase.PrefixLookup) -> String? {
        guard let id else { return nil }
        let hex = id.hex
        var length = 7
        while length < hex.count, let prefix = ObjectIDPrefix(String(hex.prefix(length))),
            (try? prefixes.ids(matching: prefix))?.contains(where: { $0 != id }) == true
        {
            length += 1
        }
        return String(hex.prefix(length))
    }

    /// Fills in an untracked file’s ID or refreshes one from a previous scan.
    /// - Parameter content: the file as git would store it, when already loaded.
    private func identified(
        _ change: FileChange, content: [UInt8]?, refresh: Bool = false
    ) throws(GitError) -> FileChange {
        guard let version = change.new, version.source == .workingTree, version.mode.kind != .gitlink,
            refresh || version.id == nil
        else { return change }
        var id: ObjectID?
        if let content {
            id = ObjectHasher.id(of: .blob, content: content, algorithm: objectFormat)
        } else {
            id = try scanner(DiffOptions()).hash(path: change.path, mode: version.mode)
        }
        var change = change
        change.new = FileVersion(mode: version.mode, id: id, source: version.source)
        return change
    }

    /// Every changed file with its line-level diff. Files are read and compared on several
    /// cores at once.
    public func diff(_ target: DiffTarget, options: DiffOptions = DiffOptions()) throws(GitError) -> Diff {
        try Cancellation.run { () throws(GitError) -> Diff in
            try buildDiff(changes(target, options: options), options: options, refreshIDs: false)
        }
    }

    /// Build patches for a selection from `changes` or `status` without another scan.
    /// Input order determines both display order and the shared diff budget. Working tree
    /// content is read on demand. Refresh the list after saves or index changes.
    public func diff(for changes: [FileChange], options: DiffOptions = DiffOptions()) throws(GitError) -> Diff {
        try Cancellation.run { () throws(GitError) -> Diff in
            try buildDiff(options.select(changes), options: options, refreshIDs: true)
        }
    }

    func buildDiff(
        _ changes: [FileChange], options: DiffOptions, refreshIDs: Bool, snapshot: LooseObjectStore? = nil
    ) throws(GitError) -> Diff {
        guard !changes.isEmpty else { return Diff(patches: []) }
        let context = PatchContext(self, refreshIDs: refreshIDs, snapshot: snapshot)
        let budget = DiffBudget(limit: options.maximumDiffSize, count: changes.count)
        var patches = try Parallel.map(changes.count) { (item) throws(GitError) -> FilePatch in
            guard !budget.isSpent(before: item) else {
                return FilePatch(change: changes[item], hunks: [], isBinary: true, omission: .diffTooLarge)
            }
            let patch = try patch(for: changes[item], options: options, context: context)
            if patch.omission == .diffTooLarge {
                // Early rejection above implies the limit is smaller than a buffer.
                budget.spend(max(0, options.maximumDiffSize) + 1, on: item)
            } else {
                budget.spend(patch.textSize, on: item)
            }
            return patch
        }
        // Which files are left out depends on their order alone, not on which were done first.
        for item in budget.firstOmitted..<changes.count {
            patches[item] = FilePatch(change: changes[item], hunks: [], isBinary: true, omission: .diffTooLarge)
        }
        return Diff(patches: patches)
    }

    /// What is checked out and how the index and working tree differ from it.
    public func status(options: DiffOptions = DiffOptions()) throws(GitError) -> Status {
        try Cancellation.run { () throws(GitError) -> Status in
            let index = try readIndex()
            let head = try head()
            var tree: ObjectID?
            if let tip = head.commitID { tree = try objects.peel(tip, to: .tree) }
            let staged = try options.select(detectRenames(in: differ.changes(from: tree, to: index), options: options))
            // A submodule set to `ignore = all` still shows a staged commit change, as in git.
            let unstaged = try options.select(
                detectRenames(
                    in: filterSubmodules(Self.changes(try scan(index, options), in: index)), options: options
                ))

            // Both lists are sorted by path: one pass pairs them up.
            var entries: [StatusEntry] = []
            entries.reserveCapacity(staged.count + unstaged.count)
            var stagedIndex = 0, unstagedIndex = 0
            while stagedIndex < staged.count || unstagedIndex < unstaged.count {
                let stagedChange = stagedIndex < staged.count ? staged[stagedIndex] : nil
                let unstagedChange = unstagedIndex < unstaged.count ? unstaged[unstagedIndex] : nil
                let order = Self.order(stagedChange?.path, unstagedChange?.path)
                let path = (order <= 0 ? stagedChange?.path : unstagedChange?.path) ?? ""
                entries.append(
                    StatusEntry(
                        path: path,
                        staged: order <= 0 ? stagedChange : nil,
                        unstaged: order >= 0 ? unstagedChange : nil,
                        conflict: index.conflicts[path]
                    ))
                if order <= 0 { stagedIndex += 1 }
                if order >= 0 { unstagedIndex += 1 }
            }
            return Status(head: head, state: state(), entries: entries)
        }
    }

    // MARK: Snapshots

    var differ: SnapshotDiffer { SnapshotDiffer(objects: objects, algorithm: objectFormat) }

    func readIndex() throws(GitError) -> GitIndex {
        guard layout.workingDirectory != nil else { throw GitError.bareRepository }
        return try GitIndex.read(path: FileSystem.join(layout.gitDirectory, "index"), algorithm: objectFormat)
    }

    /// The tree of a commit; `nil` means `HEAD`, which has none before the first commit.
    private func tree(ofCommit commit: ObjectID?) throws(GitError) -> ObjectID? {
        var commit = commit
        if commit == nil { commit = try resolveCheckedOut("HEAD")?.id }
        guard let commit else { return nil }
        return try objects.peel(commit, to: .tree)
    }

    /// How the working tree differs from the index.
    func scan(_ index: GitIndex, _ options: DiffOptions, namesOnly: Bool = false) throws(GitError) -> WorkingTreeChanges
    {
        let configuration = configuration()
        let matcher = options.includeUntracked ? ignoreMatcher(configuration) : nil
        var walk = try scanner(options, configuration)
        walk.namesOnly = namesOnly
        return try walk.changes(in: index, ignoring: matcher)
    }

    /// Index → working tree, sorted by path. Untracked files are labelled as such, and a
    /// conflicted path is always reported, even when the file on disk equals "our" side.
    private static func changes(_ scan: WorkingTreeChanges, in index: GitIndex) -> [FileChange] {
        var changes: [FileChange] = []
        changes.reserveCapacity(scan.tracked.count + scan.untracked.count)
        for tracked in scan.tracked {
            let path = index.pathString(tracked.entries.lowerBound)
            let staged = index.stagedPosition(in: tracked.entries).map(index.version)
            if index.stage(tracked.entries.lowerBound) != 0 {
                changes.append(FileChange(kind: .conflicted, path: path, old: staged, new: tracked.version))
            } else if let change = FileChange(path: path, old: staged, new: tracked.version) {
                changes.append(change)
            }
        }
        for untracked in scan.untracked {
            changes.append(FileChange(kind: .untracked, path: untracked.path, old: nil, new: untracked.version))
        }
        return changes.sorted { pathPrecedes($0.path, $1.path) }
    }

    /// A commit (default `HEAD`) → working tree: what is staged since the commit, followed
    /// by what the working tree changes on top of that.
    private func workingTreeChanges(
        since base: ObjectID?, in index: GitIndex, options: DiffOptions
    ) throws(GitError) -> [FileChange] {
        let baseTree = try tree(ofCommit: base)
        let staged = try differ.changes(from: baseTree, to: index)
        let unstaged = Self.changes(try scan(index, options), in: index)
        var scanner: WorkingTreeScanner?

        var changes: [FileChange] = []
        var stagedIndex = 0, unstagedIndex = 0
        while stagedIndex < staged.count || unstagedIndex < unstaged.count {
            let order = Self.order(
                stagedIndex < staged.count ? staged[stagedIndex].path : nil,
                unstagedIndex < unstaged.count ? unstaged[unstagedIndex].path : nil
            )
            defer {
                if order <= 0 { stagedIndex += 1 }
                if order >= 0 { unstagedIndex += 1 }
            }
            if order < 0 {
                // Staged, and the file on disk is what is staged.
                changes.append(staged[stagedIndex])
            } else if order > 0 {
                var change = unstaged[unstagedIndex]
                if change.kind == .conflicted, let baseTree {
                    // The index has no single version of a conflicted path: compare with the commit.
                    let entry = try differ.entry(at: change.path, in: baseTree)
                    change.old = entry.flatMap {
                        $0.mode.kind == .tree ? nil : FileVersion(mode: $0.mode, id: $0.id, source: .objectDatabase)
                    }
                }
                changes.append(change)
            } else {
                // Staged and then changed again: the commit against the file on disk.
                var working = unstaged[unstagedIndex].new
                if let version = working, version.id == nil, version.mode.kind != .gitlink {
                    // An untracked file at a path the commit has is a modification: it needs a real ID.
                    if scanner == nil { scanner = try self.scanner(options) }
                    var id: ObjectID?
                    do throws(GitError) {
                        id = try scanner?.hash(path: staged[stagedIndex].path, mode: version.mode)
                    } catch  where error.isAccessDenied {
                        // Without an ID it counts as modified.
                    }
                    working = FileVersion(mode: version.mode, id: id, source: .workingTree)
                }
                if let change = FileChange(path: staged[stagedIndex].path, old: staged[stagedIndex].old, new: working) {
                    changes.append(change)
                }
            }
        }
        return changes
    }

    /// Byte-wise order of two paths; `nil` is the end of a list and sorts last.
    private static func order(_ lhs: String?, _ rhs: String?) -> Int {
        guard let lhs else { return rhs == nil ? 0 : 1 }
        guard let rhs else { return -1 }
        return pathPrecedes(lhs, rhs) ? -1 : (lhs == rhs ? 0 : 1)
    }

    // MARK: Working tree

    private func scanner(
        _ options: DiffOptions, _ configuration: GitConfig? = nil
    ) throws(GitError) -> WorkingTreeScanner {
        let configuration = configuration ?? self.configuration()
        guard let workingTree = workingTree(configuration) else { throw GitError.bareRepository }
        let root = workingTree.root
        let ignoreRules = submoduleIgnoreRules(configuration)
        return WorkingTreeScanner(
            root: root,
            filter: workingTree.filter,
            trustsFileMode: configuration.bool("core", "filemode") ?? true,
            supportsSymlinks: configuration.bool("core", "symlinks") ?? true,
            gitDirectory: layout.gitDirectory,
            ignoresCase: configuration.bool("core", "ignorecase") ?? false,
            precomposesUnicode: configuration.bool("core", "precomposeunicode") ?? false,
            statChecks: .init(
                isMinimal: configuration.string("core", "checkstat")?.lowercased() == "minimal",
                trustsChangeTime: configuration.bool("core", "trustctime") ?? true
            ),
            cache: statCache,
            submodule: { [self] path, inspectingChanges in
                var options: DiffOptions? = inspectingChanges ? options : nil
                options?.paths = []
                options?.excluding = []
                switch ignoreRules.level(for: path) {
                case .none: break
                case .untracked: options?.includeUntracked = false
                case .dirty, .all: options = nil
                }
                return submoduleState(at: FileSystem.join(root, path), options)
            }
        )
    }

    /// Root of the checked-out files and how they convert to blobs, as currently configured.
    func workingTree(_ configuration: GitConfig) -> (root: String, filter: WorkingTreeFilter)? {
        guard let root = layout.workingDirectory else { return nil }
        let attributes = AttributeSource(
            workingDirectory: root,
            userFile: userFile(configuration, "attributesfile", fallback: ".config/git/attributes"),
            repositoryFile: FileSystem.join(layout.commonDirectory, "info/attributes"),
            foldsCase: configuration.bool("core", "ignorecase") ?? false
        )
        let normalizes =
            configuration.string("core", "autocrlf")?.lowercased() == "input"
            || configuration.bool("core", "autocrlf") == true
        return (
            root,
            WorkingTreeFilter(
                attributes: attributes, normalizesByDefault: normalizes, objects: objects, algorithm: objectFormat)
        )
    }

    func contentLoader() -> ContentLoader {
        // The index is only consulted for files with CRLF line endings, so it is read on demand, once.
        let index = Lazy<GitIndex?> { [self] in try? readIndex() }
        let configuration = configuration()
        var loader = ContentLoader(objects: objects, workingTree: workingTree(configuration)) { path in
            index.value?.blobID(at: path)
        }
        loader.binaryDrivers = Set(
            configuration.subsections(of: "diff").filter {
                configuration.bool("diff", "binary", subsection: $0) == true
            })
        return loader
    }

    /// What is checked out in the repository at `location`, which git treats as
    /// a single entry of this one. Like git, this asks the nested repository itself.
    /// - Parameter options: how to look for uncommitted changes; `nil` skips looking.
    private func submoduleState(at location: String, _ options: DiffOptions?) -> SubmoduleState? {
        // Without its own `.git` the directory would resolve to this very repository.
        guard FileSystem.status(of: FileSystem.join(location, ".git")) != nil,
            let submodule = try? Repository(
                at: URL(fileURLWithPath: location, isDirectory: true), environment: environment),
            submodule.layout.workingDirectory == FileSystem.absolute(location, relativeTo: "/")
        else { return nil }

        var isDirty = false
        if var options {
            options.detectRenames = false
            isDirty = (try? submodule.changes(.workingTree(), options: options).isEmpty) == false
        }
        return SubmoduleState(head: try? submodule.references.resolve("HEAD")?.id, isDirty: isDirty)
    }

    /// Avoid reading configuration again when the list cannot contain a submodule change.
    private func filterSubmodules(_ changes: [FileChange]) -> [FileChange] {
        guard changes.contains(where: { $0.old?.mode.kind == .gitlink || $0.new?.mode.kind == .gitlink })
        else { return changes }
        return submoduleIgnoreRules().filter(changes)
    }

    /// Which submodule changes to leave out, from the configuration and the working tree's `.gitmodules`.
    func submoduleIgnoreRules(_ configuration: GitConfig? = nil) -> SubmoduleIgnoreRules {
        let modules = layout.workingDirectory.flatMap { FileSystem.text(of: FileSystem.join($0, ".gitmodules")) }
        return SubmoduleIgnoreRules(
            configuration: configuration ?? self.configuration(), modules: modules.map { GitConfig(parsing: $0) })
    }

    /// Repository-wide ignore rules: the user's excludes file, then `info/exclude`.
    func ignoreMatcher(_ configuration: GitConfig) -> IgnoreMatcher {
        var paths: [String] = []
        if let path = userFile(configuration, "excludesfile", fallback: ".config/git/ignore") { paths.append(path) }
        paths.append(FileSystem.join(layout.commonDirectory, "info/exclude"))
        let foldsCase = configuration.bool("core", "ignorecase") ?? false
        return IgnoreMatcher(
            files: paths.compactMap { IgnoreFile(base: "", path: $0, foldsCase: foldsCase) }, foldsCase: foldsCase)
    }

    /// The per-user file named by `core.<key>`, or else `fallback` below the home directory.
    private func userFile(_ configuration: GitConfig, _ key: String, fallback: String) -> String? {
        let home = environment.homeDirectory?.path
        if var path = configuration.string("core", key) {
            if path.hasPrefix("~/"), let home { path = FileSystem.join(home, String(path.dropFirst(2))) }
            // git takes a relative path from where it runs; that is the working tree's root here.
            if !path.hasPrefix("/"), let root = layout.workingDirectory { path = FileSystem.join(root, path) }
            return path
        }
        return home.map { FileSystem.join($0, fallback) }
    }

    private func detectRenames(in changes: [FileChange], options: DiffOptions) throws(GitError) -> [FileChange] {
        // A rename needs a file that went away and one that appeared.
        guard options.detectRenames, changes.contains(where: { $0.kind == .deleted }),
            changes.contains(where: { $0.kind == .added })
        else { return changes }
        return try RenameDetector(
            loader: contentLoader(), threshold: options.renameSimilarityThreshold,
            limit: options.renameLimit, maximumFileSize: options.maximumFileSize
        ).apply(to: changes)
    }
}
