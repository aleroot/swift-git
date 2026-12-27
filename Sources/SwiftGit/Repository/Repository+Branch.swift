import Foundation

private final class ReferenceLock {
    let lock: AtomicFile
    let original: stat?

    init(_ path: String) throws(GitError) {
        lock = try AtomicFile(path, lock: true)
        original = try AtomicFile.original(at: path)
    }
}

extension Repository {
    /// Create a branch without switching. Defaults to the checked-out commit.
    @discardableResult
    public func createBranch(_ name: String, from start: ObjectID? = nil) throws(GitError) -> Branch {
        try Cancellation.check()
        let ref = "refs/heads/" + name
        try Self.validateBranch(ref)
        guard !name.hasPrefix("-"), name != "HEAD" else { throw .invalidRevision(name) }
        let currentTip = try head().commitID
        guard let tip = start ?? currentTip else { throw .referenceNotFound("HEAD") }
        _ = try objects.node(tip)
        for slash in name.utf8.indices where name.utf8[slash] == 47 {
            let prefix = "refs/heads/" + String(decoding: name.utf8[..<slash], as: UTF8.self)
            guard try references.reference(named: prefix) == nil else { throw .unsupported("branch prefix in use") }
        }
        guard try references.reference(named: ref) == nil,
            try references.references(withPrefix: ref + "/").isEmpty
        else {
            throw .unsupported("branch already exists or contains other branches: \(name)")
        }
        // An unborn branch has no ref file but HEAD already reserves its name.
        try checkWorktrees(ref)
        try publishReference(
            ref, replacing: nil, with: tip, signer: configuredSigner(),
            message: "branch: Created from " + (start?.hex ?? "HEAD"), logHead: false)
        return Branch(
            name: name, referenceName: ref, kind: .local, tip: tip, isCurrent: false,
            upstream: Self.upstream(of: ref, in: configuration()))
    }

    /// Delete a local branch. Without `force`, refuses a tip not merged into HEAD.
    /// The current branch and one checked out or being rebased in any worktree are never deleted.
    /// The branch's `branch.<name>` configuration (upstream tracking) is left in place.
    public func deleteBranch(_ name: String, force: Bool = false) throws(GitError) {
        try Cancellation.check()
        let ref = "refs/heads/" + name
        try Self.validateBranch(ref)
        guard !name.hasPrefix("-"), name != "HEAD" else { throw .invalidRevision(name) }
        let git = try Self.physical(layout.gitDirectory)
        // Hold HEAD across the guards and the deletion: a concurrent switch or commit cannot
        // move HEAD onto this branch between the check and the removal. The lock order matches
        // publishReference (HEAD before the branch ref), so the two cannot deadlock.
        let headLock = try AtomicFile(git + "/HEAD", lock: true)
        let headStamp = try AtomicFile.original(at: git + "/HEAD")
        guard let tip = try references.localBranchTip(named: ref) else { throw .referenceNotFound(ref) }
        let head = try head()
        guard head.branchName != name else { throw .unsupported("cannot delete the current branch") }
        try checkWorktrees(ref)
        if !force {
            guard let headTip = head.commitID else { throw .unsupported("unborn HEAD") }
            guard try mergeBase(headTip, tip) == tip else { throw .unsupported("branch not merged: \(name)") }
        }
        let common = try Self.physical(layout.commonDirectory)
        // A packed-only branch may have no loose directory left; the lock still needs one.
        try Self.ensureDirectory(FileSystem.parent(of: common + "/" + ref), below: common)
        // Pin existing checkouts during publication. A worktree created during
        // the merge-base walk must also be checked under the branch lock.
        var locks: [ReferenceLock] = []
        if !force, let current = head.branchName {
            let currentRef = "refs/heads/" + current
            try Self.validateBranch(currentRef)
            try Self.ensureDirectory(FileSystem.parent(of: common + "/" + currentRef), below: common)
            locks.append(try ReferenceLock(common + "/" + currentRef))
        }
        let directories = try worktreeDirectories()
        for directory in directories where directory != git {
            locks.append(try ReferenceLock(directory + "/HEAD"))
        }
        defer {
            withExtendedLifetime(locks) {}
            withExtendedLifetime(headLock) {}
        }
        try references.deleteBranch(named: ref, expecting: tip) { () throws(GitError) in
            try headLock.validate(replacing: headStamp)
            for other in locks { try other.lock.validate(replacing: other.original) }
            guard try worktreeDirectories() == directories, try self.head() == head else {
                throw .staleChange(path: "HEAD")
            }
            try checkWorktrees(ref)
        }
        let log = common + "/logs/" + ref
        // Git prunes directories the deletion empties, so the name can be reused as a branch.
        Self.pruneEmptyParents(of: common + "/" + ref, stoppingAt: common + "/refs/heads")
        Self.pruneEmptyParents(of: log, stoppingAt: common + "/logs/refs/heads")
    }

    /// Remove empty parent directories of `path`, stopping at `boundary` (kept) or the first
    /// directory that still holds something. Best effort: a non-empty directory is left alone.
    private static func pruneEmptyParents(of path: String, stoppingAt boundary: String) {
        var parent = FileSystem.parent(of: path)
        while parent != boundary, parent.hasPrefix(boundary + "/") {
            let ancestor = FileSystem.parent(of: parent)
            guard let fd = FileDescriptor(opening: ancestor, flags: O_DIRECTORY | O_NOFOLLOW_ANY),
                unlinkat(fd.rawValue, String(parent.dropFirst(ancestor.count + 1)), AT_REMOVEDIR) == 0
            else { break }
            parent = ancestor
        }
    }
}
