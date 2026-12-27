import Foundation

/// What is checked out at the path of a submodule.
struct SubmoduleState: Sendable {
    /// The commit the submodule has checked out; `nil` before its first commit.
    let head: ObjectID?
    /// The submodule's own working tree has uncommitted changes or untracked files.
    let isDirty: Bool
}

/// How the checked-out files differ from the index.
struct WorkingTreeChanges: Sendable {
    /// A path of the index whose file is not what is staged.
    struct Tracked: Sendable {
        /// The positions of the path's entries: one, or one per stage during a conflict.
        let entries: Range<Int>
        /// The file as it is now; `nil` when it is gone.
        let version: FileVersion?
    }

    struct Untracked: Sendable {
        let path: String
        let version: FileVersion
    }

    /// In index order.
    var tracked: [Tracked] = []
    /// Files that are neither tracked nor ignored, sorted by path. A repository nested in the
    /// working tree counts as one entry.
    var untracked: [Untracked] = []
}

/// Compares the checked-out files with the index: which tracked files changed on disk and
/// which files are not tracked at all.
///
/// The working tree is read one directory at a time, names and `lstat` data together, and each
/// listing is matched against the directory's range of the index. One pass therefore answers
/// both questions, where git answers them with an `lstat` per tracked file followed by a
/// separate walk for untracked files, and the directories of one level are read in parallel.
/// Only files whose `lstat` data no longer matches the index are opened.
struct WorkingTreeScanner: Sendable {
    /// Which of the `lstat` fields recorded in the index have to match (`core.checkStat`,
    /// `core.trustCTime`).
    struct StatChecks: Sendable {
        /// Compare only size and modification time, for file systems whose other fields are unstable.
        var isMinimal = false
        var trustsChangeTime = true
    }

    var namesOnly = false
    let root: String
    let filter: WorkingTreeFilter
    /// `core.fileMode`: whether the executable bit on disk is meaningful.
    let trustsFileMode: Bool
    /// `core.symlinks`: when off, symbolic links are checked out as files holding their target.
    var supportsSymlinks = true
    /// The repository's own git directory, which may sit in the working tree as some
    /// directory's `.git` when `core.worktree` points above it: that is no nested repository.
    var gitDirectory: String?
    /// `core.ignoreCase`: the file system does not tell `README` from `readme`.
    let ignoresCase: Bool
    /// `core.precomposeUnicode`: the file system may return decomposed names.
    let precomposesUnicode: Bool
    let statChecks: StatChecks
    let cache: StatCache
    /// Looks into the repository checked out at a repository-relative path, and
    /// when asked also for uncommitted changes in it; `nil` when there is none.
    /// Injected because that is a repository of its own.
    let submodule: @Sendable (_ path: String, _ inspectingChanges: Bool) -> SubmoduleState?

    /// Blob ID the file at `path` would have if it were added now.
    /// - Parameter indexed: the blob the index has for the path, if any.
    func hash(
        path: String, mode: FileMode, indexed: ObjectID? = nil, conversion: WorkingTreeFilter.Conversion? = nil
    ) throws(GitError) -> ObjectID? {
        let location = FileSystem.join(root, path)
        if mode.kind == .symlink {
            return try FileSystem.symlinkContent(of: location).map {
                ObjectHasher.id(of: .blob, content: $0, algorithm: filter.algorithm)
            }
        }
        return try filter.blobID(ofFileAt: location, conversion: conversion ?? filter.conversion(for: path)) { indexed }
    }

    /// Everything in the working tree that is not what the index says.
    /// - Parameter ignoring: the repository-wide ignore rules; `nil` leaves untracked files out.
    func changes(in index: GitIndex, ignoring matcher: IgnoreMatcher?) throws(GitError) -> WorkingTreeChanges {
        var walk = Walk(scanner: self, index: index)
        return try walk.run(matcher: matcher)
    }

    func changes(in index: GitIndex, trackedPaths: [String]) throws(GitError) -> WorkingTreeChanges {
        try Walk(scanner: self, index: index).run(trackedPaths: trackedPaths)
    }

