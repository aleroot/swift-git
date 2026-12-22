/// A pack index (`.idx`): sorted object IDs with their pack offsets.
///
/// Version 2 keeps names, offsets and 64-bit offsets in separate tables after a header;
/// the headerless version 1, still read by git, stores each offset just before its name.
final class PackIndex: Sendable {
    private let file: MappedFile
    private let names: SortedNames
    private let isVersion1: Bool
    private var offsetsOffset: Int { names.start + names.count * (names.hashLength + 4) }
    private var largeOffsetsOffset: Int { offsetsOffset + names.count * 4 }
    /// The reverse index (`.rev`) git writes next to a pack index: the positions of its names in
    /// the order their objects have in the pack. `nil` when there is none.
    private let packOrder: Lazy<MappedFile?>
    /// Size of the header of a reverse index.
    private static let packOrderStart = 12

    init(path: String, hashLength: Int) throws(GitError) {
        file = try MappedFile(path: path)
        guard file.count >= 8 + SortedNames.fanoutSize else {
            throw GitError.corrupted("truncated pack index: \(path)")
        }
        isVersion1 = file.uint32(at: 0) != 0xFF74_4F63
        guard isVersion1 || file.uint32(at: 4) == 2 else {
            throw GitError.unsupported("pack index version \(file.uint32(at: 4))")
        }
        let fanout = isVersion1 ? 0 : 8
        names = SortedNames(
            file: file, fanout: fanout, start: fanout + SortedNames.fanoutSize + (isVersion1 ? 4 : 0),
            stride: hashLength + (isVersion1 ? 4 : 0), hashLength: hashLength)
        let tables = names.count * (hashLength + (isVersion1 ? 4 : 8))
        guard file.count >= fanout + SortedNames.fanoutSize + tables + 2 * hashLength else {
            throw GitError.corrupted("truncated pack index: \(path)")
        }
        let size = Self.packOrderStart + names.count * 4 + 2 * hashLength
        packOrder = Lazy {
            guard let file = try? MappedFile(path: path.dropLast(4) + ".rev"), file.count == size,
                file.uint32(at: 0) == 0x5249_4458, file.uint32(at: 4) == 1
            else { return nil }
            return file
        }
    }

    /// How many objects come before the one at `offset` in the pack; `nil` when the pack has no
    /// reverse index to tell.
    func rank(ofOffset target: Int) -> Int? {
        guard let order = packOrder.value else { return nil }
        var low = 0, high = names.count
        while low < high {
            let middle = (low + high) >> 1
            guard let offset = entry(ranked: middle, order)?.offset else { return nil }
            if offset == target { return middle }
            if offset < target { low = middle + 1 } else { high = middle }
        }
        return nil
    }

    /// The objects that have `ranks` in the order of the pack.
    func entries(ranked ranks: Range<Int>) -> [(id: ObjectID, offset: Int)] {
        guard let order = packOrder.value else { return [] }
        return ranks.clamped(to: 0..<names.count).compactMap { entry(ranked: $0, order) }
    }

    private func entry(ranked rank: Int, _ order: MappedFile) -> (id: ObjectID, offset: Int)? {
        let position = Int(order.uint32(at: Self.packOrderStart + rank * 4))
        guard position < names.count, let offset = offset(at: position) else { return nil }
        return (names.id(at: position), offset)
    }

    /// Offset of `id` inside the pack, or `nil` when the pack does not contain it.
    func offset(of id: ObjectID) -> Int? {
        names.position(of: id).flatMap(offset(at:))
    }

    /// Every offset of `id`: a pack can hold an object more than once, and only some of the
    /// copies may be usable as a delta base (`offset(of:)` returns the first).
    func offsets(of id: ObjectID) -> [Int] {
        guard var position = names.position(of: id) else { return [] }
        var offsets: [Int] = []
        while names.isID(at: position, id) {
            if let offset = offset(at: position) { offsets.append(offset) }
            position += 1
        }
        return offsets
    }

