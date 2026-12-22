import Darwin

/// Where the parts of a repository live on disk.
struct RepositoryLayout: Sendable, Hashable {
    /// The git directory of this working tree (`.git`, or `.git/worktrees/<name>` for a linked one).
    let gitDirectory: String
    /// The directory shared by all working trees: objects, branches, configuration.
    let commonDirectory: String
    /// Root of the checked-out files; `nil` for a bare repository.
    let workingDirectory: String?

    /// Finds the repository containing `path`, searching upwards like `git` does.
    /// `path` may be a working tree, any directory inside one, or a git directory.
    static func discover(from path: String) throws(GitError) -> RepositoryLayout {
        var current = FileSystem.absolute(path, relativeTo: "/")
        while true {
            let dotGit = FileSystem.join(current, ".git")
            switch FileSystem.status(of: dotGit)?.kind {
            case .directory where isGitDirectory(dotGit):
                return try layout(gitDirectory: dotGit, workingDirectory: current)
            case .file:
                // Linked worktrees and submodules use a `.git` file pointing at the real directory.
                // Like git, a `.git` file that does not lead to a repository is an error: looking
                // further up would open some enclosing repository instead.
                guard let text = FileSystem.text(of: dotGit), text.hasPrefix("gitdir:") else {
                    throw GitError.notARepository(path: dotGit)
                }
                let target = FileSystem.absolute(text.dropFirst(7).trimmingWhitespace(), relativeTo: current)
                guard isGitDirectory(target) else { throw GitError.notARepository(path: target) }
                return try layout(gitDirectory: target, workingDirectory: current)
            default:
                break
            }
            if isGitDirectory(current) {
                return try layout(gitDirectory: current, workingDirectory: workingDirectory(ofGitDirectory: current))
            }
            let parent = FileSystem.parent(of: current)
            guard parent != current, !parent.isEmpty else { throw GitError.notARepository(path: path) }
            current = parent
        }
    }

    private static func layout(gitDirectory: String, workingDirectory: String?) throws(GitError) -> RepositoryLayout {
        var commonDirectory = gitDirectory
        if let pointer = FileSystem.text(of: FileSystem.join(gitDirectory, "commondir")) {
            commonDirectory = FileSystem.absolute(pointer.trimmingWhitespace(), relativeTo: gitDirectory)
        }
        // `core.worktree` moves the main working tree elsewhere, relative to the git directory.
        var workingDirectory = workingDirectory
        if commonDirectory == gitDirectory {
            let config = GitConfig(parsing: FileSystem.text(of: FileSystem.join(gitDirectory, "config")) ?? "")
            if let worktree = config.string("core", "worktree"), config.bool("core", "bare") != true {
                let location = FileSystem.absolute(worktree, relativeTo: gitDirectory)
                guard FileSystem.isDirectory(location) else { throw GitError.io(path: location, code: ENOENT) }
                workingDirectory = location
            }
        }
        return RepositoryLayout(
            gitDirectory: gitDirectory, commonDirectory: commonDirectory, workingDirectory: workingDirectory)
    }

    /// Whether `directory` is the working tree of a repository of its own: its `.git` is a git
    /// directory, or a file leading to one. A `.git` that is neither does not make one.
    static func holdsRepository(_ directory: String) -> Bool {
        let dotGit = FileSystem.join(directory, ".git")
        switch FileSystem.status(of: dotGit)?.kind {
        case .directory:
            return isGitDirectory(dotGit)
        case .file:
            guard let text = FileSystem.text(of: dotGit), text.hasPrefix("gitdir:") else { return false }
            return isGitDirectory(FileSystem.absolute(text.dropFirst(7).trimmingWhitespace(), relativeTo: directory))
        default:
            return false
        }
    }

    /// A directory with objects (or a pointer to them) and a `HEAD` git could use: a reference
    /// under `refs/` or an object ID. git skips a directory whose `HEAD` is anything else.
    private static func isGitDirectory(_ path: String) -> Bool {
        guard
            FileSystem.isDirectory(FileSystem.join(path, "objects"))
                || FileSystem.isFile(FileSystem.join(path, "commondir")),
            let head = FileSystem.text(of: FileSystem.join(path, "HEAD"))?.trimmingWhitespace()
        else { return false }
        if head.hasPrefix("ref:") { return head.dropFirst(4).trimmingWhitespace().hasPrefix("refs/") }
        return ObjectID(hex: String(head.prefix { !$0.isWhitespace })) != nil
    }

    /// Working tree of a git directory that was opened directly.
    private static func workingDirectory(ofGitDirectory path: String) -> String? {
        // A linked worktree records the location of its `.git` file.
        if let pointer = FileSystem.text(of: FileSystem.join(path, "gitdir")) {
            return FileSystem.parent(of: FileSystem.absolute(pointer.trimmingWhitespace(), relativeTo: path))
        }
        guard path.hasSuffix("/.git") else { return nil }
        let config = GitConfig(parsing: FileSystem.text(of: FileSystem.join(path, "config")) ?? "")
        return config.bool("core", "bare") == true ? nil : FileSystem.parent(of: path)
    }
}