    fileprivate func mode(for status: FileSystem.Status, tracked: FileMode?) -> FileMode {
        if status.kind == .symlink { return .symlink }
        if !supportsSymlinks, tracked?.kind == .symlink { return .symlink }
        if trustsFileMode { return status.isExecutable ? .executable : .blob }
        if let tracked, tracked.kind == .blob { return tracked }
        return .blob
    }

    /// Whether the index's cached stat data proves the file is unmodified.
    fileprivate func isStatClean(_ entry: GitIndex.StatData, _ status: FileSystem.Status, _ index: GitIndex) -> Bool {
        guard entry.size == UInt32(truncatingIfNeeded: status.size),
            entry.modificationSeconds == UInt32(truncatingIfNeeded: status.modificationSeconds)
        else { return false }
        if !statChecks.isMinimal {
            guard entry.inode == UInt32(truncatingIfNeeded: status.inode) else { return false }
            if statChecks.trustsChangeTime {
                guard entry.changeSeconds == UInt32(truncatingIfNeeded: status.changeSeconds),
                    entry.changeNanoseconds == 0 || Int64(entry.changeNanoseconds) == status.changeNanoseconds
                else { return false }
            }
        }

        let seconds = Int64(entry.modificationSeconds)
        if entry.modificationNanoseconds != 0 {
            guard Int64(entry.modificationNanoseconds) == status.modificationNanoseconds else { return false }
        }
        // A file modified in the second the index was written, or after, may have changed
        // without its stat data changing ("racy git"), so it has to be hashed. git, as usually
        // built, compares these times by the second, and so does this: both then rehash the same
        // files, which matters when the configuration changed how files convert since.
        return seconds < index.modificationSeconds
    }
}

// MARK: - The walk

/// Whether untracked files of a directory are reported.
private enum UntrackedPolicy {
    case shown
    /// Not asked for, or the directory lies inside an ignored one.
    case hidden
    /// Asked for, but nobody has checked yet whether the directory or one above it is
    /// ignored: most directories hold only tracked files, and for those nobody has to.
    case undecided
}

/// One directory still to be read.
private struct PendingDirectory {
    /// Repository-relative, as spelled on disk, without a trailing slash; empty for the root.
    let path: String
    /// The directory's entries in the index; empty when nothing below it is tracked.
    let entries: Range<Int>
    /// Length of what the paths of `entries` start with: the directory as the index spells
    /// it, which may differ from `path` in letter case, and its trailing slash.
    let prefixLength: Int
    let matcher: IgnoreMatcher
    let untracked: UntrackedPolicy
    /// The index has a file by this name. git does not report such a directory as a single
    /// untracked entry (a nested repository), only the untracked files inside it.
    var replacesTrackedFile = false
}

/// A tracked file whose `lstat` data does not match the index: its content decides.
private struct Candidate {
    let entries: Range<Int>
    /// The entry the file is compared with.
    let position: Int
    let mode: FileMode
    let status: FileSystem.Status
}

/// What an entry of a directory listing is to the index.
private enum Claim {
    /// Not in the index under this name.
    case unclaimed
    /// The file or directory the index has under this name.
    case tracked
    /// Under a tracked name, but something else: a file where the index has a directory, or
    /// the other way round. Untracked, whatever its name.
    case replacement
    /// Like `replacement`, under a name that only matches a tracked one when letter case is
    /// ignored. git reports it like any untracked entry, a nested repository included.
    case replacementInOtherCase
}

/// Scratch memory and results of one thread of the walk.
private final class WalkWorker {
    lazy var listing = DirectoryListing()
    var names = NameTable()
    var foldedNames = NameTable()
    var childNames = NameTable()
    /// What each entry of the listing turned out to be.
    var claims: [Claim] = []
    var children: [GitIndex.Child] = []
    /// Tracked subdirectories that exist, with the listing entry that spells each on disk.
    var subdirectories: [(child: GitIndex.Child, entry: Int?)] = []
    var pathBuffer: [UInt8] = []

    var next: [PendingDirectory] = []
    var tracked: [WorkingTreeChanges.Tracked] = []
    var untracked: [WorkingTreeChanges.Untracked] = []
    var candidates: [Candidate] = []
}

