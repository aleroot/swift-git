import Foundation
import Synchronization

#if !os(macOS)
    #error("SwiftGit requires macOS 27.3 or later")
#endif

/// A local git repository. Queries are read-only. Serialize mutations with editor saves and other writers.
///
/// Open one per repository and keep it. Every call reads the current references, index and
/// working tree, so results always reflect what is on disk; what an instance keeps between
/// calls is what cannot go stale: objects, the shape of history, and the hash of a working
/// tree file for as long as the file's `lstat` data stays the same. That is why a call on an
/// instance that has answered before is faster than the first one.
///
/// The type is `Sendable` and safe to call from any thread or task. Its methods are
/// synchronous and read the disk, so call them off the main actor; inside, the working tree
/// is read and files are compared on several cores.
public final class Repository: Sendable {
    /// The user-level surroundings a repository is read in. Injected so that
    /// sandboxed apps and tests control what is consulted outside the repository.
    public struct Environment: Sendable, Hashable {
        /// Where `~/.gitconfig` and `~/.config/git/ignore` are looked up; `nil` skips them.
        public var homeDirectory: URL?

        public init(homeDirectory: URL?) {
            self.homeDirectory = homeDirectory
        }

        /// The current user's home directory (the container, for a sandboxed app).
        public static var current: Environment {
            Environment(homeDirectory: URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true))
        }

