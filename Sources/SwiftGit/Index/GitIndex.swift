import Foundation

/// The index (staging area): versions 2, 3 and 4 of the `index` file.
///
/// The file is mapped and its entries are read in place. Parsing only records where each entry
/// and its path are, so the index of a hundred thousand files opens in a few milliseconds and
/// costs sixteen bytes per entry. Entries are sorted by path and then by stage, which makes a
/// directory a range of positions: the unit every comparison against the index works on.
///
/// Immutable once initialised, and so shared freely between threads.
final class GitIndex: Sendable {
    /// Where one entry is: the offset of its fixed-size fields in the file, and its path.
    private struct Slot {
        var fields: UInt32
        var path: UInt32
        var pathLength: UInt32
        var flags: UInt16
    }

    private enum Flag {
        static let stage: UInt16 = 0b11
        static let skipsWorkingTree: UInt16 = 1 << 2
        static let intentToAdd: UInt16 = 1 << 3
    }

    /// What the index remembers of the file it last saw at an entry's path.
    struct StatData {
        let size: UInt32
        let modificationSeconds: UInt32
        let modificationNanoseconds: UInt32
        let changeSeconds: UInt32
        let changeNanoseconds: UInt32
        let inode: UInt32
    }

    /// A file or a directory directly inside a directory of the index.
    struct Child {
        /// Last path component; points into the index and lives as long as it does.
        let name: UnsafeBufferPointer<UInt8>
        /// The positions of the file (one per stage) or of everything below the directory.
        let range: Range<Int>
        let isDirectory: Bool
    }

    let count: Int
    /// Modification time of the index file itself, needed to spot racily clean entries.
    let modificationSeconds: Int64
    let modificationNanoseconds: Int64
    /// Paths that have unresolved merge conflicts, and how the two sides disagree.
    let conflicts: [String: Conflict]

    private let file: MappedFile?
    private let slots: OwnedBuffer<Slot>
    /// Version 4 stores each path as a suffix of the previous one; they are expanded here.
    /// Otherwise `Slot.path` is an offset in the file.
    private let expandedPaths: OwnedBuffer<UInt8>?
    private let hashLength: Int
    private let entriesEnd: Int
    private let cacheTree: [CacheTreeNode]

    // MARK: Entries

    /// Repository-relative path of the entry at `position`.
    @inline(__always)
    func path(_ position: Int) -> UnsafeBufferPointer<UInt8> {
        let slot = slots[position]
        let range = Int(slot.path)..<(Int(slot.path) + Int(slot.pathLength))
        guard let file else { return UnsafeBufferPointer(start: nil, count: 0) }
        return switch expandedPaths {
        case .some(let paths): paths.pointer(to: range)
        case nil: file.pointer(to: range)
        }
    }

    func pathString(_ position: Int) -> String {
        String(decoding: path(position), as: UTF8.self)
    }

    @inline(__always)
    private func field(_ position: Int, _ offset: Int) -> UInt32 {
        guard let file else { return 0 }
        return file.uint32(at: Int(slots[position].fields) + offset)
    }

    @inline(__always)
    func id(_ position: Int) -> ObjectID {
        guard let file else { return ObjectID(zeroOfByteCount: hashLength) }
        return file.id(at: Int(slots[position].fields) + 40, byteCount: hashLength)
    }

    @inline(__always)
    func mode(_ position: Int) -> FileMode { FileMode(rawValue: field(position, 24)) }

    /// 0 for a normal entry; 1 (base), 2 (ours), 3 (theirs) during a conflict.
    @inline(__always)
    func stage(_ position: Int) -> UInt8 { UInt8(slots[position].flags & Flag.stage) }

    /// `assume-unchanged` or `skip-worktree`: the working file must not be inspected.
    @inline(__always)
    func skipsWorkingTree(_ position: Int) -> Bool { slots[position].flags & Flag.skipsWorkingTree != 0 }

    /// Added with `git add -N`: tracked, but nothing is staged yet.
    @inline(__always)
    func isIntentToAdd(_ position: Int) -> Bool { slots[position].flags & Flag.intentToAdd != 0 }

    @inline(__always)
    func stat(_ position: Int) -> StatData {
        StatData(
            size: field(position, 36),
            modificationSeconds: field(position, 8),
            modificationNanoseconds: field(position, 12),
            changeSeconds: field(position, 0),
            changeNanoseconds: field(position, 4),
            inode: field(position, 20)
        )
    }