/// An open-addressing table over a list of names: finds the position of a name without
/// comparing it against every other.
private struct NameTable {
    private var slots: [Int32] = []
    private var mask = 0

    private static func hash(_ name: Span<UInt8>, foldingCase: Bool) -> Int {
        // FNV-1a: names are short, and the table is rebuilt for every directory.
        var hash: UInt64 = 0xCBF2_9CE4_8422_2325
        for index in name.indices {
            let byte = name[index]
            hash = (hash ^ UInt64(foldingCase ? ASCII.lowercased(byte) : byte)) &* 0x0000_0100_0000_01B3
        }
        return Int(truncatingIfNeeded: hash ^ (hash >> 32))
    }

    mutating func build(count: Int, foldingCase: Bool, name: (Int) -> UnsafeBufferPointer<UInt8>) {
        var size = 16
        while size < count * 2 { size <<= 1 }
        mask = size - 1
        slots.removeAll(keepingCapacity: true)
        slots.append(contentsOf: repeatElement(-1, count: size))
        for position in 0..<count {
            var slot = Self.hash(name(position).span, foldingCase: foldingCase) & mask
            while slots[slot] >= 0 { slot = (slot + 1) & mask }
            slots[slot] = Int32(position)
        }
    }

    func find(_ wanted: Span<UInt8>, foldingCase: Bool, name: (Int) -> UnsafeBufferPointer<UInt8>) -> Int? {
        var slot = Self.hash(wanted, foldingCase: foldingCase) & mask
        while slots[slot] >= 0 {
            let position = Int(slots[slot])
            if ASCII.equal(name(position).span, wanted, foldingCase: foldingCase) { return position }
            slot = (slot + 1) & mask
        }
        return nil
    }
}

private struct Walk {
    let scanner: WorkingTreeScanner
    let index: GitIndex
    private var workers = [WalkWorker()]

    private static let gitName = Array(".git".utf8)
    private static let ignoreName = Array(".gitignore".utf8)

    init(scanner: WorkingTreeScanner, index: GitIndex) {
        self.scanner = scanner
        self.index = index
    }

    /// Look up exact index entries before touching the filesystem. Use index positions
    /// for deduplication because Swift strings can compare equal with different UTF-8 bytes.
    func run(trackedPaths: [String]) throws(GitError) -> WorkingTreeChanges {
        let worker = workers[0]
        var seen: Set<Int> = []
        for var path in trackedPaths {
            try Cancellation.check()
            guard !path.isEmpty, !path.utf8.contains(0) else { continue }
            let entries = path.withUTF8 { index.positions(of: $0) }
            guard !entries.isEmpty, seen.insert(entries.lowerBound).inserted else { continue }
            // Like the directory walk, stop if a parent has been replaced by a symlink.
            let bytes = path.utf8
            var missingParent = false
            for slash in bytes.indices where bytes[slash] == 0x2F {
                let parent = String(decoding: bytes[..<slash], as: UTF8.self)
                if FileSystem.status(of: FileSystem.join(scanner.root, parent))?.kind != .directory {
                    missingParent = true
                    break
                }
            }
            if missingParent {
                missing(entries, worker)
            } else {
                _ = inspect(entries, FileSystem.status(of: FileSystem.join(scanner.root, path)), worker)
            }
        }
        var changes = WorkingTreeChanges()
        changes.tracked = worker.tracked + (try resolve(worker.candidates))
        return changes
    }

    mutating func run(matcher: IgnoreMatcher?) throws(GitError) -> WorkingTreeChanges {
        var level = [
            PendingDirectory(
                path: "", entries: 0..<index.count, prefixLength: 0, matcher: matcher ?? IgnoreMatcher(),
                untracked: matcher == nil ? .hidden : .shown
            )
        ]
        // One level of the directory tree at a time, its directories spread over the workers.
        while !level.isEmpty {
            let wanted = min(Parallel.width, max(1, level.count / 4))
            while workers.count < wanted { workers.append(WalkWorker()) }
            let workers = workers
            let directories = level
            let walk = self
            try Parallel.forEach(directories.count, minimumPerWorker: 4) { worker, item in
                walk.scan(directories[item], workers[worker])
            }
            level.removeAll(keepingCapacity: true)
            for worker in workers {
                level.append(contentsOf: worker.next)
                worker.next.removeAll(keepingCapacity: true)
            }
        }

        var changes = WorkingTreeChanges()
        var candidates: [Candidate] = []
        for worker in workers {
            changes.tracked += worker.tracked
            changes.untracked += worker.untracked
            candidates += worker.candidates
        }
        changes.tracked += try resolve(candidates)
        changes.tracked.sort { $0.entries.lowerBound < $1.entries.lowerBound }
        changes.untracked.sort { pathPrecedes($0.path, $1.path) }
        return changes
    }

