import Foundation

extension Repository {
    /// Git's stash stack, newest first. Use an entry's newID to apply that exact stash.
    public func stashes(limit: Int = 100) throws(GitError) -> [ReflogEntry] {
        try reflog("refs/stash", limit: limit)
    }

    /// Save tracked edits and staging in a two-parent Git stash. Untracked files stay on disk.
    @discardableResult
    public func stash(message: String, author: Signature) throws(GitError) -> ObjectID {
        try stashTransaction { (base, index, transaction) throws(GitError) in
            var options = DiffOptions()
            options.detectRenames = false
            options.includeUntracked = false
            let baseTree = try objects.node(base).treeID
            let staged = try differ.changes(from: baseTree, to: index)
            let unstaged = try changes(.unstaged, options: options)
            guard !staged.isEmpty || !unstaged.isEmpty else { throw .unsupported("nothing to stash") }
            let config = configuration()
            guard let (directory, filter) = workingTree(config) else { throw .bareRepository }
            let root = try Self.physical(directory)
            let store = try writableObjects()
            let indexTree = try store.writeTree(index, objects: objects)
            let indexCommit = try store.writeCommit(
                tree: indexTree, parents: [base], message: "index on " + base.abbreviated(),
                author: author, committer: author)
            // Construct a second, private index so the real index is never used as scratch space.
            let temp = try Self.physical(layout.gitDirectory) + "/swiftgit-index-" + UUID().uuidString
            let output = try AtomicFile(temp)
            var edits = [GitIndex.Edit]()
            for change in unstaged {
                let name = change.path
                try Self.validate(name)
                let range = try index.check(name, expected: change.old)
                if let new = change.new {
                    guard new.mode == .blob || new.mode == .executable else {
                        throw .unsupported("stash of \(name)")
                    }
                    try validateCheckout(name, config: config, filter: filter)
                    let path = root + "/" + name
                    guard let info = try AtomicFile.original(at: path), info.st_size <= Inflater.maximumSize,
                        let bytes = try FileSystem.contents(of: path, noFollow: true),
                        ObjectHasher.id(of: .blob, content: bytes, algorithm: objectFormat) == new.id
                    else { throw .staleChange(path: name) }
                    _ = try store.write(bytes, as: .blob)
                }
                edits.append(.init(path: name, positions: range, replacement: change.new))
            }
            try index.write(edits, to: output, algorithm: objectFormat)
            try output.publish(replacing: nil)
            defer { unlink(temp) }
            let work = try GitIndex.read(path: temp, algorithm: objectFormat)
            let tree = try store.writeTree(work, objects: objects)
            let id = try store.writeCommit(
                tree: tree, parents: [base, indexCommit], message: message, author: author, committer: author)
            let previous = try references.reference(named: "refs/stash")
            var old: ObjectID?
            if let previous {
                guard case .direct(let tip) = previous.target else { throw .unsupported("symbolic stash") }
                old = tip
            }
            // Reset only the bytes saved above. A second working scan could include a
            // later edit that the stash would then overwrite without recording it.
            let working = try differ.changes(from: baseTree, to: tree)
            try prepareStash(transaction, index: index, staged: staged, working: working, reverse: true)
            try transaction.apply()
            guard try head().commitID == base else { throw .staleChange(path: "HEAD") }
            try publishReference(
                "refs/stash", replacing: old, with: id, signer: author, message: message, logHead: false)
            return id
        }
    }

    /// Restore the stash's staging and working changes on its original clean base. Keeps the stash.
    public func applyStash(_ id: ObjectID) throws(GitError) {
        _ = try stashTransaction { (base, index, transaction) throws(GitError) in
            let saved = try commit(id)
            guard saved.parentIDs.count == 2, saved.parentIDs[0] == base,
                try commit(saved.parentIDs[1]).parentIDs == [base]
            else {
                throw .unsupported("expected a tracked stash on the current commit")
            }
            var options = DiffOptions()
            options.includeUntracked = false
            options.detectRenames = false
            guard try status(options: options).isClean else { throw .unsupported("dirty worktree") }
            let baseTree = try objects.node(base).treeID
            let staged = try differ.changes(from: baseTree, to: objects.node(saved.parentIDs[1]).treeID)
            let working = try differ.changes(from: baseTree, to: saved.treeID)
            try prepareStash(transaction, index: index, staged: staged, working: working, reverse: false)
            try transaction.apply()
            guard try head().commitID == base else { throw .staleChange(path: "HEAD") }
            return id
        }
    }

    private func stashTransaction(
        _ action: (ObjectID, GitIndex, FileTransaction) throws(GitError) -> ObjectID
    ) throws(GitError) -> ObjectID {
        try Cancellation.check()
        guard let directory = layout.workingDirectory else { throw .bareRepository }
        let git = try Self.physical(layout.gitDirectory)
        let lock = try AtomicFile(git + "/index", lock: true)
        let headLock = try AtomicFile(git + "/HEAD", lock: true)
        guard state() == .none, FileSystem.status(of: git + "/sequencer") == nil, let base = try head().commitID else {
            throw .unsupported("stash requires an idle checkout with a commit")
        }
        let index = try readIndex()
        try index.validateForRestore(algorithm: objectFormat)
        guard index.conflicts.isEmpty else { throw .unsupported("unmerged paths") }
        let transaction = try FileTransaction(root: Self.physical(directory), git: git)
        defer { transaction.cleanUp() }
        try headLock.validate(replacing: nil)
        try lock.validate(replacing: nil)
        do throws(GitError) {
            let result = try action(base, index, transaction)
            statCache.removeAll()
            return result
        } catch {
            try transaction.undo()
            throw error
        }
    }

    private func prepareStash(
        _ transaction: FileTransaction, index: GitIndex, staged: [FileChange],
        working: [FileChange], reverse: Bool
    ) throws(GitError) {
        let config = configuration()
        guard let filter = workingTree(config)?.filter else { throw .bareRepository }
        let trust = config.bool("core", "filemode") ?? true
        var edits = [GitIndex.Edit]()
        for change in staged + working {
            try Self.validate(change.path)
            guard change.old == nil || change.old?.mode.kind == .blob,
                change.new == nil || change.new?.mode.kind == .blob,
                change.path.split(separator: "/").last?.lowercased() != ".gitattributes"
            else { throw .unsupported("stash path: \(change.path)") }
            try validateCheckout(change.path, config: config, filter: filter)
        }
        for change in staged {
            let range = try index.check(change.path, expected: reverse ? change.new : change.old)
            let value = reverse ? change.old : change.new
            if let id = value?.id { _ = try checkedBlob(id) }
            edits.append(.init(path: change.path, positions: range, replacement: value))
        }
        for change in working {
            let old = reverse ? change.new : change.old
            let new = reverse ? change.old : change.new
            guard let edit = FileChange(path: change.path, old: old, new: new) else { continue }
            try transaction.prepare(edit, repository: self, trustMode: trust)
        }
        if !edits.isEmpty {
            let path = try Self.physical(layout.gitDirectory) + "/index"
            try transaction.prepareIndex(
                index, edits: edits, path: path, original: AtomicFile.original(at: path), algorithm: objectFormat)
        }
    }
}