    /// What is staged at `position`, as one side of a change.
    func version(_ position: Int) -> FileVersion {
        FileVersion(mode: mode(position), id: id(position), source: .objectDatabase)
    }

    /// Of the entries of one path, the one that stands for what is staged: the only entry,
    /// or "our" side while the path is in conflict. `nil` when neither exists (or the path
    /// was only added with `git add -N`, which stages nothing).
    func stagedPosition(in entries: Range<Int>) -> Int? {
        for position in entries where (stage(position) == 0 && !isIntentToAdd(position)) || stage(position) == 2 {
            return position
        }
        return nil
    }

    // MARK: Lookup

    /// The positions of the entries at `path`: one, or one per stage during a conflict.
    func positions(of path: UnsafeBufferPointer<UInt8>) -> Range<Int> {
        var low = 0
        var high = count
        while low < high {
            let middle = (low &+ high) >> 1
            if Self.compare(self.path(middle), path) < 0 { low = middle &+ 1 } else { high = middle }
        }
        var end = low
        while end < count, Self.compare(self.path(end), path) == 0 { end += 1 }
        return low..<end
    }

    /// The blob staged for `path`; "our" side while the path is in conflict.
    func blobID(at path: String) -> ObjectID? {
        var path = path
        return path.withUTF8 { stagedPosition(in: positions(of: $0)).map(id) }
    }

    /// Byte-wise order, the order of the index.
    @inline(__always)
    private static func compare(_ lhs: UnsafeBufferPointer<UInt8>, _ rhs: UnsafeBufferPointer<UInt8>) -> Int {
        let common = memcmp(lhs.baseAddress, rhs.baseAddress, min(lhs.count, rhs.count))
        return common != 0 ? Int(common) : lhs.count - rhs.count
    }

    // MARK: Directories

    /// Iterates the files and directories directly inside one directory.
    struct ChildCursor {
        private let index: GitIndex
        private var position: Int
        private let end: Int
        private let prefixLength: Int

        fileprivate init(index: GitIndex, range: Range<Int>, prefixLength: Int) {
            self.index = index
            position = range.lowerBound
            end = range.upperBound
            self.prefixLength = prefixLength
        }

        mutating func next() -> Child? {
            guard position < end else { return nil }
            let path = index.path(position)
            let start = position
            if let slash = path.firstPosition(of: 0x2F, from: prefixLength) {
                position = index.endOfDirectory(at: start, limit: end, prefixLength: slash + 1)
                return Child(name: path.extracting(prefixLength..<slash), range: start..<position, isDirectory: true)
            }
            // One file: every entry with this very path, one per stage.
            position = index.endOfPath(at: start, limit: end)
            let name = path.extracting(min(prefixLength, path.count)...)
            return Child(name: name, range: start..<position, isDirectory: false)
        }
    }

    /// The children of the directory that `range` covers.
    /// - Parameter prefixLength: length of the directory's path including its trailing slash;
    ///   0 for the root, whose range is every entry.
    func children(of range: Range<Int>, prefixLength: Int) -> ChildCursor {
        ChildCursor(index: self, range: range, prefixLength: prefixLength)
    }

    /// The position after the last entry, before `limit`, that has the path of the one at `start`.
    @inline(__always)
    func endOfPath(at start: Int, limit: Int) -> Int {
        var end = start + 1
        // Only the entries of a conflicted path, which have a stage, share it.
        while end < limit, stage(end) != 0, path(end).span.equals(path(start).span) { end += 1 }
        return end
    }

    /// The position after the last entry that shares the first `prefixLength` bytes with the
    /// entry at `start`. Sorted paths keep a directory together, so the end is found by
    /// doubling steps and then halving, not by visiting every entry.
    private func endOfDirectory(at start: Int, limit: Int, prefixLength: Int) -> Int {
        let prefix = path(start)
        func isInside(_ position: Int) -> Bool {
            let path = path(position)
            return path.count > prefixLength && memcmp(path.baseAddress, prefix.baseAddress, prefixLength) == 0
        }
        var inside = start
        var step = 1
        while inside + step < limit, isInside(inside + step) {
            inside += step
            step <<= 1
        }
        var outside = min(inside + step, limit)
        while inside + 1 < outside {
            let middle = (inside &+ outside) >> 1
            if isInside(middle) { inside = middle } else { outside = middle }
        }
        return outside
    }

    // MARK: Cache tree