    // MARK: One directory

    /// With fewer tracked files than this in a directory, and no interest in untracked ones,
    /// one `lstat` per file is cheaper than opening the directory to list it.
    private static let listingThreshold = 16

    private func scan(_ directory: PendingDirectory, _ worker: WalkWorker) {
        let location = FileSystem.join(scanner.root, directory.path)
        worker.children.removeAll(keepingCapacity: true)
        var cursor = index.children(of: directory.entries, prefixLength: directory.prefixLength)
        var fileCount = 0
        while let child = cursor.next() {
            worker.children.append(child)
            if !child.isDirectory { fileCount += 1 }
        }
        if directory.untracked == .hidden, fileCount < Self.listingThreshold {
            inspectByName(directory, at: location, worker)
            return
        }

        let listing = worker.listing
        guard listing.read(location, precomposing: scanner.precomposesUnicode) else {
            // Not a readable directory: whatever the index has in it is asked for by name.
            inspectByName(directory, at: location, worker)
            return
        }
        worker.names.build(count: listing.count, foldingCase: false) { listing.name($0) }
        worker.claims.removeAll(keepingCapacity: true)
        worker.claims.append(contentsOf: repeatElement(.unclaimed, count: listing.count))

        var policy = directory.untracked
        var matcher = directory.matcher
        let gitEntry = worker.names.find(Self.gitName.span, foldingCase: false) { listing.name($0) }
        if let gitEntry { worker.claims[gitEntry] = .tracked }
        // A repository of its own, unless git tracks files in the directory (then it is an
        // ordinary directory to git). Nothing inside it is an untracked file of this one: it is
        // reported as a single entry, unless it is tracked as a submodule (in which case its
        // parent has dealt with it and it is never read), ignored, or in the place of a tracked file.
        if gitEntry != nil, !directory.path.isEmpty, directory.entries.isEmpty,
            RepositoryLayout.holdsRepository(location), FileSystem.join(location, ".git") != scanner.gitDirectory
        {
            if decide(&policy, for: directory, matcher) == .shown, !directory.replacesTrackedFile {
                worker.untracked.append(
                    .init(
                        path: directory.path,
                        version: FileVersion(
                            mode: .gitlink, id: scanner.submodule(directory.path, false)?.head, source: .workingTree)
                    ))
            }
            return
        }
        if policy != .hidden {
            let base = directory.path.isEmpty ? "" : directory.path + "/"
            if let ignoreEntry = worker.names.find(Self.ignoreName.span, foldingCase: false, name: listing.name),
                listing[ignoreEntry].status.kind == .file
            {
                matcher = matcher.adding(
                    IgnoreFile(base: base, path: FileSystem.join(location, ".gitignore"), foldsCase: matcher.foldsCase))
            } else if let rules = skippedIgnoreFile(worker) {
                // Left out of a sparse checkout, the file still applies: git reads it from the index.
                matcher = matcher.adding(IgnoreFile(base: base, text: rules, foldsCase: matcher.foldsCase))
            }
        }

        // What the index has in this directory, matched by name against what is on disk.
        worker.subdirectories.removeAll(keepingCapacity: true)
        var hasFoldedNames = false
        for child in worker.children {
            var entry = worker.names.find(child.name.span, foldingCase: false) { listing.name($0) }
            let isExact = entry != nil
            if entry == nil, scanner.ignoresCase {
                // Under `core.ignoreCase` a name that differs only in case is the same file.
                if !hasFoldedNames {
                    worker.foldedNames.build(count: listing.count, foldingCase: true) { listing.name($0) }
                    hasFoldedNames = true
                }
                entry = worker.foldedNames.find(child.name.span, foldingCase: true) { listing.name($0) }
                // Already the file of the tracked name spelled this way: nothing on disk is this one.
                if let found = entry, worker.claims[found] == .tracked {
                    if child.isDirectory {
                        for entries in Self.paths(in: child.range, of: index) { missing(entries, worker) }
                    } else {
                        missing(child.range, worker)
                    }
                    continue
                }
            }
            let replaced: Claim = isExact ? .replacement : .replacementInOtherCase
            var status: FileSystem.Status?
            if let entry {
                worker.claims[entry] = .tracked
                status = listing[entry].status
            } else {
                // Not listed under this spelling. The file system has the last word on whether
                // a name it spells differently (Unicode normalisation, say) is the same file.
                status = DirectoryListing.status(of: child.name, inDirectory: location, scratch: &worker.pathBuffer)
            }

            if child.isDirectory {
                if status?.kind == .directory {
                    worker.subdirectories.append((child, entry))
                } else {
                    // Something else took the directory's place, and that is an untracked file.
                    if let entry { worker.claims[entry] = replaced }
                    for entries in Self.paths(in: child.range, of: index) { missing(entries, worker) }
                }
            } else if !inspect(child.range, status, worker) || (!isExact && status?.kind == .directory),
                let entry
            {
                // (A directory spelled differently stays untracked even when it makes the file a
                // submodule: git reports both.)
                worker.claims[entry] = replaced
            }
        }

        // What is on disk and not in the index.
        var hasFoldedChildren = false
        for entry in 0..<listing.count where worker.claims[entry] != .tracked {
            if decide(&policy, for: directory, matcher) == .hidden { break }
            let name = listing.name(entry)
            if worker.claims[entry] == .unclaimed, scanner.ignoresCase, !worker.children.isEmpty {
                // Two spellings of one tracked name on disk: git tracks both as that name.
                let children = worker.children
                if !hasFoldedChildren {
                    worker.childNames.build(count: children.count, foldingCase: true) { children[$0].name }
                    hasFoldedChildren = true
                }
                if worker.childNames.find(name.span, foldingCase: true, name: { children[$0].name }) != nil { continue }
            }
            report(
                listing[entry].status, named: name, in: directory, matcher, worker,
                replacingTrackedFile: worker.claims[entry] == .replacement)
        }

        let childPolicy: UntrackedPolicy = policy == .hidden ? .hidden : .undecided
        for (child, entry) in worker.subdirectories {
            // Untracked files are reported under the name the directory has on disk, as git does.
            let name = String(decoding: entry.map { listing.name($0) } ?? child.name, as: UTF8.self)
            worker.next.append(
                PendingDirectory(
                    path: directory.path.isEmpty ? name : directory.path + "/" + name,
                    entries: child.range, prefixLength: directory.prefixLength + child.name.count + 1,
                    matcher: matcher, untracked: childPolicy
                ))
        }
    }