        /// Only the repository's own configuration is used.
        public static let isolated = Environment(homeDirectory: nil)
    }

    /// The git directory of this working tree.
    public let gitDirectory: URL
    /// The git directory shared by all working trees of the repository.
    public let commonDirectory: URL
    /// Root of the checked-out files; `nil` for a bare repository.
    public let workingDirectory: URL?
    /// The hash function object IDs use.
    public let objectFormat: HashAlgorithm

    let layout: RepositoryLayout
    let environment: Environment
    let objects: ObjectDatabase
    let references: any ReferenceStore
    /// Blob IDs of edited working tree files, kept for as long as the files stay as they are.
    let statCache = StatCache()
    private let memoryPressureRegistration: UInt64

    /// Opens the repository that contains `url`, which may be the working tree
    /// root, any directory inside it, or a git directory.
    public init(at url: URL, environment: Environment = .current) throws(GitError) {
        let layout = try RepositoryLayout.discover(from: url.path)
        self.layout = layout
        self.environment = environment
        gitDirectory = URL(fileURLWithPath: layout.gitDirectory, isDirectory: true)
        commonDirectory = URL(fileURLWithPath: layout.commonDirectory, isDirectory: true)
        workingDirectory = layout.workingDirectory.map { URL(fileURLWithPath: $0, isDirectory: true) }

        let config = Self.loadConfiguration(layout, environment)
        // From version 1 on, an extension changes how the repository has to be read. Only the
        // repository's own file counts here, as in git.
        let own = GitConfig(parsing: FileSystem.text(of: FileSystem.join(layout.commonDirectory, "config")) ?? "")
        let version = own.string("core", "repositoryformatversion").flatMap { Int($0) } ?? 0
        guard version <= 1 else { throw GitError.unsupported("repository format version \(version)") }
        if version == 1, let name = own.names(in: "extensions").first(where: { !Self.knownExtensions.contains($0) }) {
            throw GitError.unsupported("repository extension '\(name)'")
        }
        let format = config.string("extensions", "objectformat") ?? "sha1"
        guard let algorithm = HashAlgorithm(rawValue: format.lowercased()) else {
            throw GitError.unsupported("object format '\(format)'")
        }
        if let storage = config.string("extensions", "refstorage"), storage.lowercased() != "files" {
            throw GitError.unsupported("reference storage '\(storage)'")
        }
        objectFormat = algorithm
        let objects = ObjectDatabase(
            directory: FileSystem.join(layout.commonDirectory, "objects"), algorithm: algorithm)
        self.objects = objects
        references = FilesReferenceStore(gitDirectory: layout.gitDirectory, commonDirectory: layout.commonDirectory)
        // Caches hold nothing that cannot be read again: under memory pressure they go.
        let statCache = statCache
        memoryPressureRegistration = MemoryPressureRelief.shared.register {
            objects.purge()
            statCache.removeAll()
        }
    }

    /// The extensions that are supported, are checked for a supported value, or only matter to
    /// whoever writes to the repository.
    private static let knownExtensions: Set<String> = [
        "noop", "noop-v1", "preciousobjects", "partialclone", "objectformat", "compatobjectformat", "refstorage",
        "worktreeconfig", "relativeworktrees",
    ]

    deinit {
        MemoryPressureRelief.shared.unregister(memoryPressureRegistration)
    }

    /// Releases everything this instance has cached: objects read recently, the commits that
    /// history walks have visited, and the hashes of edited files. Nothing depends on it; the
    /// library does the same by itself when the system reports memory pressure.
    public func purgeCaches() {
        objects.purge()
        statCache.removeAll()
    }

    // MARK: Objects

    public func object(_ id: ObjectID) throws(GitError) -> RawObject {
        try objects.object(id)
    }

    /// Type and size of an object, without reading its content: what to check
    /// before loading a blob that may be large.
    public func header(of id: ObjectID) throws(GitError) -> ObjectHeader {
        guard let header = try objects.header(id) else { throw GitError.objectNotFound(id.hex) }
        return header
    }

    public func commit(_ id: ObjectID) throws(GitError) -> Commit {
        try objects.commit(id)
    }

    public func tree(_ id: ObjectID) throws(GitError) -> Tree {
        try objects.tree(id)
    }

    public func tag(_ id: ObjectID) throws(GitError) -> Tag {
        try objects.tag(id)
    }

    /// Content of a blob.
    public func blob(_ id: ObjectID) throws(GitError) -> [UInt8] {
        try objects.object(id, as: .blob).data
    }

    /// Content of the file at `path` as of `revision` (a commit, tag or tree),
    /// like `git show <revision>:<path>`. `nil` when there is no such file.
    public func blob(at path: String, in revision: ObjectID) throws(GitError) -> [UInt8]? {
        let tree = try objects.peel(revision, to: .tree)
        guard let entry = try differ.entry(at: path, in: tree), entry.mode.kind != .tree else {
            return nil
        }
        return try ContentLoader(objects: objects)
            .bytes(of: FileVersion(mode: entry.mode, id: entry.id, source: .objectDatabase), at: path)
    }

    /// Resolves a revision expression such as `HEAD~2`, `main`, `origin/main`,
    /// `v1.0^{commit}`, `1a2b3c4`, `@{upstream}` or `HEAD:README.md`.
    public func resolve(_ revision: String) throws(GitError) -> ObjectID {
        let configuration = configuration()
        return try RevisionParser(objects: objects, references: references, algorithm: objectFormat) { branch in
            Self.upstream(of: branch, in: configuration)
        }.resolve(revision)
    }

    // MARK: History

    /// Commits reachable from `start` (default `HEAD`), newest first.
    /// - Parameters:
    ///   - start: the commit to start from; `nil` means `HEAD`.
    ///   - limit: maximum number of commits to return.
    ///   - path: only the commits that changed this file or directory, with history
    ///     simplified as `git log -- <path>` simplifies it: a commit that has the path exactly
    ///     as one of its parents has it is left out, and only that parent is followed.
    public func log(from start: ObjectID? = nil, limit: Int? = nil, path: String? = nil) throws(GitError) -> [Commit] {
        try Cancellation.run { () throws(GitError) -> [Commit] in
            var start = start
            if start == nil { start = try references.resolve("HEAD")?.id }
            guard let start else { return [] }
            return try graph().log(from: [start], limit: limit, touching: path)
        }
    }

    /// Like `log(from:limit:path:)`, keeping only the commits that match `filter`.
    /// `limit` counts the commits that match, not the commits walked. Path simplification
    /// happens first, exactly as without a filter; the filter then applies to what is left.
    public func log(
        from start: ObjectID? = nil, limit: Int? = nil, path: String? = nil, matching filter: LogFilter
    ) throws(GitError) -> [Commit] {
        try Cancellation.run { () throws(GitError) -> [Commit] in
            var start = start
            if start == nil { start = try references.resolve("HEAD")?.id }
            guard let start else { return [] }
            return try graph().log(from: [start], limit: limit, touching: path, matching: filter)
        }
    }

    /// The best common ancestor of two commits: where a branch forked off.
    public func mergeBase(_ first: ObjectID, _ second: ObjectID) throws(GitError) -> ObjectID? {
        try Cancellation.run { () throws(GitError) -> ObjectID? in
            try graph().mergeBase(first, second)
        }
    }

    /// How many commits `local` has that `upstream` lacks, and vice versa.
    public func aheadBehind(local: ObjectID, upstream: ObjectID) throws(GitError) -> (ahead: Int, behind: Int) {
        try Cancellation.run { () throws(GitError) -> (ahead: Int, behind: Int) in
            try graph().aheadBehind(local: local, upstream: upstream)
        }
    }

    // MARK: Internals

    func configuration() -> GitConfig {
        Self.loadConfiguration(layout, environment)
    }

    private func graph() -> CommitGraph {
        CommitGraph(objects: objects, differ: differ, shallow: shallowCommits())
    }

    /// Commits whose parents a shallow clone left out: to git, they have none.
    func shallowCommits() -> Set<ObjectID> {
        var shallow: Set<ObjectID> = []
        for line in (FileSystem.text(of: FileSystem.join(layout.commonDirectory, "shallow")) ?? "").split(
            whereSeparator: \.isNewline)
        {
            if let id = ObjectID(hex: String(line)) { shallow.insert(id) }
        }
        return shallow
    }

    /// User, repository and worktree configuration, later ones taking precedence.
    private static func loadConfiguration(_ layout: RepositoryLayout, _ environment: Environment) -> GitConfig {
        var paths: [String] = []
        if let home = environment.homeDirectory?.path {
            paths += [FileSystem.join(home, ".config/git/config"), FileSystem.join(home, ".gitconfig")]
        }
        paths.append(FileSystem.join(layout.commonDirectory, "config"))
        let loader = ConfigLoader(
            homeDirectory: environment.homeDirectory?.path, gitDirectory: layout.gitDirectory)
        var config = GitConfig()
        for path in paths {
            if let file = loader.load(path) { config.merge(file) }
        }
        if config.bool("extensions", "worktreeconfig") == true,
            let file = loader.load(FileSystem.join(layout.gitDirectory, "config.worktree"))
        {
            config.merge(file)
        }
        return config
    }

    /// Full reference name of the branch `branch` (a full `refs/heads/…` name) tracks.
    static func upstream(of branch: String, in configuration: GitConfig) -> String? {
        guard branch.hasPrefix("refs/heads/") else { return nil }
        let name = String(branch.dropFirst("refs/heads/".count))
        guard let remote = configuration.string("branch", "remote", subsection: name),
            let merge = configuration.string("branch", "merge", subsection: name)
        else { return nil }
        if remote == "." { return merge }
        guard merge.hasPrefix("refs/heads/") else { return nil }
        return "refs/remotes/\(remote)/\(merge.dropFirst("refs/heads/".count))"
    }
}