    /// One directory of the cache-tree extension: the tree object that the entries of the
    /// directory would be written as, recorded while it is still known to be accurate.
    private struct CacheTreeNode {
        /// Offset and length of the directory's name in the file.
        let name: Range<Int>
        /// Number of index entries the tree covers; negative when the tree is out of date.
        let entryCount: Int
        /// Offset of the tree ID in the file.
        let id: Int
        /// Position after the node's last descendant: where its next sibling starts.
        var end: Int
    }

    /// The node of the root directory, when the index has a cache tree.
    var cacheTreeRoot: Int? { cacheTree.isEmpty ? nil : 0 }

    /// The node of the subdirectory `name` of the directory at `node`.
    func cacheTreeNode(named name: UnsafeBufferPointer<UInt8>, in node: Int?) -> Int? {
        guard let node, let file else { return nil }
        var child = node + 1
        while child < cacheTree[node].end {
            let candidate = cacheTree[child]
            if file.pointer(to: candidate.name).span.equals(name.span) { return child }
            child = candidate.end
        }
        return nil
    }

    /// The tree that `entryCount` entries of the directory at `node` add up to, when the
    /// index vouches for it.
    func cacheTreeID(of node: Int?, entryCount: Int) -> ObjectID? {
        guard let node, let file, cacheTree[node].entryCount == entryCount else { return nil }
        return file.id(at: cacheTree[node].id, byteCount: hashLength)
    }

    // MARK: Reading

    /// An index without entries: what a repository has before anything is staged.
    init(algorithm: HashAlgorithm) {
        count = 0
        modificationSeconds = 0
        modificationNanoseconds = 0
        conflicts = [:]
        file = nil
        slots = OwnedBuffer()
        expandedPaths = nil
        hashLength = algorithm.byteCount
        entriesEnd = 12
        cacheTree = []
    }

    /// Reads the index at `path`; a missing file is an empty index.
    static func read(path: String, algorithm: HashAlgorithm) throws(GitError) -> GitIndex {
        let file: MappedFile
        do throws(GitError) {
            file = try MappedFile(path: path)
        } catch {
            if case .io(_, ENOENT) = error { return GitIndex(algorithm: algorithm) }
            throw error
        }
        return try GitIndex(file: file, algorithm: algorithm)
    }

    /// Whether no component of `path` is `.` or `..`. git never writes such an entry; one in a
    /// repository from elsewhere would lead reads out of the working tree.
    private static func staysInside(_ path: Span<UInt8>) -> Bool {
        let slash = UInt8(ascii: "/"), dot = UInt8(ascii: ".")
        var position = 0
        while let first = path.firstIndex(of: dot, from: position) {
            var end = first + 1
            if end < path.count, path[end] == dot { end += 1 }
            if first == 0 || path[first - 1] == slash, end == path.count || path[end] == slash { return false }
            position = first + 1
        }
        return true
    }