    func ids(matching prefix: ObjectIDPrefix) -> [ObjectID] {
        guard let lowest = prefix.lowerBound(byteCount: names.hashLength) else { return [] }
        var matches: [ObjectID] = []
        for position in names.lowerBound(of: lowest)..<names.count {
            let id = names.id(at: position)
            guard prefix.matches(id) else { break }
            matches.append(id)
        }
        return matches
    }

    /// The ID stored at `offset` in the pack, found by a scan: only damaged packs need it.
    func id(atOffset target: Int) -> ObjectID? {
        (0..<names.count).first { offset(at: $0) == target }.map(names.id(at:))
    }

    private func offset(at position: Int) -> Int? {
        if isVersion1 { return Int(file.uint32(at: names.start - 4 + position * names.stride)) }
        let small = file.uint32(at: offsetsOffset + position * 4)
        guard small & 0x8000_0000 != 0 else { return Int(small) }
        let entry = largeOffsetsOffset + Int(small & 0x7FFF_FFFF) * 8
        guard entry + 8 <= file.count else { return nil }
        return Int(exactly: file.uint64(at: entry))
    }
}

/// A pack file (`.pack`) and its index: many objects in one file, most of them
/// stored as deltas against another object.
final class PackFile: Sendable {
    let path: String
    private let index: PackIndex
    private let data: MappedFile
    private let hashLength: Int
    /// Reconstructed delta bases, keyed by pack offset. Sibling objects share
    /// base chains, so this is what keeps reads of related objects cheap.
    private let bases = BoundedCache<Int, RawObject>(limit: 8 << 20)

    private static let maximumChainLength = 4096

    /// - Parameter indexPath: path of the `.idx`; the `.pack` sits next to it.
    init(indexPath: String, hashLength: Int) throws(GitError) {
        path = String(indexPath.dropLast(4)) + ".pack"
        index = try PackIndex(path: indexPath, hashLength: hashLength)
        data = try MappedFile(path: path)
        self.hashLength = hashLength
        guard data.count >= 12 + hashLength, data.uint32(at: 0) == 0x5041_434B,
            data.uint32(at: 4) == 2 || data.uint32(at: 4) == 3
        else { throw GitError.corrupted("invalid pack header: \(path)") }
    }

    func ids(matching prefix: ObjectIDPrefix) -> [ObjectID] {
        index.ids(matching: prefix)
    }

    /// Releases the reconstructed delta bases.
    func purge() {
        bases.removeAll()
    }

    /// - Parameter externalBases: where to look up `REF_DELTA` bases that are not in this pack.
    func read(_ id: ObjectID, externalBases: any ObjectStore) throws(GitError) -> RawObject? {
        guard let offset = index.offset(of: id) else { return nil }
        return try object(at: offset, externalBases: externalBases)
    }

    /// Commits are read ahead in blocks of this many neighbours in the pack.
    static let blockLength = 32

    /// The block the object named `id` belongs to; `nil` when it is not in this pack, or the pack
    /// has no reverse index to read ahead by.
    func block(of id: ObjectID) -> Int? {
        index.offset(of: id).flatMap(index.rank(ofOffset:)).map { $0 / Self.blockLength }
    }

    /// The commits of a block. git stores commits next to each other, so the first object that
    /// is something else, or is damaged, ends it.
    func nodes(inBlock block: Int, externalBases: any ObjectStore) -> [(id: ObjectID, node: CommitNode)] {
        var nodes: [(id: ObjectID, node: CommitNode)] = []
        let start = block * Self.blockLength
        for (id, offset) in index.entries(ranked: start..<(start + Self.blockLength)) {
            guard let node = try? node(id, at: offset, externalBases: externalBases) else { break }
            nodes.append((id, node))
        }
        return nodes
    }

    /// How much of a commit is decoded for a walk at first: room for the tree, a few parents,
    /// the author and the committer, which is where the headers a walk needs end.
    private static let nodePrefixLength = 384