    /// The `.gitignore` of the directory being walked, from the index, when the index marks it
    /// skip-worktree.
    private func skippedIgnoreFile(_ worker: WalkWorker) -> String? {
        guard
            let child = worker.children.first(where: {
                !$0.isDirectory && $0.name.elementsEqual(Self.ignoreName)
            }),
            let position = index.stagedPosition(in: child.range), index.skipsWorkingTree(position),
            let blob = try? scanner.filter.objects.object(index.id(position), as: .blob)
        else { return nil }
        return String(decoding: blob.data, as: UTF8.self)
    }

    /// Settles whether untracked files of `directory` are reported: not when it, or a
    /// directory above it, is ignored.
    private func decide(
        _ policy: inout UntrackedPolicy, for directory: PendingDirectory, _ matcher: IgnoreMatcher
    ) -> UntrackedPolicy {
        guard policy == .undecided else { return policy }
        let isIgnored = directory.path.withSpan { path in
            for end in 0...path.count where end == path.count || path[end] == 0x2F {
                if matcher.isIgnored(path.extracting(..<end), isDirectory: true) { return true }
            }
            return false
        }
        policy = isIgnored ? .hidden : .shown
        return policy
    }

    /// An untracked file or directory `name` of `directory`.
    private func report(
        _ status: FileSystem.Status, named name: UnsafeBufferPointer<UInt8>, in directory: PendingDirectory,
        _ matcher: IgnoreMatcher, _ worker: WalkWorker, replacingTrackedFile: Bool = false
    ) {
        guard status.kind != .other else { return }
        worker.pathBuffer.removeAll(keepingCapacity: true)
        if !directory.path.isEmpty {
            worker.pathBuffer.append(contentsOf: directory.path.utf8)
            worker.pathBuffer.append(0x2F)
        }
        worker.pathBuffer.append(contentsOf: name)
        let isDirectory = status.kind == .directory
        guard !matcher.isIgnored(worker.pathBuffer.span, isDirectory: isDirectory) else { return }

        let path = String(decoding: worker.pathBuffer, as: UTF8.self)
        if isDirectory {
            worker.next.append(
                PendingDirectory(
                    path: path, entries: 0..<0, prefixLength: 0, matcher: matcher, untracked: .shown,
                    replacesTrackedFile: replacingTrackedFile))
        } else {
            worker.untracked.append(
                .init(
                    path: path,
                    version: FileVersion(mode: scanner.mode(for: status, tracked: nil), id: nil, source: .workingTree)
                ))
        }
    }

