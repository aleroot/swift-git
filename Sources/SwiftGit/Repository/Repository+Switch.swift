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

    /// Fast-forward the current branch to a local branch's tip, preserving unrelated edits.
    /// A moved tip fails with `GitError.staleChange(path:)`; a tip that is not a descendant
    /// of the current one is refused.
    public func mergeFastForward(_ branch: Branch) throws(GitError) {
        guard branch.kind == .local else { throw .unsupported("expected a local branch") }
        try fastForward(branch.referenceName, expectedTip: branch.tip)
    }

    /// Fast-forward the current branch to the tip of the local branch named `name`.
    public func mergeFastForward(to name: String) throws(GitError) {
        try fastForward("refs/heads/" + name, expectedTip: nil)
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
        let (checkout, indexStamp) = try prepareCheckout(
            from: old, to: tip, root: root, git: git, indexPath: indexPath)
        defer { checkout.cleanUp() }
        if let signer = configuredSigner() {
            try Self.ensureDirectory(git + "/logs", below: git)
            let message =
                "checkout: moving from \(source.branchName ?? old.hex) to \(target.dropFirst("refs/heads/".count))"
            let entry = "\(old.hex) \(tip.hex) \(try signer.gitIdentity())\t\(message)\n"
            try checkout.append(Array(entry.utf8), to: git + "/logs/HEAD")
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

    private func fastForward(_ target: String, expectedTip: ObjectID?) throws(GitError) {
        try Cancellation.check()
        guard let root = layout.workingDirectory else { throw .bareRepository }
        try Self.validateBranch(target)
        let git = try Self.physical(layout.gitDirectory)
        let common = try Self.physical(layout.commonDirectory)
        let indexPath = git + "/index"
        let indexLock = try AtomicFile(indexPath, lock: true)
        let headLock = try AtomicFile(git + "/HEAD", lock: true)
        guard let headStamp = try AtomicFile.original(at: git + "/HEAD") else { throw .referenceNotFound("HEAD") }
        guard let head = try references.reference(named: "HEAD"),
            case .symbolic(let current) = head.target, current.hasPrefix("refs/heads/")
        else { throw .unsupported("HEAD is not on a local branch") }
        guard let old = try references.localBranchTip(named: current) else { throw .unsupported("unborn HEAD") }
        guard let tip = try references.localBranchTip(named: target) else {
            if expectedTip != nil { throw .staleChange(path: target) }
            throw .referenceNotFound(target)
        }
        if let expectedTip, expectedTip != tip { throw .staleChange(path: target) }
        func validateState() throws(GitError) {
            guard state() == .none, FileSystem.status(of: git + "/sequencer") == nil else {
                throw .unsupported("operation in progress")
            }
            try checkWorktrees(current, current: git)
        }
        try validateState()
        if tip == old { return }
        guard try mergeBase(old, tip) == old else { throw .unsupported("not a fast-forward: \(target)") }
        let (checkout, indexStamp) = try prepareCheckout(
            from: old, to: tip, root: root, git: git, indexPath: indexPath)
        defer { checkout.cleanUp() }
        let refPath = common + "/" + current
        try Self.ensureDirectory(FileSystem.parent(of: refPath), below: common)
        let refLock = try AtomicFile(refPath, lock: true, creationMode: 0o644)
        let refStamp = try AtomicFile.original(at: refPath)
        guard try references.localBranchTip(named: current) == old else { throw .staleChange(path: current) }
        try refLock.write(Array((tip.hex + "\n").utf8).span)
        if let signer = configuredSigner() {
            let message = "merge \(target.dropFirst("refs/heads/".count)): Fast-forward"
            let entry = Array("\(old.hex) \(tip.hex) \(try signer.gitIdentity())\t\(message)\n".utf8)
            try Self.ensureDirectory(FileSystem.parent(of: common + "/logs/" + current), below: common)
            try Self.ensureDirectory(git + "/logs", below: git)
            try checkout.append(entry, to: common + "/logs/" + current)
            try checkout.append(entry, to: git + "/logs/HEAD")
        }
        try indexLock.validate(replacing: indexStamp)
        do throws(GitError) {
            try checkout.apply()
            try indexLock.validate(replacing: nil)
            guard try references.localBranchTip(named: target) == tip,
                try references.localBranchTip(named: current) == old
            else { throw .staleChange(path: target) }
            try validateState()
            try headLock.validate(replacing: headStamp)
            // The branch ref moves last; HEAD stays symbolic to it throughout.
            try refLock.publish(replacing: refStamp, synchronize: true)
        } catch {
            try checkout.undo()
            throw error
        }
        statCache.removeAll()
    }

    /// Stage the tree difference `old`→`tip` in one transaction: working files and index,
    /// refusing any path whose index entry or working copy moved. The caller holds index.lock
    /// and HEAD.lock, appends reflogs, then applies the transaction and publishes the reference.
    private func prepareCheckout(
        from old: ObjectID, to tip: ObjectID, root: String, git: String, indexPath: String
    ) throws(GitError) -> (checkout: FileTransaction, indexStamp: stat?) {
        let indexStamp = try AtomicFile.original(at: indexPath)
        let index = try readIndex()
        try index.validateForRestore(algorithm: objectFormat)
        let config = configuration()
        guard config.bool("core", "sparsecheckout") != true else { throw .unsupported("sparse checkout") }
        for i in 0..<index.count where index.stage(i) != 0 || index.skipsWorkingTree(i) {
            throw .unsupported("conflicted or sparse index")
        }
        let changes = try differ.changes(from: objects.node(old).treeID, to: objects.node(tip).treeID)
        let checkout = try FileTransaction(root: Self.physical(root), git: git)
        do throws(GitError) {
            guard let filter = workingTree(config)?.filter else { throw .bareRepository }
            let trustMode = config.bool("core", "filemode") ?? true
            var edits: [GitIndex.Edit] = []
            for change in changes {
                try Cancellation.check()
                let name = change.path
                try Self.validate(name)
                guard !name.contains("\u{fffd}"),
                    name.split(separator: "/").last?.lowercased() != ".gitattributes",
                    [change.old, change.new].compactMap({ $0 }).allSatisfy({
                        $0.mode == .blob || $0.mode == .executable
                    })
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
            return (checkout, indexStamp)
        } catch {
            checkout.cleanUp()
            throw error
        }
    }

    func worktreeDirectories() throws(GitError) -> [String] {
        let common = try Self.physical(layout.commonDirectory)
        var directories = [common]
        let linked = common + "/worktrees"
        if FileSystem.status(of: linked) != nil {
            do {
                directories += try FileManager.default.contentsOfDirectory(atPath: linked).map { linked + "/" + $0 }
            } catch { throw .unsupported("cannot inspect linked worktrees") }
        }
        return directories.sorted()
    }

    func checkWorktrees(_ target: String, current: String? = nil) throws(GitError) {
        let common = try Self.physical(layout.commonDirectory)
        for directory in try worktreeDirectories() where directory != current {
            let store = FilesReferenceStore(gitDirectory: directory, commonDirectory: common)
            guard let head = try store.reference(named: "HEAD") else { throw .referenceNotFound(directory + "/HEAD") }
            func rebasing(_ kind: String) throws(GitError) -> Bool {
                let path = directory + "/" + kind + "/head-name"
                guard let bytes = try FileSystem.contents(of: path, noFollow: true) else { return false }
                return String(decoding: bytes, as: UTF8.self).trimmingWhitespace() == target
            }
            guard head.target != .symbolic(target),
                try !rebasing("rebase-merge"), try !rebasing("rebase-apply")
            else { throw .unsupported("branch in use by another worktree") }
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