    /// The commit named `id` for a walk, or `nil` when it is not in this pack. Only its start is
    /// decoded when that is enough.
    func node(_ id: ObjectID, externalBases: any ObjectStore) throws(GitError) -> CommitNode? {
        guard let offset = index.offset(of: id) else { return nil }
        return try node(id, at: offset, externalBases: externalBases)
    }

    private func node(_ id: ObjectID, at offset: Int, externalBases: any ObjectStore) throws(GitError) -> CommitNode {
        let header = try entryHeader(at: offset)
        if case .whole(.commit) = header.kind, header.size > Self.nodePrefixLength {
            let source = try compressedData(at: header.dataOffset)
            let prefix = try [UInt8](capacity: Self.nodePrefixLength) { (buffer) throws(GitError) in
                try Inflater.inflatePrefix(source, into: buffer)
            }
            if let node = CommitNode(headers: prefix, isComplete: false) { return node }
        } else if case .whole(let type) = header.kind, type != .commit {
            throw GitError.unexpectedObjectType(id: id, expected: .commit, actual: type)
        }
        let object = try object(at: offset, externalBases: externalBases)
        guard object.type == .commit else {
            throw GitError.unexpectedObjectType(id: id, expected: .commit, actual: object.type)
        }
        return try CommitNode(id: id, data: object.data)
    }

    /// Type and size of `id`, found by walking entry headers only.
    func header(_ id: ObjectID, externalBases: any ObjectStore) throws(GitError) -> ObjectHeader? {
        guard var current = index.offset(of: id) else { return nil }
        // A delta's own header gives the size of the result; its type is that of the chain's base.
        var size: Int?
        var visited: [Int] = []
        for _ in 0...Self.maximumChainLength {
            let header = try entryHeader(at: current)
            switch header.kind {
            case .whole(let type):
                return ObjectHeader(type: type, size: size ?? header.size)
            case .offsetDelta:
                let (distance, dataOffset) = try offsetDeltaBase(at: header.dataOffset)
                guard distance > 0, distance <= current else {
                    throw GitError.corrupted("invalid delta base in \(path)")
                }
                if size == nil { size = try deltaResultSize(at: dataOffset) }
                visited.append(current)
                current -= distance
            case .referenceDelta:
                let (baseID, dataOffset) = try referenceDeltaBase(at: header.dataOffset)
                let resultSize: Int
                if let size { resultSize = size } else { resultSize = try deltaResultSize(at: dataOffset) }
                size = resultSize
                if let baseOffset = try baseOffset(of: baseID, notIn: visited) {
                    visited.append(current)
                    current = baseOffset
                } else {
                    guard let base = try outside({ () throws(GitError) in try externalBases.header(baseID) }) else {
                        throw GitError.objectNotFound(baseID.hex)
                    }
                    return ObjectHeader(type: base.type, size: resultSize)
                }
            }
        }
        throw GitError.corrupted("delta chain too long in \(path)")
    }

    /// How the content of an entry is stored.
    private enum EntryKind {
        case whole(ObjectType)
        /// A delta against the entry some distance before it, or against the object with some ID.
        case offsetDelta, referenceDelta
    }

    private struct PendingDelta {
        let entryOffset: Int
        let dataOffset: Int
        let size: Int
    }

    private func object(at offset: Int, externalBases: any ObjectStore) throws(GitError) -> RawObject {
        do {
            return try resolve(at: offset, externalBases: externalBases)
        } catch {
            return try recover(at: offset, externalBases: externalBases, failure: error)
        }
    }

    /// How many lookups outside a pack, each made to answer the one before, led to this one.
    @TaskLocal private static var externalDepth = 0
    /// git keeps the base of every delta in the same pack, so only damage takes a lookup
    /// elsewhere, and rarely more than one. Crafted packs could send it in circles.
    private static let maximumExternalDepth = 6

