import Foundation

extension Repository {
    /// Switches to an existing local branch by short name, preserving unrelated edits.
    public func switchBranch(to name: String) throws(GitError) {
        try switchLocalBranch("refs/heads/" + name, expectedTip: nil)
    }

    /// Checks out a local branch selected from `branches(.local)`. A moved tip or a
    /// conflicting index or working file fails with `GitError.staleChange(path:)`.
    public func switchBranch(to branch: Branch) throws(GitError) {
        guard branch.kind == .local else { throw .unsupported("expected a local branch") }
        try switchLocalBranch(branch.referenceName, expectedTip: branch.tip)
    }

    private func switchLocalBranch(_ target: String, expectedTip: ObjectID?) throws(GitError) {
        try Cancellation.check()
        guard let root = layout.workingDirectory else { throw .bareRepository }
        try Self.validateBranch(target)
        let git = try Self.physical(layout.gitDirectory)
        let indexPath = git + "/index"
        let indexLock = try AtomicFile(indexPath, lock: true)
        let headLock = try AtomicFile(git + "/HEAD", lock: true)
        guard let headStamp = try AtomicFile.original(at: git + "/HEAD") else { throw .referenceNotFound("HEAD") }
        let source = try head()
        guard let tip = try references.localBranchTip(named: target) else {
            if expectedTip != nil { throw .staleChange(path: target) }
            throw .referenceNotFound(target)
        }
        if let expectedTip, expectedTip != tip { throw .staleChange(path: target) }
        func validateState() throws(GitError) {
            guard state() == .none, FileSystem.status(of: git + "/sequencer") == nil else {
                throw .unsupported("operation in progress")
            }
            try checkWorktrees(target, current: git)
        }
        try validateState()
        if try references.reference(named: "HEAD")?.target == .symbolic(target) { return }
        guard let old = source.commitID else { throw .unsupported("unborn HEAD") }
        let indexStamp = try AtomicFile.original(at: indexPath)
        let index = try readIndex()
        try index.validateForRestore(algorithm: objectFormat)
        let config = configuration()
        guard config.bool("core", "sparsecheckout") != true else { throw .unsupported("sparse checkout") }
        for i in 0..<index.count where index.stage(i) != 0 || index.skipsWorkingTree(i) {
            throw .unsupported("conflicted or sparse index")
        }
        let changes = try differ.changes(from: objects.node(old).treeID, to: objects.node(tip).treeID)
        let checkout = try BranchCheckout(root: Self.physical(root), git: git)
        defer { checkout.cleanUp() }
        guard let filter = workingTree(config)?.filter else { throw .bareRepository }
        let trustMode = config.bool("core", "filemode") ?? true
        var edits: [GitIndex.Edit] = []
        for change in changes {
            try Cancellation.check()
            let name = change.path
            try Self.validate(name)
            guard !name.contains("\u{fffd}"),
                name.split(separator: "/").last?.lowercased() != ".gitattributes",
                [change.old, change.new].compactMap({ $0 }).allSatisfy({ $0.mode == .blob || $0.mode == .executable })
            else { throw .unsupported("checkout of \(name)") }
            if let previous = edits.last, !pathPrecedes(previous.path, name) {
                throw .corrupted("duplicate or unordered tree paths")
            }
            let positions = try index.check(name, expected: change.old)
            edits.append(.init(path: name, positions: positions, replacement: change.new))
            try validateCheckout(name, config: config, filter: filter)
            try checkout.prepare(change, repository: self, trustMode: trustMode)
        }
        if !edits.isEmpty {
            try checkout.prepareIndex(
                index, edits: edits, path: indexPath, original: indexStamp, algorithm: objectFormat)
        }
        let contents = Array("ref: \(target)\n".utf8)
        try headLock.write(contents.span)
        try indexLock.validate(replacing: indexStamp)
        do throws(GitError) {
            try checkout.apply()
            try indexLock.validate(replacing: nil)
            guard try references.localBranchTip(named: target) == tip, try head() == source else {
                throw .staleChange(path: target)
            }
            try validateState()
            try headLock.publish(replacing: headStamp)
        } catch {
            try checkout.undo()
            throw error
        }
        statCache.removeAll()
    }

