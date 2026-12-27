import Foundation

extension Repository {
    /// Commit the entire index without altering working files. Supports initial, ordinary
    /// and detached unsigned commits. Fails when signing or commit hooks are required.
    /// With `amend`, replaces the HEAD commit (keeping its parents) instead of adding a child;
    /// an unchanged tree is allowed so the message alone can be rewritten. Amending an unborn
    /// branch is refused.
    @discardableResult
    public func createCommit(
        message: String, author: Signature, committer: Signature? = nil, amend: Bool = false
    ) throws(GitError) -> ObjectID {
        try Cancellation.check()
        guard layout.workingDirectory != nil else { throw .bareRepository }
        let git = try Self.physical(layout.gitDirectory)
        let common = try Self.physical(layout.commonDirectory)
        let config = configuration()
        guard config.bool("commit", "gpgsign") != true, config.string("core", "hookspath") == nil,
            state() == .none, FileSystem.status(of: git + "/sequencer") == nil
        else { throw .unsupported("commit requires signing, custom hooks or operation in progress") }
        for hook in ["pre-commit", "prepare-commit-msg", "commit-msg", "post-commit", "reference-transaction"] {
            if access(common + "/hooks/" + hook, X_OK) == 0 { throw .unsupported("commit hook: \(hook)") }
        }
        let indexLock = try AtomicFile(git + "/index", lock: true)
        let stamp = try AtomicFile.original(at: git + "/index")
        let index = try readIndex()
        try index.validateForRestore(algorithm: objectFormat)
        guard let head = try references.reference(named: "HEAD") else { throw .referenceNotFound("HEAD") }
        let ref: String
        let parent: ObjectID?
        switch head.target {
        case .direct(let id):
            ref = "HEAD"
            parent = id
        case .symbolic(let name):
            try Self.validateBranch(name)
            ref = name
            switch try references.reference(named: name)?.target {
            case nil: parent = nil
            case .direct(let id): parent = id
            case .symbolic: throw .unsupported("symbolic branch")
            }
        }
        // Refuse an unborn branch before writing anything, so a rejected amend leaves no object.
        if amend {
            guard parent != nil else { throw .unsupported("amend requires an existing commit") }
        }
        let writer = try writableObjects()
        let tree = try writer.writeTree(index, objects: objects)
        let parents: [ObjectID]
        if amend, let parent {
            parents = try commit(parent).parentIDs
        } else {
            if let parent {
                guard try objects.node(parent).treeID != tree else { throw .unsupported("nothing staged") }
            } else if index.count == 0 {
                throw .unsupported("nothing staged")
            }
            parents = parent.map { [$0] } ?? []
        }
        let signer = committer ?? author
        let id = try writer.writeCommit(
            tree: tree, parents: parents, message: message,
            author: author, committer: signer)
        try indexLock.validate(replacing: stamp)
        guard try references.reference(named: "HEAD") == head else { throw .staleChange(path: "HEAD") }
        let subject = String(message.prefix { !$0.isNewline })
        try publishReference(
            ref, replacing: parent, with: id, signer: signer,
            message: (amend ? "commit (amend): " : "commit: ") + subject, logHead: true)
        return id
    }
}
