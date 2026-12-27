import Foundation

extension Repository {
    /// Create a linked checkout of a local branch at a new directory.
    public func createWorktree(at url: URL, branch: Branch) throws(GitError) -> Worktree {
        guard branch.kind == .local else { throw .unsupported("expected a local branch") }
        try Self.validateBranch(branch.referenceName)
        return try addWorktree(at: url, tip: branch.tip, ref: branch.referenceName)
    }

    /// Create an isolated detached checkout without reserving a branch.
    public func createWorktree(at url: URL, detachedAt commit: ObjectID) throws(GitError) -> Worktree {
        try addWorktree(at: url, tip: commit, ref: nil)
    }

    private func addWorktree(at url: URL, tip: ObjectID, ref: String?) throws(GitError) -> Worktree {
        try Cancellation.check()
        guard url.isFileURL, !url.path.contains("\n"), !url.path.utf8.contains(0) else {
            throw .unsupported("invalid URL")
        }
        let common = try Self.physical(layout.commonDirectory)
        let parent = try Self.physical(url.deletingLastPathComponent().path)
        let name = url.lastPathComponent
        try Self.validate(name)
        let root = FileSystem.join(parent, name)
        guard !root.hasPrefix(common + "/"), !common.contains("\n") else { throw .unsupported("invalid worktree path") }
        let tree = try objects.node(tip).treeID
        let records = common + "/worktrees"
        try Self.ensureDirectory(records, below: common)
        let record = records + "/" + UUID().uuidString
        if let ref {
            try checkWorktrees(ref, current: record)
            guard try references.localBranchTip(named: ref) == tip else { throw .staleChange(path: ref) }
        }
        let temp = parent + "/.swiftgit-" + UUID().uuidString
        guard mkdir(temp, 0o700) == 0 else { throw .io(path: temp, code: errno) }
        var published = false
        defer { if !published { try? FileManager.default.removeItem(atPath: temp) } }
        guard mkdir(record, 0o700) == 0 else { throw .io(path: record, code: errno) }
        defer { if !published { try? FileManager.default.removeItem(atPath: record) } }
        func write(_ path: String, _ text: String) throws(GitError) {
            let file = try AtomicFile(path)
            let bytes = Array((text + "\n").utf8)
            try file.write(bytes.span)
            try file.publish(replacing: nil)
        }
        try write(record + "/locked", "initializing")
        try write(record + "/commondir", "../..")
        try write(record + "/HEAD", ref.map { "ref: " + $0 } ?? tip.hex)
        try write(record + "/gitdir", root + "/.git")
        try write(temp + "/.git", "gitdir: " + record)
        let changes = try differ.changes(from: nil, to: tree)
        var edits = [GitIndex.Edit]()
        for change in changes {
            try Cancellation.check()
            let path = change.path
            try Self.validate(path)
            guard !path.contains("\u{fffd}"), let version = change.new, let id = version.id,
                version.mode == .blob || version.mode == .executable
            else { throw .unsupported("checkout of \(path)") }
            let destination = temp + "/" + path
            try Self.ensureDirectory(FileSystem.parent(of: destination), below: temp)
            let file = try AtomicFile(destination, creationMode: version.mode.isExecutable ? 0o755 : 0o644)
            let bytes = try checkedBlob(id)
            try file.write(bytes.span)
            try file.publish(replacing: nil)
            edits.append(.init(path: path, positions: 0..<0, replacement: version))
        }
        let linked = try Repository(at: URL(fileURLWithPath: temp), environment: environment)
        let config = linked.configuration()
        guard let filter = linked.workingTree(config)?.filter, config.bool("core", "sparsecheckout") != true else {
            throw .unsupported("sparse checkout")
        }
        for change in changes { try linked.validateCheckout(change.path, config: config, filter: filter) }
        let index = try AtomicFile(record + "/index", lock: true)
        try GitIndex(algorithm: objectFormat).write(edits, to: index, algorithm: objectFormat)
        try index.publish(replacing: nil)
        if let ref {
            try checkWorktrees(ref, current: record)
            guard try references.localBranchTip(named: ref) == tip else { throw .staleChange(path: ref) }
        }
        try Cancellation.check()
        guard renamex_np(temp, root, UInt32(RENAME_EXCL)) == 0 else { throw .io(path: root, code: errno) }
        published = true
        guard unlink(record + "/locked") == 0 else { throw .io(path: record, code: errno) }
        return Worktree(
            path: URL(fileURLWithPath: root, isDirectory: true), isMain: false, isCurrent: false,
            branchName: ref.map { String($0.dropFirst("refs/heads/".count)) }, isLocked: false)
    }

