/// A sorted table of object IDs in a mapped file, with the fanout table that narrows searches in
/// it: how pack indexes and commit-graphs list what they hold.
struct SortedNames: Sendable {
    static let fanoutSize = 256 * 4

    let file: MappedFile
    /// Offset of the fanout table: per leading byte, how many IDs start with it or a smaller one.
    let fanout: Int
    /// Offset of the first ID, and how far apart IDs are.
    let start: Int
    let stride: Int
    let hashLength: Int
    let count: Int

    init(file: MappedFile, fanout: Int, start: Int, stride: Int, hashLength: Int) {
        self.file = file
        self.fanout = fanout
        self.start = start
        self.stride = stride
        self.hashLength = hashLength
        count = Int(file.uint32(at: fanout + 255 * 4))
    }

    @inline(__always)
    func id(at position: Int) -> ObjectID {
        file.id(at: start + position * stride, byteCount: hashLength)
    }

    @inline(__always)
    func isID(at position: Int, _ id: ObjectID) -> Bool {
        position < count && file.compareID(at: start + position * stride, with: id) == 0
    }

    /// The first position of `id`, or `nil` when it is not listed.
    func position(of id: ObjectID) -> Int? {
        guard id.byteCount == hashLength else { return nil }
        let position = lowerBound(of: id)
        return isID(at: position, id) ? position : nil
    }

    /// First position whose ID is not less than `id`, narrowed by the fanout table.
    ///
    /// IDs are compared by their first eight bytes as one integer; only those that agree on
    /// them, in practice the one being looked for, are compared in full.
    func lowerBound(of id: ObjectID) -> Int {
        let key = id.leadingWord
        let bucket = Int(key >> 56)
        var high = min(count, Int(file.uint32(at: fanout + bucket * 4)))
        var low = bucket == 0 ? 0 : min(high, Int(file.uint32(at: fanout + (bucket - 1) * 4)))
        while low < high {
            let middle = (low &+ high) >> 1
            let offset = start + middle * stride
            let leading = file.uint64(at: offset)
            let isLess = leading != key ? leading < key : file.compareID(at: offset, with: id) < 0
            if isLess { low = middle &+ 1 } else { high = middle }
        }
        return low
    }
}