    /// Runs `lookup`, which asks the rest of the repository for the base of a delta.
    private func outside<Result>(_ lookup: () throws(GitError) -> Result) throws(GitError) -> Result {
        guard Self.externalDepth < Self.maximumExternalDepth else {
            throw GitError.corrupted("delta chain leads through too many packs: \(path)")
        }
        let result = Self.$externalDepth.withValue(Self.externalDepth + 1) { () -> Swift.Result<Result, GitError> in
            do throws(GitError) { return .success(try lookup()) } catch { return .failure(error) }
        }
        return try result.get()
    }

    /// Rebuilds the delta at `offset` when its chain is damaged further down: like git, the
    /// delta's base is then read by its ID from wherever else the repository has a copy (a loose
    /// object, another pack). Fails with the original error when there is no such copy.
    private func recover(
        at offset: Int, externalBases: any ObjectStore, failure: GitError
    ) throws(GitError)
        -> RawObject
    {
        guard let header = try? entryHeader(at: offset) else { throw failure }
        let baseID: ObjectID?
        let dataOffset: Int
        switch header.kind {
        case .offsetDelta:
            guard let (distance, start) = try? offsetDeltaBase(at: header.dataOffset), distance > 0, distance <= offset
            else { throw failure }
            baseID = index.id(atOffset: offset - distance)
            dataOffset = start
        case .referenceDelta:
            guard let (id, start) = try? referenceDeltaBase(at: header.dataOffset) else { throw failure }
            baseID = id
            dataOffset = start
        case .whole:
            throw failure
        }
        guard let baseID, let base = try? outside({ () throws(GitError) in try externalBases.object(baseID) }) else {
            throw failure
        }
        let delta = PendingDelta(entryOffset: offset, dataOffset: dataOffset, size: header.size)
        return RawObject(type: base.type, data: try apply(delta, to: base.data))
    }

    private func resolve(at offset: Int, externalBases: any ObjectStore) throws(GitError) -> RawObject {
        // Most objects that are read are whole or one delta away from a cached base: only
        // longer chains need the list of deltas to replay.
        let header = try entryHeader(at: offset)
        if case .whole(let type) = header.kind {
            return RawObject(type: type, data: try inflate(at: header.dataOffset, size: header.size))
        }

        // Walk down the delta chain to a full object, then replay the deltas back up.
        var pending: [PendingDelta] = []
        var current = offset
        var base: RawObject?

        while base == nil {
            if let cached = bases[current] {
                base = cached
                break
            }
            guard pending.count < Self.maximumChainLength else {
                throw GitError.corrupted("delta chain too long in \(path)")
            }
            let header = try entryHeader(at: current)
            switch header.kind {
            case .whole(let type):
                // The root of a chain is the base every object of the chain is rebuilt from.
                let root = RawObject(type: type, data: try inflate(at: header.dataOffset, size: header.size))
                bases.insert(root, for: current, cost: root.data.count)
                base = root
            case .offsetDelta:
                let (distance, dataOffset) = try offsetDeltaBase(at: header.dataOffset)
                guard distance > 0, distance <= current else {
                    throw GitError.corrupted("invalid delta base in \(path)")
                }
                pending.append(PendingDelta(entryOffset: current, dataOffset: dataOffset, size: header.size))
                current -= distance
            case .referenceDelta:
                let (baseID, dataOffset) = try referenceDeltaBase(at: header.dataOffset)
                pending.append(PendingDelta(entryOffset: current, dataOffset: dataOffset, size: header.size))
                if let baseOffset = try baseOffset(of: baseID, notIn: pending.map(\.entryOffset)) {
                    current = baseOffset
                } else {
                    base = try outside { () throws(GitError) in try externalBases.object(baseID) }
                }
            }
        }

        guard var object = base else { throw GitError.corrupted("unresolved delta in \(path)") }
        for (depth, delta) in pending.enumerated().reversed() {
            object = RawObject(type: object.type, data: try apply(delta, to: object.data))
            // What was rebuilt on the way served as a base. So will the requested object if
            // it is a tree or a commit: the next version of a directory is usually stored as
            // a delta against this one, and a walk through history asks for it next.
            if depth > 0 || object.type != .blob {
                bases.insert(object, for: delta.entryOffset, cost: object.data.count)
            }
        }
        return object
    }