    /// Compares one tracked path with what is on disk at it.
    /// - Parameters:
    ///   - entries: the positions of the path, one per stage.
    ///   - status: what is on disk under the path's name, if anything.
    /// - Returns: whether what is on disk is the tracked path's; `false` when it is something
    ///   that has taken its place and has to be looked at as untracked.
    private func inspect(_ entries: Range<Int>, _ status: FileSystem.Status?, _ worker: WalkWorker) -> Bool {
        let isConflicted = index.stage(entries.lowerBound) != 0
        let position = index.stagedPosition(in: entries) ?? entries.lowerBound
        // Flagged entries must not be inspected.
        if !isConflicted, index.skipsWorkingTree(position) { return true }
        let mode = index.mode(position)

        if scanner.namesOnly, let status, status.kind == .file || status.kind == .symlink || mode.kind == .gitlink {
            return true
        }
        if mode.kind == .gitlink {
            if let status, status.kind == .file || status.kind == .symlink {
                // A file where the submodule was: a change of type, once hashed.
                worker.candidates.append(
                    Candidate(
                        entries: entries, position: position, mode: scanner.mode(for: status, tracked: nil),
                        status: status))
                return true
            }
            guard status?.kind == .directory else {
                worker.tracked.append(.init(entries: entries, version: nil))
                return true
            }
            // A submodule that was never checked out is an empty directory, and unchanged.
            let id = index.id(position)
            var version = FileVersion(mode: mode, id: id, source: .objectDatabase)
            if let state = scanner.submodule(index.pathString(position), true) {
                version = FileVersion(mode: mode, id: state.head ?? id, source: .workingTree, isDirty: state.isDirty)
            }
            if isConflicted || version.id != id || version.isDirty {
                worker.tracked.append(.init(entries: entries, version: version))
            }
            return true
        }
        guard let status, status.kind == .file || status.kind == .symlink else {
            // A repository with a commit checked out where the file was makes it a submodule, as
            // `git add` would record it; any other directory there holds untracked files.
            if status?.kind == .directory, let head = scanner.submodule(index.pathString(position), false)?.head {
                worker.tracked.append(
                    .init(entries: entries, version: FileVersion(mode: .gitlink, id: head, source: .workingTree)))
                return true
            }
            worker.tracked.append(.init(entries: entries, version: nil))
            return status?.kind != .directory
        }

        let workingMode = scanner.mode(for: status, tracked: mode)
        if !isConflicted, !index.isIntentToAdd(position), workingMode == mode,
            scanner.isStatClean(index.stat(position), status, index)
        {
            return true
        }
        worker.candidates.append(Candidate(entries: entries, position: position, mode: workingMode, status: status))
        return true
    }

