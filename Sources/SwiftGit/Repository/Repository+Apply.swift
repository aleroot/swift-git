import Foundation

/// How `Repository.apply(_:options:)` applies a unified patch.
public struct ApplyOptions: Sendable, Hashable {
    /// Apply the patch backwards: the new side becomes the preimage.
    public var reverse = false
    /// Verify the whole patch against the working tree but write nothing: no files, no objects.
    public var check = false
    /// Refuse a file whose current content or assembled result exceeds this many bytes.
    public var maximumFileSize = 8 << 20

    public init() {}
}

/// What a patch does to the working tree, in patch order.
public struct ApplySummary: Sendable, Hashable {
    /// One affected file.
    public struct File: Sendable, Hashable {
        public enum Action: String, Sendable, Hashable {
            case created, modified, deleted
        }

        public let path: String
        public let action: Action
        /// Per hunk: how far it matched from the position its header names, after earlier
        /// hunks' shifts, in lines. Zero for an exact placement.
        public let hunkOffsets: [Int]
    }

    public let files: [File]
}

extension Repository {
    /// Apply a git-style unified diff to working tree files, without touching the index.
    ///
    /// Supports modification, creation and deletion of regular files, with exact context
    /// matching and git's line-offset search. Paths may carry git's `a/`/`b/` prefix or stand
    /// alone, as in a GNU `diff -u` patch. Every file is verified before any is written;
    /// a file that moved since its content was read fails with `GitError.staleChange(path:)`
    /// and nothing is applied. Binary patches, renames, mode changes and submodule diffs are
    /// refused. Filters and hooks are not run.
    @discardableResult
    public func apply(_ patch: String, options: ApplyOptions = ApplyOptions()) throws(GitError) -> ApplySummary {
        try Cancellation.check()
        guard let workingDirectory = layout.workingDirectory else { throw .bareRepository }
        let root = try Self.physical(workingDirectory)
        let transaction =
            options.check ? nil : try FileTransaction(root: root, git: try Self.physical(layout.gitDirectory))
        defer { transaction?.cleanUp() }
        var summary: [ApplySummary.File] = []
        let sensitive =
            (try? URL(fileURLWithPath: root).resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey])
                .volumeSupportsCaseSensitiveNames) == true
        func key(_ path: String) -> String { sensitive ? path : path.lowercased() }
        var seen = Set<String>()
        var parents = Set<String>()
        try UnifiedPatch.parse(patch, options: options) { (file) throws(GitError) in
            try Cancellation.check()
            let name = file.path
            guard seen.insert(key(name)).inserted else { throw .unsupported("duplicate path: \(name)") }
            guard !parents.contains(key(name)) else { throw .unsupported("overlapping paths") }
            var missing = false
            for slash in name.utf8.indices where name.utf8[slash] == 47 {
                let parent = String(decoding: name.utf8[..<slash], as: UTF8.self)
                guard !seen.contains(key(parent)) else { throw .unsupported("overlapping paths") }
                parents.insert(key(parent))
                if !missing, FileDescriptor(opening: root + "/" + parent, flags: O_DIRECTORY | O_NOFOLLOW_ANY) == nil {
                    guard errno == ENOENT else { throw .unsupported("invalid patch directory: \(parent)") }
                    missing = true
                }
            }
            let path = root + "/" + name
            let original = try AtomicFile.original(at: path)
            let current: [UInt8]
            if file.isCreation {
                guard original == nil else { throw .staleChange(path: name) }
                current = []
            } else {
                guard let original else { throw .staleChange(path: name) }
                guard original.st_size <= Int64(options.maximumFileSize) else {
                    throw .unsupported("file too large: \(name)")
                }
                guard
                    let bytes = try FileSystem.contents(
                        of: path, limit: min(options.maximumFileSize, Int.max - 1) + 1, noFollow: true)
                else { throw .unsupported("not a readable regular file: \(name)") }
                guard bytes.count <= options.maximumFileSize else {
                    throw .unsupported("file too large: \(name)")
                }
                current = bytes
            }
            guard !TextDiff.isBinary(current) else { throw .unsupported("binary file") }
            let (bytes, offsets) = try file.apply(to: current, maximumFileSize: options.maximumFileSize)
            let action: ApplySummary.File.Action =
                file.isCreation ? .created : file.isDeletion ? .deleted : .modified
            summary.append(ApplySummary.File(path: name, action: action, hunkOffsets: offsets))
            try transaction?.preparePatch(
                name, original: original, bytes: file.isDeletion ? nil : bytes, mode: file.createdMode)
        }
        if let transaction {
            do throws(GitError) {
                try transaction.apply()
            } catch {
                try transaction.undo()
                throw error
            }
        }
        return ApplySummary(files: summary)
    }
}
