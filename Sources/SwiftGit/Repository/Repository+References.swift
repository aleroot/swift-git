import Foundation

/// What `HEAD` points at.
public enum Head: Sendable, Hashable {
    /// On a branch. `tip` is `nil` when the branch has no commits yet.
    case branch(name: String, tip: ObjectID?)
    /// Not on any branch: a specific commit is checked out.
    case detached(ObjectID)

    /// The checked-out commit, if any.
    public var commitID: ObjectID? {
        switch self {
        case .branch(_, let tip): tip
        case .detached(let id): id
        }
    }

    public var branchName: String? {
        if case .branch(let name, _) = self { return name }
        return nil
    }
}

public struct Branch: Sendable, Hashable, Identifiable {
    public enum Kind: Sendable, Hashable {
        case local, remote
    }

    /// Short name: `main`, `origin/main`.
    public let name: String
    /// Full name: `refs/heads/main`, `refs/remotes/origin/main`.
    public let referenceName: String
    public let kind: Kind
    /// The commit the branch points at.
    public let tip: ObjectID
    /// Whether this is the branch `HEAD` is on.
    public let isCurrent: Bool
    /// Full reference name of the branch this one tracks.
    public let upstream: String?

    public var id: String { referenceName }
}

public struct Remote: Sendable, Hashable, Identifiable {
    public let name: String
    public let url: String?

    public var id: String { name }
}

/// A working tree attached to the repository (`git worktree`).
public struct Worktree: Sendable, Hashable, Identifiable {
    /// Root of the checked-out files.
    public let path: URL
    /// The repository's original working tree rather than a linked one.
    public let isMain: Bool
    /// The working tree this `Repository` instance was opened on.
    public let isCurrent: Bool

    /// Short local branch name, or nil for detached or unavailable HEAD.
    public let branchName: String?
    /// Whether Git has marked this checkout as locked against removal.
    public let isLocked: Bool

    public var id: URL { path }
}

/// An operation git is in the middle of.
public enum RepositoryState: String, Sendable, Hashable {
    case none, merge, rebase, cherryPick, revert, bisect
}

extension Repository {
    /// What is currently checked out.
    public func head() throws(GitError) -> Head {
        guard let reference = try references.reference(named: "HEAD") else {
            throw GitError.referenceNotFound("HEAD")
        }
        switch reference.target {
        case .direct(let id):
            return .detached(id)
        case .symbolic(let target):
            let resolved = try resolveCheckedOut(target)
            let name = resolved?.name ?? target
            return .branch(name: Self.shortName(name), tip: resolved?.id)
        }
    }

    /// Local and/or remote-tracking branches, sorted by name.
    public func branches(_ kind: Branch.Kind? = nil) throws(GitError) -> [Branch] {
        let configuration = configuration()
        let current = try references.reference(named: "HEAD").flatMap { reference -> String? in
            if case .symbolic(let target) = reference.target { return target }
            return nil
        }

        var branches: [Branch] = []
        for (branchKind, prefix) in [(Branch.Kind.local, "refs/heads/"), (.remote, "refs/remotes/")]
        where kind == nil || kind == branchKind {
            for reference in try references.references(withPrefix: prefix) {
                // Symbolic entries such as `origin/HEAD` are aliases, not branches.
                guard case .direct(let tip) = reference.target else { continue }
                branches.append(
                    Branch(
                        name: Self.shortName(reference.name),
                        referenceName: reference.name,
                        kind: branchKind,
                        tip: tip,
                        isCurrent: reference.name == current,
                        upstream: Self.upstream(of: reference.name, in: configuration)
                    ))
            }
        }
        return branches
    }

    /// References whose full name starts with `prefix`, e.g. `refs/tags/`.
    public func references(withPrefix prefix: String) throws(GitError) -> [Reference] {
        try references.references(withPrefix: prefix)
    }

    public func remotes() -> [Remote] {
        let configuration = configuration()
        return configuration.subsections(of: "remote").map {
            Remote(name: $0, url: configuration.string("remote", "url", subsection: $0))
        }
    }

    /// The main working tree (unless the repository is bare) and every linked one.
    public func worktrees() -> [Worktree] {
        func branch(in directory: String) -> String? {
            guard let head = FileSystem.text(of: directory + "/HEAD")?.trimmingWhitespace(),
                head.hasPrefix("ref: refs/heads/")
            else { return nil }
            return String(head.dropFirst("ref: refs/heads/".count))
        }
        var worktrees: [Worktree] = []
        let common = layout.commonDirectory
        if common.hasSuffix("/.git"), configuration().bool("core", "bare") != true {
            let path = FileSystem.parent(of: common)
            worktrees.append(
                Worktree(
                    path: URL(fileURLWithPath: path, isDirectory: true), isMain: true,
                    isCurrent: path == layout.workingDirectory, branchName: branch(in: common), isLocked: false))
        }
        let directory = FileSystem.join(common, "worktrees")
        for entry in FileSystem.entries(of: directory).sorted(by: { pathPrecedes($0.name, $1.name) }) {
            // Each linked worktree records where its `.git` file lives, possibly relative to the record.
            let record = FileSystem.join(directory, entry.name)
            guard let pointer = FileSystem.text(of: FileSystem.join(record, "gitdir")) else { continue }
            let path = FileSystem.parent(of: FileSystem.absolute(pointer.trimmingWhitespace(), relativeTo: record))
            worktrees.append(
                Worktree(
                    path: URL(fileURLWithPath: path, isDirectory: true), isMain: false,
                    isCurrent: path == layout.workingDirectory, branchName: branch(in: record),
                    isLocked: FileSystem.status(of: record + "/locked") != nil))
        }
        return worktrees
    }

    /// The multi-step operation in progress, if any.
    public func state() -> RepositoryState {
        func exists(_ name: String) -> Bool {
            FileSystem.status(of: FileSystem.join(layout.gitDirectory, name)) != nil
        }
        if exists("rebase-merge") || exists("rebase-apply") { return .rebase }
        if exists("MERGE_HEAD") { return .merge }
        if exists("CHERRY_PICK_HEAD") { return .cherryPick }
        if exists("REVERT_HEAD") { return .revert }
        if exists("BISECT_LOG") { return .bisect }
        return .none
    }

    private static func shortName(_ referenceName: String) -> String {
        for prefix in ["refs/heads/", "refs/remotes/", "refs/tags/"] where referenceName.hasPrefix(prefix) {
            return String(referenceName.dropFirst(prefix.count))
        }
        return referenceName
    }
}

extension Repository {
    /// Follows the reference of what is checked out. Like `git status`, a branch whose
    /// reference file is broken is taken to have no commits yet.
    func resolveCheckedOut(_ name: String) throws(GitError) -> (name: String, id: ObjectID?)? {
        do {
            return try references.resolve(name)
        } catch GitError.corrupted {
            return nil
        }
    }
}