    private init(file: MappedFile, algorithm: HashAlgorithm) throws(GitError) {
        let hashLength = algorithm.byteCount
        guard file.count >= 12 + hashLength, file.uint32(at: 0) == 0x4449_5243 else {
            throw GitError.corrupted("invalid index header")
        }
        let version = file.uint32(at: 4)
        guard (2...4).contains(version) else { throw GitError.unsupported("index version \(version)") }

        let end = file.count - hashLength
        let fixedSize = 40 + hashLength + 2
        let count = Int(file.uint32(at: 8))
        guard count <= (end - 12) / fixedSize else { throw GitError.corrupted("truncated index") }

        var slots = OwnedBuffer<Slot>(minimumCapacity: count)
        var expanded = OwnedBuffer<UInt8>(minimumCapacity: version == 4 ? max(file.count, 4096) : 0)
        var conflicts: [String: UInt8] = [:]
        var position = 12
        // Where the previous entry's path is: in the file, or expanded for version 4.
        var previous = 0..<0
        var previousStage: UInt16 = 0

        for _ in 0..<count {
            let start = position
            guard start + fixedSize <= end else { throw GitError.corrupted("truncated index entry") }
            let flags = UInt16(truncatingIfNeeded: file.uint32(at: start + 40 + hashLength) >> 16)
            position = start + fixedSize
            var extendedFlags: UInt16 = 0
            if flags & 0x4000 != 0 {
                guard version >= 3, position + 2 <= end else { throw GitError.corrupted("invalid index entry flags") }
                extendedFlags = UInt16(truncatingIfNeeded: file.uint32(at: position) >> 16)
                position += 2
            }

            let range: Range<Int>
            if version == 4 {
                let strip = decodeOffsetVarint {
                    guard position < end else { return nil }
                    defer { position += 1 }
                    return file.byte(at: position)
                }
                guard let strip, strip <= previous.count, position < end,
                    let terminator = file.firstIndex(of: 0, in: position..<end)
                else { throw GitError.corrupted("invalid index entry path") }
                let pathStart = expanded.count
                expanded.append(copyOf: previous.lowerBound..<(previous.upperBound - strip))
                expanded.append(contentsOf: file.pointer(to: position..<terminator))
                range = pathStart..<expanded.count
                position = terminator + 1
            } else {
                var length = Int(flags & 0x0FFF)
                if length == 0x0FFF {
                    // Longer paths are found by their terminator.
                    guard let terminator = file.firstIndex(of: 0, in: position..<end) else {
                        throw GitError.corrupted("invalid index entry path")
                    }
                    length = terminator - position
                }
                guard position + length < end, file.byte(at: position + length) == 0 else {
                    throw GitError.corrupted("invalid index entry path")
                }
                range = position..<(position + length)
                // Entries are NUL-padded to a multiple of eight bytes.
                position = start + ((position + length - start + 8) & ~7)
            }

            let path = version == 4 ? expanded.pointer(to: range) : file.pointer(to: range)
            let before = version == 4 ? expanded.pointer(to: previous) : file.pointer(to: previous)
            let stage = (flags >> 12) & 0x3
            // Everything that addresses a directory as a range relies on the order.
            let order = slots.count == 0 ? -1 : Self.compare(before, path)
            // Only a split index has nameless entries: they replace entries of the shared index.
            if range.isEmpty { throw GitError.unsupported("split index") }
            guard order < 0 || (order == 0 && previousStage < stage), range.lowerBound <= UInt32.max else {
                throw GitError.corrupted("index entries are not sorted")
            }
            guard Self.staysInside(path.span) else {
                throw GitError.corrupted("index entry path leaves the working tree")
            }
            previous = range
            previousStage = stage

            var slotFlags = stage
            if flags & 0x8000 != 0 || extendedFlags & 0x4000 != 0 { slotFlags |= Flag.skipsWorkingTree }
            if extendedFlags & 0x2000 != 0 { slotFlags |= Flag.intentToAdd }
            slots.append(
                Slot(
                    fields: UInt32(start), path: UInt32(range.lowerBound), pathLength: UInt32(range.count),
                    flags: slotFlags))
            if stage != 0 { conflicts[path.span.text, default: 0] |= 1 << UInt8(stage - 1) }
        }

        self.count = count
        self.file = file
        self.slots = slots
        expandedPaths = version == 4 ? consume expanded : nil
        self.hashLength = hashLength
        entriesEnd = position
        cacheTree = try Self.readExtensions(file, from: position, to: end, hashLength: hashLength)
        self.conflicts = conflicts.mapValues(Conflict.init(stages:))
        modificationSeconds = file.modificationSeconds
        modificationNanoseconds = file.modificationNanoseconds
    }

    /// Extensions are optional caches, except the two that change what the entries mean.
    private static func readExtensions(
        _ file: MappedFile, from start: Int, to end: Int, hashLength: Int
    ) throws(GitError) -> [CacheTreeNode] {
        var cacheTree: [CacheTreeNode] = []
        var position = start
        while position + 8 <= end {
            let signature = file.uint32(at: position)
            let size = Int(file.uint32(at: position + 4))
            position += 8
            guard size <= end - position else { break }
            switch signature {
            case 0x6C69_6E6B:  // "link"
                if file.pointer(to: position..<min(position + hashLength, end)).contains(where: { $0 != 0 }) {
                    throw GitError.unsupported("split index")
                }
            case 0x7364_6972:  // "sdir"
                throw GitError.unsupported("sparse index")
            case 0x5452_4545:  // "TREE"
                var cursor = position
                // A cache tree that does not parse is no loss: it only saves work.
                if !readCacheTree(
                    file, at: &cursor, end: position + size, hashLength: hashLength, depth: 0, into: &cacheTree)
                {
                    cacheTree = []
                }
            default:
                break
            }
            position += size
        }
        return cacheTree
    }