    /// Where in this pack the base of a `REF_DELTA` is, taking a copy that is not already part of
    /// the chain being resolved: git resolves a pack holding an object twice, once as a delta
    /// against the other copy's own delta, through its whole copy. `nil` when the pack lacks it.
    private func baseOffset(of id: ObjectID, notIn chain: [Int]) throws(GitError) -> Int? {
        let offsets = index.offsets(of: id)
        guard !offsets.isEmpty else { return nil }
        guard let offset = offsets.first(where: { !chain.contains($0) }) else {
            throw GitError.corrupted("delta cycle at \(id.hex) in \(path)")
        }
        return offset
    }

    /// Inflates the instructions of `delta` into scratch memory and runs them against `base`.
    private func apply(_ delta: PendingDelta, to base: [UInt8]) throws(GitError) -> [UInt8] {
        guard delta.size >= 0, delta.size <= Inflater.maximumSize else {
            throw GitError.corrupted("implausible delta size in \(path)")
        }
        let source = try compressedData(at: delta.dataOffset)
        // Instructions are small (a few hundred bytes for a tree or a commit): on the stack.
        return try withUnsafeTemporaryAllocation(byteCount: delta.size + 1, alignment: 1) {
            (scratch) throws(GitError) -> [UInt8] in
            var inflater = try Inflater(source)
            let count = try inflater.read(into: scratch)
            guard inflater.isFinished, count == delta.size else {
                throw GitError.corrupted("delta does not inflate to its recorded size in \(path)")
            }
            return try Delta.apply(scratch.bindMemory(to: UInt8.self).extracting(..<count).span, to: base)
        }
    }

    /// Entry header: 3 type bits and a little-endian base-128 size.
    private func entryHeader(at offset: Int) throws(GitError) -> (kind: EntryKind, size: Int, dataOffset: Int) {
        var position = offset
        guard position >= 12, position < data.count else {
            throw GitError.corrupted("pack offset out of range in \(path)")
        }
        var byte = data.byte(at: position)
        position += 1
        let kind: EntryKind
        switch (byte >> 4) & 7 {
        case 1: kind = .whole(.commit)
        case 2: kind = .whole(.tree)
        case 3: kind = .whole(.blob)
        case 4: kind = .whole(.tag)
        case 6: kind = .offsetDelta
        case 7: kind = .referenceDelta
        case let type: throw GitError.corrupted("unknown pack entry type \(type) in \(path)")
        }
        var size = Int(byte & 0x0F)
        var shift = 4
        while byte & 0x80 != 0 {
            guard position < data.count, shift < 57 else {
                throw GitError.corrupted("invalid pack entry header in \(path)")
            }
            byte = data.byte(at: position)
            position += 1
            size |= Int(byte & 0x7F) << shift
            shift += 7
        }
        return (kind, size, position)
    }

    /// `OFS_DELTA` base: how far before this entry the base entry starts.
    private func offsetDeltaBase(at offset: Int) throws(GitError) -> (distance: Int, dataOffset: Int) {
        var position = offset
        let distance = decodeOffsetVarint {
            guard position < data.count else { return nil }
            defer { position += 1 }
            return data.byte(at: position)
        }
        guard let distance else { throw GitError.corrupted("invalid delta offset in \(path)") }
        return (distance, position)
    }

    /// `REF_DELTA` base: the ID of the base object.
    private func referenceDeltaBase(at offset: Int) throws(GitError) -> (id: ObjectID, dataOffset: Int) {
        let end = offset + hashLength
        guard end <= data.count else { throw GitError.corrupted("truncated pack entry in \(path)") }
        return (data.id(at: offset, byteCount: hashLength), end)
    }

    /// Size of the object a delta produces, read from the start of its instructions.
    private func deltaResultSize(at offset: Int) throws(GitError) -> Int {
        let source = try compressedData(at: offset)
        return try withUnsafeTemporaryAllocation(byteCount: 20, alignment: 1) { (prefix) throws(GitError) -> Int in
            let count = try Inflater.inflatePrefix(source, into: prefix)
            return try Delta.sizes(in: prefix.bindMemory(to: UInt8.self).extracting(..<count).span).result
        }
    }