    func checkWorktrees(_ target: String, current: String) throws(GitError) {
        let common = try Self.physical(layout.commonDirectory)
        var directories = [common]
        let linked = common + "/worktrees"
        if FileSystem.status(of: linked) != nil {
            do {
                directories += try FileManager.default.contentsOfDirectory(atPath: linked).map { linked + "/" + $0 }
            } catch { throw .unsupported("cannot inspect linked worktrees") }
        }
        for directory in directories where directory != current {
            let store = FilesReferenceStore(gitDirectory: directory, commonDirectory: common)
            guard let head = try store.reference(named: "HEAD") else { throw .referenceNotFound(directory + "/HEAD") }
            guard head.target != .symbolic(target),
                FileSystem.text(of: directory + "/rebase-merge/head-name")?.trimmingWhitespace() != target,
                FileSystem.text(of: directory + "/rebase-apply/head-name")?.trimmingWhitespace() != target
            else { throw .unsupported("branch in use by another worktree") }
        }
    }
}

/// Keep preimages on disk until HEAD is published. Only one blob and a bounded
/// number of file descriptors are needed even for a large switch.
final class BranchCheckout {
    private struct Entry {
        let path: String
        let original: stat?
        let temporary: String
        let deletion: Bool
        var installed: stat?
    }

    private let root: String
    private let staging: String
    private var entries: [Entry] = []
    private var created: [String] = []
    private var applied = 0
    private var preserve = false

    init(root: String, git: String) throws(GitError) {
        self.root = root
        staging = git + "/swiftgit-" + UUID().uuidString
        guard mkdir(staging, 0o700) == 0 else { throw .io(path: staging, code: errno) }
    }

    func prepare(
        _ change: FileChange, repository: Repository, trustMode: Bool, snapshot: LooseObjectStore? = nil
    ) throws(GitError) {
        let path = root + "/" + change.path
        let parent = String(decoding: path.utf8[..<path.utf8.lastIndex(of: 47)!], as: UTF8.self)
        if !FileSystem.isDirectory(parent) {
            var directory = root
            for part in change.path.utf8.split(separator: 47).dropLast() {
                let name = String(decoding: part, as: UTF8.self)
                guard let fd = FileDescriptor(opening: directory, flags: O_DIRECTORY | O_NOFOLLOW_ANY) else {
                    throw .io(path: directory, code: errno)
                }
                directory += "/" + name
                if mkdirat(fd.rawValue, name, 0o755) == 0 {
                    created.append(directory)
                } else if errno != EEXIST {
                    throw .io(path: directory, code: errno)
                }
            }
        }
        guard FileDescriptor(opening: parent, flags: O_DIRECTORY | O_NOFOLLOW_ANY) != nil else {
            throw .io(path: parent, code: errno)
        }
        let original = try AtomicFile.original(at: path)
        if let old = change.old, let original {
            var hash = ObjectHasher(type: .blob, size: Int(original.st_size), algorithm: repository.objectFormat)
            guard !trustMode || (original.st_mode & 0o100 != 0) == (old.mode == .executable),
                try FileSystem.read(path, { hash.update($0) }), hash.finalize() == old.id
            else { throw .staleChange(path: change.path) }
        } else if original != nil || change.old != nil {
            throw .staleChange(path: change.path)
        }
        let temporary: String
        if let next = change.new {
            guard let id = next.id else { throw .corrupted("missing checkout blob") }
            let bytes = try repository.checkedBlob(id, snapshot: snapshot)
            var mode = original.map { $0.st_mode & 0o777 } ?? 0o644
            if trustMode || original == nil {
                mode = next.mode == .executable ? mode | ((mode & 0o444) >> 2) : mode & ~0o111
            }
            let file = try AtomicFile(staging + "/\(entries.count)", creationMode: mode)
            try file.write(bytes.span)
            temporary = try file.takeTemporary()
        } else {
            temporary = String(entries.count)
        }
        entries.append(Entry(path: path, original: original, temporary: temporary, deletion: change.new == nil))
    }