    /// Reads one node and, recursively, its subtrees: `<name>\0<entries> <subtrees>\n[<id>]`.
    private static func readCacheTree(
        _ file: MappedFile, at position: inout Int, end: Int, hashLength: Int, depth: Int,
        into nodes: inout [CacheTreeNode]
    ) -> Bool {
        guard depth < 512, position < end, let nameEnd = file.firstIndex(of: 0, in: position..<end) else {
            return false
        }
        let name = position..<nameEnd
        position = nameEnd + 1

        func number() -> Int? {
            var isNegative = false
            if position < end, file.byte(at: position) == 0x2D {
                isNegative = true
                position += 1
            }
            var value = 0
            var digits = 0
            while position < end, file.byte(at: position) >= 0x30, file.byte(at: position) <= 0x39, digits < 10 {
                value = value * 10 + Int(file.byte(at: position) - 0x30)
                position += 1
                digits += 1
            }
            return digits == 0 ? nil : (isNegative ? -value : value)
        }
        guard let entryCount = number(), position < end, file.byte(at: position) == 0x20 else { return false }
        position += 1
        guard let subtreeCount = number(), subtreeCount >= 0, position < end, file.byte(at: position) == 0x0A else {
            return false
        }
        position += 1

        let id = position
        if entryCount >= 0 {
            guard position + hashLength <= end else { return false }
            position += hashLength
        }
        let node = nodes.count
        nodes.append(CacheTreeNode(name: name, entryCount: entryCount, id: id, end: 0))
        for _ in 0..<subtreeCount {
            guard readCacheTree(file, at: &position, end: end, hashLength: hashLength, depth: depth + 1, into: &nodes)
            else { return false }
        }
        nodes[node].end = nodes.count
        return true
    }
}

// MARK: - Index restore

extension GitIndex {
    struct Edit {
        let path: String
        let positions: Range<Int>
        let replacement: FileVersion?
    }

    /// Check the exact bytes of the path and the version that the caller reviewed.
    func check(_ name: String, expected: FileVersion?) throws(GitError) -> Range<Int> {
        var name = name
        let range = name.withUTF8 { positions(of: $0) }
        if range.isEmpty && expected == nil {
            // Restoring a deleted file must not create both a file and a directory at one path.
            for slash in name.utf8.indices where name.utf8[slash] == 47 {
                var parent = String(decoding: name.utf8[..<slash], as: UTF8.self)
                guard parent.withUTF8({ positions(of: $0).isEmpty }) else { throw .staleChange(path: name) }
            }
            var directory = name + "/"
            let child = directory.withUTF8 { positions(of: $0).lowerBound }
            if child < count && path(child).starts(with: directory.utf8) { throw .staleChange(path: name) }
            return range
        }
        let first = range.lowerBound
        guard range.count == 1, stage(first) == 0, !skipsWorkingTree(first), !isIntentToAdd(first),
            version(first) == expected
        else { throw .staleChange(path: name) }
        return range
    }

    /// Reads can ignore optional caches. A restore must understand the index before writing.
    func validateForRestore(algorithm: HashAlgorithm) throws(GitError) {
        guard let file else { return }
        let end = file.count - hashLength
        guard entriesEnd <= end else { throw .corrupted("truncated index padding") }
        var check = Digest(algorithm)
        check.update(file.pointer(to: 0..<end).span)
        guard check.finalize(ObjectID.init) == file.id(at: end, byteCount: hashLength) else {
            throw .corrupted("index checksum mismatch")
        }
        try copyExtensions { _ in }
    }

    /// Copy the unchanged runs directly from the mapping. Only the next path depends on an
    /// insertion or removal in version 4. A replacement has no cached working file stat.
    func write(_ edits: [Edit], to output: borrowing AtomicFile, algorithm: HashAlgorithm) throws(GitError) {
        var digest = Digest(algorithm)
        try writeEntries(edits, to: output, digest: &digest)
        let checksum = digest.finalize(ObjectID.init)
        try output.write(checksum.bytes.span)
    }