    private func missing(_ entries: Range<Int>, _ worker: WalkWorker) {
        let position = index.stagedPosition(in: entries) ?? entries.lowerBound
        if index.stage(entries.lowerBound) == 0, index.skipsWorkingTree(position) { return }
        worker.tracked.append(.init(entries: entries, version: nil))
    }

    /// Looks at what the index has in `directory` one name at a time, without listing it:
    /// for a directory that cannot be read, or one with too few tracked files for a listing
    /// to pay off. Untracked files stay unseen.
    private func inspectByName(_ directory: PendingDirectory, at location: String, _ worker: WalkWorker) {
        for child in worker.children {
            let status = DirectoryListing.status(of: child.name, inDirectory: location, scratch: &worker.pathBuffer)
            if !child.isDirectory {
                _ = inspect(child.range, status, worker)
            } else if status?.kind == .directory {
                let name = String(decoding: child.name, as: UTF8.self)
                worker.next.append(
                    PendingDirectory(
                        path: directory.path.isEmpty ? name : directory.path + "/" + name,
                        entries: child.range, prefixLength: directory.prefixLength + child.name.count + 1,
                        matcher: directory.matcher, untracked: .hidden
                    ))
            } else {
                for entries in Self.paths(in: child.range, of: index) { missing(entries, worker) }
            }
        }
    }

    /// The ranges of entries that share a path, for every path in `range`.
    private static func paths(in range: Range<Int>, of index: GitIndex) -> [Range<Int>] {
        var paths: [Range<Int>] = []
        var start = range.lowerBound
        while start < range.upperBound {
            let end = index.endOfPath(at: start, limit: range.upperBound)
            paths.append(start..<end)
            start = end
        }
        return paths
    }

    // MARK: Content

    /// Reads the files whose `lstat` data could not vouch for them and keeps those that differ.
    private func resolve(_ candidates: [Candidate]) throws(GitError) -> [WorkingTreeChanges.Tracked] {
        guard !candidates.isEmpty else { return [] }
        let versions = try Parallel.map(candidates.count) { (item) throws(GitError) in
            try version(of: candidates[item])
        }

        var changed: [WorkingTreeChanges.Tracked] = []
        for (candidate, version) in zip(candidates, versions) {
            let isUnstaged = index.stage(candidate.entries.lowerBound) != 0 || index.isIntentToAdd(candidate.position)
            if !isUnstaged, let version, version.id == index.id(candidate.position),
                version.mode == index.mode(candidate.position)
            {
                continue
            }
            changed.append(.init(entries: candidate.entries, version: version))
        }
        return changed
    }

    /// The file of `candidate` as it is now; `nil` when it has disappeared since it was listed.
    private func version(of candidate: Candidate) throws(GitError) -> FileVersion? {
        let path = index.pathString(candidate.position)
        let indexed = index.id(candidate.position)
        guard candidate.mode.kind != .symlink else {
            return try scanner.hash(path: path, mode: candidate.mode).map {
                FileVersion(mode: candidate.mode, id: $0, source: .workingTree)
            }
        }
        let signature = StatCache.Signature(
            candidate.status, conversion: scanner.filter.conversion(for: path), indexed: indexed)
        if let id = scanner.cache.id(of: path, signature: signature) {
            return FileVersion(mode: candidate.mode, id: id, source: .workingTree)
        }
        let readAt = StatCache.now()
        let hash: ObjectID?
        do throws(GitError) {
            hash = try scanner.hash(
                path: path, mode: candidate.mode, indexed: indexed, conversion: signature.conversion)
        } catch  where error.isAccessDenied {
            // Like git, a file that cannot be read counts as modified.
            return FileVersion(mode: candidate.mode, id: nil, source: .workingTree)
        }
        guard let id = hash else { return nil }
        // Hashing reads objects that may have stopped short on a cancellation and been passed
        // over as unreadable: an ID computed then is not remembered.
        try Cancellation.check()
        scanner.cache.insert(id, for: path, signature: signature, readAt: readAt)
        return FileVersion(mode: candidate.mode, id: id, source: .workingTree)
    }
}
