import Foundation

/// A commit: a snapshot (tree), its history (parents) and who made it.
public struct Commit: Sendable, Hashable, Identifiable {
    public let id: ObjectID
    public let treeID: ObjectID
    public let parentIDs: [ObjectID]
    public let author: Signature
    public let committer: Signature
    public let message: String

    /// First line of the message.
    public var summary: String {
        String(message.prefix { !$0.isNewline })
    }

    init(id: ObjectID, data: [UInt8]) throws(GitError) {
        var tree: ObjectID?
        var parents: [ObjectID] = []
        var author: Signature?
        var committer: Signature?

        let messageStart = data.withSpan { bytes in
            ObjectHeaders.scan(bytes) { key, value, _ in
                if key.equals("tree") {
                    tree = ObjectID(hex: value)
                } else if key.equals("parent") {
                    if let parent = ObjectID(hex: value) { parents.append(parent) }
                } else if key.equals("author") {
                    author = Signature(parsing: value)
                } else if key.equals("committer") {
                    committer = Signature(parsing: value)
                }
            }
        }
        guard let tree, let author, let committer else {
            throw GitError.corrupted("malformed commit \(id)")
        }

        self.id = id
        treeID = tree
        parentIDs = parents
        self.author = author
        self.committer = committer
        message = String(decoding: data[messageStart...], as: UTF8.self)
    }
}

/// What a walk through history needs of a commit: where it leads and when it was made.
/// Reading one decodes neither names nor the message.
struct CommitNode: Sendable {
    let treeID: ObjectID
    let parentIDs: [ObjectID]
    /// Committer time, seconds since the Unix epoch: what git orders history by.
    let time: Int64

    init(treeID: ObjectID, parentIDs: [ObjectID], time: Int64) {
        self.treeID = treeID
        self.parentIDs = parentIDs
        self.time = time
    }

    init(id: ObjectID, data: [UInt8]) throws(GitError) {
        guard let node = CommitNode(headers: data, isComplete: true) else {
            throw GitError.corrupted("malformed commit \(id)")
        }
        self = node
    }

    /// Parses the start of a commit: the headers a walk needs come first, before signatures
    /// and the message. `nil` when they are not all there.
    /// - Parameter isComplete: `data` is the whole commit rather than a prefix that may end
    ///   in the middle of a line.
    init?(headers data: [UInt8], isComplete: Bool) {
        var tree: ObjectID?
        var parents: [ObjectID] = []
        var time: Int64?
        data.withSpan { bytes in
            _ = ObjectHeaders.scan(bytes) { key, value, end in
                if key.equals("tree") {
                    tree = ObjectID(hex: value)
                } else if key.equals("parent") {
                    if let parent = ObjectID(hex: value) { parents.append(parent) }
                } else if key.equals("committer"), isComplete || end < data.count {
                    // (A line that reaches the end of a prefix may have been cut short.)
                    time = Signature.timestamp(in: value)
                }
            }
        }
        guard let tree, let time = time ?? (isComplete ? 0 : nil) else { return nil }
        treeID = tree
        parentIDs = parents
        self.time = time
    }
}

/// One entry of a tree: a name bound to a blob, a subtree or a submodule commit.
public struct TreeEntry: Sendable, Hashable {
    public let mode: FileMode
    public let name: String
    public let id: ObjectID
}

/// A directory listing.
public struct Tree: Sendable, Hashable, Identifiable {
    public let id: ObjectID
    public let entries: [TreeEntry]

    init(id: ObjectID, data: [UInt8]) throws(GitError) {
        var entries: [TreeEntry] = []
        let isValid = data.withUnsafeBufferPointer { bytes in
            var cursor = TreeCursor(bytes, hashLength: id.byteCount)
            while let entry = cursor.next() {
                entries.append(
                    TreeEntry(mode: entry.mode, name: String(decoding: entry.name, as: UTF8.self), id: entry.id))
            }
            return !cursor.isMalformed
        }
        guard isValid else { throw GitError.corrupted("malformed tree \(id)") }
        self.id = id
        self.entries = entries
    }

    public subscript(name: String) -> TreeEntry? {
        entries.first { $0.name == name }
    }
}

/// One entry of a tree as it is stored. `name` points into the tree's bytes and is valid only
/// as long as they are.
struct RawTreeEntry {
    let mode: FileMode
    let name: UnsafeBufferPointer<UInt8>
    let id: ObjectID

    var isTree: Bool { mode.kind == .tree }
}

/// Reads the entries of a stored tree, `<octal mode> <name>\0<id>` one after another, in place:
/// comparing two trees or looking up a name allocates nothing.
struct TreeCursor {
    private var position: Int
    private let bytes: UnsafeBufferPointer<UInt8>
    private let hashLength: Int
    /// The bytes did not parse as a tree; iteration stopped where they went wrong.
    private(set) var isMalformed = false