    private func inflate(at offset: Int, size: Int) throws(GitError) -> [UInt8] {
        try Inflater.inflate(compressedData(at: offset), size: size)
    }

    /// Everything from `offset` on: a zlib stream says itself where it ends.
    private func compressedData(at offset: Int) throws(GitError) -> UnsafeRawBufferPointer {
        guard offset < data.count else { throw GitError.corrupted("truncated pack entry in \(path)") }
        return UnsafeRawBufferPointer(data.pointer(to: offset..<data.count))
    }
}

/// Git's binary delta format: copy ranges of a base object, insert literal bytes.
enum Delta {
    static func apply(_ delta: Span<UInt8>, to base: [UInt8]) throws(GitError) -> [UInt8] {
        let (baseSize, resultSize, start) = try sizes(in: delta)
        guard baseSize == base.count else { throw GitError.corrupted("delta base size mismatch") }
        guard resultSize <= Inflater.maximumSize else { throw GitError.corrupted("implausible delta result size") }
        return try base.withSpan { (base) throws(GitError) in
            try [UInt8](capacity: resultSize) { (output) throws(GitError) in
                try run(delta, from: start, base: base, into: output)
                return resultSize
            }
        }
    }

    /// Executes the instructions, which have to fill `output` exactly.
    private static func run(
        _ delta: Span<UInt8>, from start: Int, base: Span<UInt8>, into output: UnsafeMutableRawBufferPointer
    ) throws(GitError) {
        var written = 0
        @inline(__always) func emit(_ bytes: Span<UInt8>) throws(GitError) {
            guard bytes.count <= output.count - written, let destination = output.baseAddress else {
                throw GitError.corrupted("delta result size mismatch")
            }
            bytes.withUnsafeBufferPointer {
                (destination + written).copyMemory(from: $0.baseAddress.unsafelyUnwrapped, byteCount: $0.count)
            }
            written += bytes.count
        }

        var position = start
        while position < delta.count {
            let command = delta[position]
            position += 1
            if command & 0x80 != 0 {
                // Each of the low seven bits says whether one more byte of offset or length follows.
                guard position + (command & 0x7F).nonzeroBitCount <= delta.count else {
                    throw GitError.corrupted("truncated delta")
                }
                var operand = 0
                for bit in 0..<7 where command & (1 << bit) != 0 {
                    operand |= Int(delta[position]) << (8 * bit)
                    position += 1
                }
                let offset = operand & 0xFFFF_FFFF
                let length = operand >> 32 == 0 ? 0x10000 : operand >> 32
                guard offset + length <= base.count else { throw GitError.corrupted("delta copy out of range") }
                try emit(base.extracting(offset..<(offset + length)))
            } else if command != 0 {
                let end = position + Int(command)
                guard end <= delta.count else { throw GitError.corrupted("truncated delta") }
                try emit(delta.extracting(position..<end))
                position = end
            } else {
                throw GitError.corrupted("invalid delta instruction")
            }
        }
        guard written == output.count else { throw GitError.corrupted("delta result size mismatch") }
    }

    /// The two sizes every delta starts with; `end` is the offset of the first instruction.
    static func sizes(in delta: Span<UInt8>) throws(GitError) -> (base: Int, result: Int, end: Int) {
        var position = 0
        let base = try size(in: delta, at: &position)
        let result = try size(in: delta, at: &position)
        return (base, result, position)
    }

    private static func size(in delta: Span<UInt8>, at position: inout Int) throws(GitError) -> Int {
        var value = 0
        var shift = 0
        while true {
            guard position < delta.count, shift < 57 else { throw GitError.corrupted("truncated delta header") }
            let byte = delta[position]
            position += 1
            value |= Int(byte & 0x7F) << shift
            shift += 7
            if byte & 0x80 == 0 { return value }
        }
    }
}
