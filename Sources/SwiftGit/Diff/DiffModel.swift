/// One side of a file change: what the file is and where its content can be read from.
public struct FileVersion: Sendable, Hashable {
    public enum Source: Sendable, Hashable {
        /// Content is the blob named by `id`.
        case objectDatabase
        /// Content is the file currently on disk.
        case workingTree
    }

    public let mode: FileMode
    /// Blob ID of the content; for a submodule, the commit it is at. `nil` for
    /// working tree files that were not hashed (untracked files).
    public let id: ObjectID?
    public let source: Source
    /// For a submodule in the working tree: it has uncommitted changes or
    /// untracked files of its own, whatever commit it is at.
    public let isDirty: Bool

    public init(mode: FileMode, id: ObjectID?, source: Source, isDirty: Bool = false) {
        self.mode = mode
        self.id = id
        self.source = source
        self.isDirty = isDirty
    }

    /// Same content and mode; an unhashed version never equals anything.
    func isIdentical(to other: FileVersion) -> Bool {
        id != nil && id == other.id && mode == other.mode && isDirty == other.isDirty
    }
}

/// A file that differs between two states of the repository.
public struct FileChange: Sendable, Hashable, Identifiable {
    public enum Kind: String, Sendable, Hashable {
        case added
        case deleted
        case modified
        case renamed
        /// The file changed type, e.g. from a regular file to a symlink.
        case typeChanged
        /// Present in the working tree but not tracked.
        case untracked
        /// Has unresolved merge conflicts.
        case conflicted
    }

    public var kind: Kind
    /// Path of the file after the change (before it, for deletions).
    public var path: String
    /// Previous path, for renames.
    public var oldPath: String?
    public var old: FileVersion?
    public var new: FileVersion?
    /// For renames, how much of the content is shared (0–100).
    public var similarity: Int?

    public var id: String { path }

    public init(
        kind: Kind, path: String, oldPath: String? = nil, old: FileVersion?, new: FileVersion?, similarity: Int? = nil
    ) {
        self.kind = kind
        self.path = path
        self.oldPath = oldPath
        self.old = old
        self.new = new
        self.similarity = similarity
    }
}

/// How the two sides of an unfinished merge disagree about a path.
public enum Conflict: Sendable, Hashable {
    case bothModified
    case bothAdded
    case bothDeleted
    case addedByUs
    case addedByThem
    case deletedByUs
    case deletedByThem

    /// - Parameter stages: which versions the index holds for the path: bit 0
    ///   the common ancestor's, bit 1 ours, bit 2 theirs.
    init(stages: UInt8) {
        self =
            switch stages & 0b111 {
            case 0b001: .bothDeleted
            case 0b010: .addedByUs
            case 0b100: .addedByThem
            case 0b011: .deletedByThem
            case 0b101: .deletedByUs
            case 0b110: .bothAdded
            default: .bothModified
            }
    }
}

/// Which two states to compare.
public enum DiffTarget: Sendable, Hashable {
    /// Index → working tree, like `git diff`.
    case unstaged
    /// `HEAD` → index, like `git diff --cached`.
    case staged
    /// A commit → working tree, like `git diff <commit>`. `nil` means `HEAD`:
    /// everything not committed yet, staged or not.
    case workingTree(base: ObjectID? = nil)
    /// A commit's first parent → the commit, like `git show`.
    case commit(ObjectID)
    /// Any two commits or trees, like `git diff <old> <new>`.
    case between(ObjectID, ObjectID)
}

public struct DiffOptions: Sendable, Hashable {
    /// Literal repository-relative files or directories. Empty includes everything.
    public var paths: [String] = []
    /// Literal exclusions override inclusions, including either side of a rename.
    public var excluding: [String] = []

    func select(_ changes: [FileChange]) -> [FileChange] {
        paths.isEmpty && excluding.isEmpty ? changes : changes.filter(includes)
    }

    func includes(_ change: FileChange) -> Bool {
        guard !paths.isEmpty || !excluding.isEmpty else { return true }
        func matches(_ pattern: String) -> Bool {
            let prefix = pattern.hasSuffix("/") ? String(pattern.dropLast()) : pattern
            func accepts(_ name: String) -> Bool {
                name.utf8.elementsEqual(prefix.utf8) || name.utf8.starts(with: (prefix + "/").utf8)
            }
            return accepts(change.path) || change.oldPath.map(accepts) == true
        }
        return (paths.isEmpty || paths.contains(where: matches)) && !excluding.contains(where: matches)
    }