    init(_ bytes: UnsafeBufferPointer<UInt8>, hashLength: Int, startingAt position: Int = 0) {
        self.bytes = bytes
        self.hashLength = hashLength
        self.position = position
    }

    mutating func next() -> RawTreeEntry? {
        let bytes = bytes.span
        guard position < bytes.count else { return nil }
        var mode: UInt32 = 0
        var cursor = position
        while cursor < bytes.count, bytes[cursor] != 0x20 {
            guard bytes[cursor] >= 0x30, bytes[cursor] <= 0x37 else { return fail() }
            mode = mode << 3 | UInt32(bytes[cursor] &- 0x30)
            cursor += 1
        }
        guard let name = Self.name(from: cursor + 1, in: bytes, hashLength: hashLength), !name.isEmpty else {
            return fail()
        }
        let end = name.upperBound + 1 + hashLength
        position = end
        return RawTreeEntry(
            mode: FileMode(rawValue: mode), name: self.bytes.extracting(name),
            id: ObjectID(bytes.extracting((end - hashLength)..<end)))
    }

    private mutating func fail() -> RawTreeEntry? {
        isMalformed = true
        position = bytes.count
        return nil
    }

    /// Where the name that starts at `start` is, when it is terminated and an ID follows it.
    @inline(__always)
    private static func name(from start: Int, in bytes: Span<UInt8>, hashLength: Int) -> Range<Int>? {
        guard let end = bytes.firstIndex(of: 0, from: start), end + 1 + hashLength <= bytes.count else { return nil }
        return start..<end
    }

    /// The entry called `name`, or `nil`. Only names are looked at on the way.
    static func entry(named name: Span<UInt8>, in tree: [UInt8], hashLength: Int) -> (mode: FileMode, id: ObjectID)? {
        guard !name.isEmpty else { return nil }
        let first = name[0]
        return tree.withUnsafeBufferPointer { buffer in
            let bytes = buffer.span
            var position = 0
            while position < bytes.count {
                // The mode is a handful of digits; the name follows the space after it.
                var space = position
                while space < bytes.count, bytes[space] != 0x20 { space += 1 }
                guard let candidate = Self.name(from: space + 1, in: bytes, hashLength: hashLength) else { return nil }
                if bytes[candidate.lowerBound] == first, bytes.extracting(candidate).equals(name) {
                    var cursor = TreeCursor(buffer, hashLength: hashLength, startingAt: position)
                    return cursor.next().map { ($0.mode, $0.id) }
                }
                // Entries are sorted by name: past the first byte of the name, it is not there.
                if bytes[candidate.lowerBound] > first { return nil }
                position = candidate.upperBound + 1 + hashLength
            }
            return nil
        }
    }
}

/// An annotated tag object.
public struct Tag: Sendable, Hashable, Identifiable {
    public let id: ObjectID
    public let targetID: ObjectID
    public let targetType: ObjectType
    public let name: String
    public let tagger: Signature?
    public let message: String

    init(id: ObjectID, data: [UInt8]) throws(GitError) {
        var target: ObjectID?
        var type: ObjectType?
        var name = ""
        var tagger: Signature?

        let messageStart = data.withSpan { bytes in
            ObjectHeaders.scan(bytes) { key, value, _ in
                if key.equals("object") {
                    target = ObjectID(hex: value)
                } else if key.equals("type") {
                    type = ObjectType(name: value)
                } else if key.equals("tag") {
                    name = value.text
                } else if key.equals("tagger") {
                    tagger = Signature(parsing: value)
                }
            }
        }
        guard let target, let type else { throw GitError.corrupted("malformed tag \(id)") }

        self.id = id
        targetID = target
        targetType = type
        self.name = name
        self.tagger = tagger
        message = String(decoding: data[messageStart...], as: UTF8.self)
    }
}

/// The `key value` header lines that commit and tag objects start with.
enum ObjectHeaders {
    /// Calls `visit` for each header and returns the offset where the message starts.
    /// `end` is the offset of the end of the header's line.
    static func scan(
        _ data: Span<UInt8>, _ visit: (_ key: Span<UInt8>, _ value: Span<UInt8>, _ end: Int) -> Void
    ) -> Int {
        var position = 0
        while position < data.count {
            let end = data.firstIndex(of: 0x0A, from: position) ?? data.count
            // An empty line ends the headers.
            if end == position { return min(end + 1, data.count) }
            // Lines starting with a space continue the previous header (e.g. gpgsig).
            if data[position] != 0x20, let space = data.extracting(..<end).firstIndex(of: 0x20, from: position) {
                visit(data.extracting(position..<space), data.extracting((space + 1)..<end), end)
            }
            position = end + 1
        }
        return data.count
    }
}