    /// Remove an idle, clean linked checkout. Refuse ignored files and unreferenced detached tips.
    public func removeWorktree(_ worktree: Worktree) throws(GitError) {
        try Cancellation.check()
        let root = try Self.physical(worktree.path.path)
        let common = try Self.physical(layout.commonDirectory)
        let linked = try Repository(at: worktree.path, environment: environment)
        let record = try Self.physical(linked.layout.gitDirectory)
        guard FileSystem.parent(of: record) == common + "/worktrees",
            try Self.physical(linked.layout.commonDirectory) == common,
            record != (try Self.physical(layout.gitDirectory)),
            linked.layout.workingDirectory != nil,
            FileSystem.text(of: record + "/gitdir")?.trimmingWhitespace() == root + "/.git",
            FileSystem.status(of: root + "/.git")?.kind == .file,
            FileSystem.status(of: record + "/locked") == nil,
            linked.state() == .none, FileSystem.status(of: record + "/sequencer") == nil
        else { throw .unsupported("expected another unlocked linked worktree") }
        let lock = try AtomicFile(record + "/index", lock: true)
        let headLock = try AtomicFile(record + "/HEAD", lock: true)
        let status = try linked.status()
        guard status.head.branchName == worktree.branchName else { throw .staleChange(path: root) }
        guard status.isClean, let tip = status.head.commitID else { throw .unsupported("dirty or unborn worktree") }
        if case .detached = status.head, try !branches().contains(where: { $0.tip == tip }) {
            throw .unsupported("create a branch for the detached tip before removal")
        }
        let index = try linked.readIndex()
        try index.validateForRestore(algorithm: objectFormat)
        // Verify the exact file set, including ignored entries, and all bytes even with stale stat data.
        var expected: Set<String> = [".git"]
        let checkout = try FileTransaction(root: root, git: record)
        defer { checkout.cleanUp() }
        for i in 0..<index.count {
            let path = index.pathString(i)
            try Self.validate(path)
            guard !index.skipsWorkingTree(i), !index.isIntentToAdd(i), index.mode(i).kind == .blob else {
                throw .unsupported("special index entry: \(path)")
            }
            expected.insert(path)
            try checkout.prepare(
                FileChange(kind: .deleted, path: path, old: index.version(i), new: nil),
                repository: linked, trustMode: true)
        }
        var directories = [""]
        var cursor = 0
        while cursor < directories.count {
            try Cancellation.check()
            let prefix = directories[cursor]
            cursor += 1
            let names: [String]
            do { names = try FileManager.default.contentsOfDirectory(atPath: root + "/" + prefix) } catch {
                throw .unsupported("cannot enumerate worktree")
            }
            for name in names {
                let path = prefix + name
                if FileSystem.status(of: root + "/" + path)?.kind == .directory {
                    directories.append(path + "/")
                } else if !expected.contains(path) {
                    throw .unsupported("extra worktree file: \(path)")
                }
            }
        }
        try lock.validate(replacing: nil)
        try headLock.validate(replacing: nil)
        let retired = common + "/swiftgit-removed-" + UUID().uuidString
        do throws(GitError) {
            try checkout.apply()
            try Cancellation.check()
            guard try linked.head() == status.head, FileSystem.status(of: record + "/locked") == nil else {
                throw .staleChange(path: root)
            }
            guard renamex_np(record, retired, UInt32(RENAME_EXCL)) == 0 else { throw .io(path: record, code: errno) }
        } catch {
            try checkout.undo()
            throw error
        }
        // Never recursively delete the working directory. Late arrivals stay on disk.
        guard unlink(root + "/.git") == 0 else {
            let code = errno
            if renamex_np(retired, record, UInt32(RENAME_EXCL)) == 0 {
                try checkout.undo()
            } else {
                throw .unsupported("recover worktree files from \(retired)")
            }
            throw .io(path: root, code: code)
        }
        for directory in directories.reversed() { rmdir(root + "/" + directory) }
        do { try FileManager.default.removeItem(atPath: retired) } catch {
            throw .unsupported("removed worktree, administrative files remain at \(retired)")
        }
    }
}
