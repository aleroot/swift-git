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
        guard !query.isEmpty, limit > 0, maximumFileSize >= 0 else { return [] }
        guard let directory = layout.workingDirectory else { throw .bareRepository }
        let root = try Self.physical(directory)
        let needle = Array(query.utf8)
        var matches = [SearchMatch]()
        try enumerateFiles(scope) { (path) throws(GitError) in
            try Self.validate(path)
            let location = root + "/" + path
            guard let info = FileSystem.status(of: location), info.kind == .file, info.size <= maximumFileSize,
                FileDescriptor(opening: location, flags: O_NOFOLLOW_ANY) != nil,
                let bytes = try FileSystem.contents(of: location, limit: maximumFileSize, noFollow: true),
                !TextDiff.isBinary(bytes)
            else { return true }
            var start = 0, line = 1
            while start < bytes.count {
                try Cancellation.check()
                let end = bytes[start...].firstIndex(of: 10) ?? bytes.count
                if bytes[start..<end].firstRange(of: needle) != nil {
                    let text = String(decoding: bytes[start..<end], as: UTF8.self)
                    matches.append(.init(path: path, line: line, text: text))
                    if matches.count == limit { return false }
                }
                line += 1
                start = end + 1
            }
            return true
        }
        return matches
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