    /// Unchanged lines shown around each change.
    public var contextLines = 3
    /// Report untracked files (as `.untracked`) when the working tree is involved.
    public var includeUntracked = true
    /// Pair deletions with additions of the same or similar content.
    public var detectRenames = true
    /// Minimum shared content, in percent, for two files to count as a rename.
    public var renameSimilarityThreshold = 50
    /// Like git's `diff.renameLimit`: when more than this many deleted and
    /// added files are left to compare with each other, only identical files
    /// and files that kept their name are paired.
    public var renameLimit = 1000
    /// Files larger than this are reported without a line-level diff.
    public var maximumFileSize = 8 << 20
    /// Skip line matching if either text version exceeds this many lines.
    /// Useful for generated files with many short lines. Unlimited by default.
    public var maximumFileLines = Int.max
    /// How many bytes of lines `Repository.diff(_:options:)` returns at most. The files are taken
    /// in order; from the first one that no longer fits they are reported without hunks, with
    /// `FilePatch.omission` set to `.diffTooLarge`.
    public var maximumDiffSize = 32 << 20

    public init() {}
}

public struct DiffLine: Sendable, Hashable {
    public enum Kind: Sendable, Hashable {
        case context, addition, deletion
    }

    public let kind: Kind
    /// Line content without its line terminator.
    public let text: String
    /// 1-based line number in the old file; `nil` for additions.
    public let oldNumber: Int?
    /// 1-based line number in the new file; `nil` for deletions.
    public let newNumber: Int?
    /// The line is the last of its file and has no trailing newline.
    public let isMissingNewline: Bool
}

/// A run of changes with its surrounding context.
public struct Hunk: Sendable, Hashable {
    public let oldStart: Int
    public let oldCount: Int
    public let newStart: Int
    public let newCount: Int
    public let lines: [DiffLine]

    /// `@@ -1,4 +1,6 @@`
    public var header: String {
        "@@ -\(Self.range(oldStart, oldCount)) +\(Self.range(newStart, newCount)) @@"
    }

    private static func range(_ start: Int, _ count: Int) -> String {
        count == 1 ? "\(start)" : "\(start),\(count)"
    }
}

/// The line-level difference of one changed file.
public struct FilePatch: Sendable, Hashable, Identifiable {
    /// Why the hunks of a file were left out although it may be text.
    public enum Omission: Sendable, Hashable {
        /// The file exceeds `DiffOptions.maximumFileSize` or `DiffOptions.maximumFileLines`.
        case fileTooLarge
        /// The files up to this one exceed `DiffOptions.maximumDiffSize`.
        /// `Repository.patch(for:options:)` still gives its hunks.
        case diffTooLarge
        /// The file on disk may not be read.
        case unreadable
    }

    /// The change, with content IDs filled in for working tree files whose content was read.
    public let change: FileChange
    public let hunks: [Hunk]
    /// Content is not text, or was not looked at (see `omission`), so there are no hunks.
    /// For a file that changed type, either side is not text: the other keeps its hunks.
    public let isBinary: Bool
    /// Set when the hunks are missing for another reason than the content not being text.
    public internal(set) var omission: Omission?
    /// For a file that changed type, whether each of the two sides is not text.
    var oldSideIsBinary: Bool?
    var newSideIsBinary: Bool?
    /// The shortest unambiguous names of the two blobs, seven characters at least, for the
    /// `index` line of `unifiedText`; set by the repository that made the patch.
    var oldAbbreviation: String?
    var newAbbreviation: String?

    public var id: String { change.path }

    public var additions: Int { count(.addition) }
    public var deletions: Int { count(.deletion) }

    /// Bytes of text in the hunks, line terminators included.
    var textSize: Int {
        hunks.reduce(0) { $0 + $1.lines.reduce(0) { $0 + $1.text.utf8.count + 1 } }
    }

    private func count(_ kind: DiffLine.Kind) -> Int {
        hunks.reduce(0) { $0 + $1.lines.count { $0.kind == kind } }
    }
}

/// The full difference between two states: one patch per changed file.
public struct Diff: Sendable, Hashable {
    public let patches: [FilePatch]

    public var additions: Int { patches.reduce(0) { $0 + $1.additions } }
    public var deletions: Int { patches.reduce(0) { $0 + $1.deletions } }
}
