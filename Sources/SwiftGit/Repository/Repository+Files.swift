import Foundation

/// Tracked includes missing index paths. Working tree includes present tracked
/// paths and visible untracked paths. Nested repositories are single entries.
public enum FileScope: Sendable, Hashable {
    case tracked, untracked, workingTree
}

public struct SearchMatch: Sendable, Hashable {
    public let path: String
    /// One-based line number.
    public let line: Int
    public let text: String
    /// The decoded lines before the match, nearest last. Empty when no context was requested.
    public let before: [String]
    /// The decoded lines after the match, nearest first. Empty when no context was requested.
    public let after: [String]
}

/// How to search working files. The defaults match a literal, case-sensitive content search.
public struct SearchOptions: Sendable, Hashable {
    /// What to report for each matching file.
    public enum Mode: Sendable, Hashable {
        /// Matching lines with their text, and context when `contextLines` is positive.
        case content
        /// Stop at the first matching line per file. Each returned file has count 1.
        case filesWithMatches
        /// Only the paths and the number of matching lines.
        case count
    }

    public var mode: Mode = .content
    public var scope: FileScope = .tracked
    /// Treat the query as a regular expression (ICU syntax) rather than a literal.
    public var isRegex = false
    /// Match without regard to case.
    public var ignoresCase = false
    /// Literal repository-relative files or directories. Empty includes everything.
    public var paths: [String] = []
    /// Literal exclusions override inclusions.
    public var excluding: [String] = []
    /// Unchanged lines shown before and after each match. Values below zero are treated as zero.
    public var contextLines = 0
    /// In content mode, the most matches to return; in the other modes, the most files.
    public var limit = 100
    /// Files larger than this are skipped.
    public var maximumFileSize = 8 << 20

    public init() {}
}

/// The outcome of a search, grouped by file in path order.
public struct SearchResults: Sendable, Hashable {
    public struct FileMatches: Sendable, Hashable {
        public let path: String
        /// The number of matching lines. In content mode this is the number of matches
        /// returned (`matches.count`). In `.filesWithMatches` it is 1. Only `.count` scans for the full count.
        public let count: Int
        /// The matching lines in line order. Empty in `filesWithMatches` and `count` modes.
        public let matches: [SearchMatch]
    }

    /// Matching files, in path order.
    public let files: [FileMatches]
    /// True when the limit capped the results; more matches may exist beyond the returned ones.
    public let limitReached: Bool
    /// Every returned match, in path then line order.
    public var matches: [SearchMatch] { files.flatMap(\.matches) }
}

extension Repository {
    public func files(_ scope: FileScope = .tracked) throws(GitError) -> [String] {
        var paths = [String]()
        try enumerateFiles(scope) {
            paths.append($0); return true
        }
        return paths
    }

    /// Visit each path in byte order. Return false to stop. Tracked paths stream from the index.
    public func enumerateFiles(
        _ scope: FileScope = .tracked, _ visit: (String) throws(GitError) -> Bool
    ) throws(GitError) {
        try Cancellation.check()
        let index = try readIndex()
        let scan = scope == .tracked ? WorkingTreeChanges() : try scan(index, DiffOptions(), namesOnly: true)
        var tracked = scope == .untracked ? index.count : 0
        var untracked = 0, changed = 0
        while tracked < index.count || untracked < scan.untracked.count {
            try Cancellation.check()
            let next = untracked < scan.untracked.count ? scan.untracked[untracked].path : nil
            if tracked < index.count {
                let name = index.pathString(tracked)
                if let next, pathPrecedes(next, name) {
                    untracked += 1
                    if try !visit(next) { return }
                    continue
                }
                let start = tracked
                tracked = index.endOfPath(at: start, limit: index.count)
                if changed < scan.tracked.count && scan.tracked[changed].entries.lowerBound == start {
                    changed += 1
                    if scan.tracked[changed - 1].version == nil { continue }
                }
                if scope == .workingTree, index.skipsWorkingTree(start), let root = layout.workingDirectory,
                    FileSystem.status(of: FileSystem.join(root, name)) == nil
                {
                    continue
                }
                if try !visit(name) { return }
            } else if let next {
                untracked += 1
                if try !visit(next) { return }
            }
        }
    }

    /// Literal, case-sensitive search of working files. Skips links, binary and oversized files.
    public func search(
        _ query: String, in scope: FileScope = .tracked, limit: Int = 100,
        maximumFileSize: Int = 8 << 20
    ) throws(GitError) -> [SearchMatch] {
        var options = SearchOptions()
        options.scope = scope
        options.limit = limit
        options.maximumFileSize = maximumFileSize
        return try search(query, options: options).matches
    }

    /// Search working files with a literal or regular-expression query, reporting matches,
    /// matching files or per-file counts. Skips links, binary and oversized files.
    public func search(_ query: String, options: SearchOptions) throws(GitError) -> SearchResults {
        try runSearch(query, options: options)
    }

    /// Whether ignore rules exclude this path if untracked. Includes ignored parent directories.
    public func isIgnored(_ path: String, isDirectory: Bool = false) throws(GitError) -> Bool {
        try Self.validate(path)
        guard let root = layout.workingDirectory else { throw .bareRepository }
        var matcher = ignoreMatcher(configuration())
        var base = ""
        for part in path.utf8.split(separator: 47) {
            matcher = matcher.adding(
                IgnoreFile(base: base, path: root + "/" + base + ".gitignore", foldsCase: matcher.foldsCase))
            base += String(decoding: part, as: UTF8.self)
            let parent = base.utf8.count < path.utf8.count
            if matcher.isIgnored(base, isDirectory: parent || isDirectory) { return true }
            if parent, FileSystem.status(of: root + "/" + base)?.kind == .symlink {
                throw .unsupported("symlink in path")
            }
            base += "/"
        }
        return false
    }
}