    func prepareIndex(
        _ index: GitIndex, edits: [GitIndex.Edit], path: String, original: stat?, algorithm: HashAlgorithm
    ) throws(GitError) {
        let file = try AtomicFile(
            staging + "/\(entries.count)", creationMode: original.map { $0.st_mode & 0o777 } ?? 0o644)
        try index.write(edits, to: file, algorithm: algorithm)
        let temporary = try file.takeTemporary()
        entries.append(Entry(path: path, original: original, temporary: temporary, deletion: false))
    }

    func apply() throws(GitError) {
        for i in entries.indices {
            try Cancellation.check()
            try move(i, undo: false)
            applied += 1
            if !entries[i].deletion {
                let stamp = try AtomicFile.original(at: entries[i].path)
                entries[i].installed = stamp
            }
        }
    }

    func undo() throws(GitError) {
        while applied > 0 {
            applied -= 1
            do { try move(applied, undo: true) } catch { preserve = true }
        }
        if preserve { throw .unsupported("incomplete rollback, recovery files in \(staging)") }
    }

    private func move(_ i: Int, undo: Bool) throws(GitError) {
        let entry = entries[i]
        let path = entry.path
        let parent = String(decoding: path.utf8[..<path.utf8.lastIndex(of: 47)!], as: UTF8.self)
        guard let directory = FileDescriptor(opening: parent, flags: O_DIRECTORY | O_NOFOLLOW_ANY) else {
            throw .io(path: parent, code: errno)
        }
        let name = String(decoding: path.utf8.dropFirst(parent.utf8.count + 1), as: UTF8.self)
        let temporary = staging + "/" + entry.temporary
        let fd = directory.rawValue
        // Never discard an intervening save when rolling back a failed switch.
        if undo && !entry.deletion && entry.installed == nil { throw .staleChange(path: path) }
        if let original = undo ? entry.installed : entry.original {
            var info = stat()
            guard fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0, AtomicFile.matches(info, original)
            else { throw .staleChange(path: path) }
        }
        let result: Int32
        if entry.original != nil && !entry.deletion {
            result = renameatx_np(AT_FDCWD, temporary, fd, name, UInt32(RENAME_SWAP))
        } else if entry.deletion != undo {
            result = renameatx_np(fd, name, AT_FDCWD, temporary, UInt32(RENAME_EXCL))
        } else {
            result = renameatx_np(AT_FDCWD, temporary, fd, name, UInt32(RENAME_EXCL))
        }
        guard result == 0 else { throw .io(path: path, code: errno) }
    }

    func cleanUp() {
        guard !preserve else { return }
        for entry in entries { unlink(staging + "/" + entry.temporary) }
        rmdir(staging)
        if applied == 0 {
            for directory in created.reversed() {
                let slash = directory.utf8.lastIndex(of: 47)!
                let parent = String(decoding: directory.utf8[..<slash], as: UTF8.self)
                if let fd = FileDescriptor(opening: parent, flags: O_DIRECTORY | O_NOFOLLOW_ANY) {
                    let name = String(decoding: directory.utf8.dropFirst(parent.utf8.count + 1), as: UTF8.self)
                    unlinkat(fd.rawValue, name, AT_REMOVEDIR)
                }
            }
        }
    }
}

extension Repository {
    static func validateBranch(_ target: String) throws(GitError) {
        try validate(target)
        guard target.hasPrefix("refs/heads/"),
            !target.utf8.contains(where: { $0 <= 32 || $0 == 127 }),
            !target.contains(".."), !target.contains("@{"),
            !target.contains(where: { "~^:?*[\\".contains($0) }),
            !target.hasSuffix("."),
            target.split(separator: "/", omittingEmptySubsequences: false).allSatisfy({
                !$0.isEmpty && !$0.hasPrefix(".") && !$0.hasSuffix(".lock")
            })
        else { throw .unsupported("expected a local branch") }
    }
}