/// Case-insensitive substring filters over the commits a walk selects.
///
/// Unlike git's regex `--author` and `--grep`, `author` and `message` match plain
/// case-insensitive substrings. `since` and `until` bound the committer date and only hide
/// commits: the walk still follows their parents, because commit dates can be skewed. That
/// is git's `--since-as-filter` behaviour; `git log --since` instead stops the walk at the
/// cutoff and can miss commits a skewed date hides behind an older one.
public struct LogFilter: Sendable, Hashable {
    /// Case-insensitive substring of the author's `Name <email>`. An empty string means no constraint.
    public var author: String?
    /// Case-insensitive substring of the full commit message. An empty string means no constraint.
    public var message: String?
    /// Keep commits whose committer date is at or after this Unix time, in seconds.
    public var since: Int64?
    /// Keep commits whose committer date is at or before this Unix time, in seconds.
    public var until: Int64?

    public init() {}

    /// The constraints that are actually set; an empty string constrains nothing.
    private var activeAuthor: String? { author.flatMap { $0.isEmpty ? nil : $0 } }
    private var activeMessage: String? { message.flatMap { $0.isEmpty ? nil : $0 } }

    /// Whether no constraint is set, so the unfiltered fast path can be used.
    var isEmpty: Bool { activeAuthor == nil && activeMessage == nil && since == nil && until == nil }

    /// Whether the author or message constraint forces a decode during the walk.
    var decodesDuringWalk: Bool { activeAuthor != nil || activeMessage != nil }

    /// Whether a decoded commit passes the author and message constraints.
    func matches(_ commit: Commit) -> Bool {
        if let author = activeAuthor,
            "\(commit.author.name) <\(commit.author.email)>".range(of: author, options: .caseInsensitive) == nil
        {
            return false
        }
        if let message = activeMessage, commit.message.range(of: message, options: .caseInsensitive) == nil {
            return false
        }
        return true
    }
}