    private func writeEntries(
        _ edits: [Edit], to output: borrowing AtomicFile, digest: inout Digest
    ) throws(GitError) {
        let version = file?.uint32(at: 4) ?? 2
        let total = edits.reduce(count) { $0 - $1.positions.count + ($1.replacement == nil ? 0 : 1) }
        func emit(_ bytes: Span<UInt8>) throws(GitError) {
            digest.update(bytes)
            try output.write(bytes)
        }
        let header: [UInt32] = [UInt32(0x4449_5243).bigEndian, version.bigEndian, UInt32(total).bigEndian]
        try header.span.withUnsafeBytes { (bytes) throws(GitError) in try emit(bytes.bindMemory(to: UInt8.self).span) }
        var cursor = 0
        var previousLength = 0
        var repair = false

        func copy(until end: Int) throws(GitError) {
            guard let file, cursor < end else { return }
            func offset(_ i: Int) -> Int { i == count ? entriesEnd : Int(slots[i].fields) }
            // A new index timestamp must not make an unrelated racily clean file look clean.
            func racy(_ i: Int) -> Bool {
                Int64(field(i, 8)) >= modificationSeconds && field(i, 36) != 0
            }
            if repair {
                let fixed = 42 + hashLength + (field(cursor, 40 + hashLength) & 0x4000_0000 == 0 ? 0 : 2)
                let position = offset(cursor)
                var entry = Array(file.pointer(to: position..<(position + fixed)))
                if racy(cursor) { entry.replaceSubrange(36..<40, with: [0, 0, 0, 0]) }
                Self.appendPath(path(cursor), after: previousLength, version: version, to: &entry)
                try emit(entry.span)
                cursor += 1
                repair = false
            }
            var start = offset(cursor)
            var scratch: [UInt8] = []
            while cursor < end {
                guard racy(cursor) else {
                    cursor += 1
                    continue
                }
                let position = offset(cursor)
                try emit(file.pointer(to: start..<position).span)
                // A fresh checkout can have thousands of entries in the same second.
                let limit = min(position + 65536, offset(end))
                scratch.removeAll(keepingCapacity: true)
                scratch.append(contentsOf: file.pointer(to: position..<limit))
                repeat {
                    if racy(cursor) {
                        let size = offset(cursor) - position + 36
                        scratch[size] = 0
                        scratch[size + 1] = 0
                        scratch[size + 2] = 0
                        scratch[size + 3] = 0
                    }
                    cursor += 1
                } while cursor < end && offset(cursor) + 40 <= limit
                start = min(limit, offset(cursor))
                try emit(scratch.span.extracting(..<(start - position)))
            }
            try emit(file.pointer(to: start..<offset(end)).span)
            previousLength = path(end - 1).count
        }

        for edit in edits {
            try copy(until: edit.positions.lowerBound)
            cursor = edit.positions.upperBound
            repair = version == 4
            guard let value = edit.replacement, let id = value.id else { continue }
            var entry = [UInt8](repeating: 0, count: 40)
            withUnsafeBytes(of: value.mode.rawValue.bigEndian) { entry.replaceSubrange(24..<28, with: $0) }
            entry += id.bytes
            let length = edit.path.utf8.count
            withUnsafeBytes(of: UInt16(min(length, 4095)).bigEndian) { entry.append(contentsOf: $0) }
            Self.appendPath(edit.path.utf8, after: previousLength, version: version, to: &entry)
            try emit(entry.span)
            previousLength = length
        }
        try copy(until: count)
        try copyExtensions(emit)
    }

    private func copyExtensions(_ emit: (Span<UInt8>) throws(GitError) -> Void) throws(GitError) {
        guard let file else { return }
        let end = file.count - hashLength
        var at = entriesEnd
        while at < end {
            guard end - at >= 8 else { throw .corrupted("truncated index extension") }
            let next = at + 8 + Int(file.uint32(at: at + 4))
            guard next <= end else { throw .corrupted("invalid index extension length") }
            switch file.uint32(at: at) {
            case 0x5245_5543: try emit(file.pointer(to: at..<next).span)  // REUC: resolve undo
            case 0x5452_4545, 0x554E_5452, 0x4653_4D4E, 0x454F_4945, 0x4945_4F54: break  // caches
            default: throw .unsupported("index extension during restore")
            }
            at = next
        }
    }

    private static func appendPath(
        _ path: some Collection<UInt8>, after length: Int, version: UInt32, to entry: inout [UInt8]
    ) {
        if version == 4 {
            var strip = length
            let start = entry.count
            entry.append(UInt8(strip & 127))
            while strip >= 128 {
                strip = (strip >> 7) - 1
                entry.append(UInt8(strip & 127) | 128)
            }
            entry[start...].reverse()
        }
        entry.append(contentsOf: path)
        entry.append(contentsOf: repeatElement(0, count: version == 4 ? 1 : 8 - entry.count % 8))
    }
}
