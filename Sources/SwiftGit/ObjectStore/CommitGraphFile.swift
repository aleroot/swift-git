/// Git's commit-graph: a table of every commit's tree, parents and date, written by
/// `git gc`, `git fetch` or `git maintenance` so that walking history needs no commit to be
/// inflated.
///
/// Read in place from the mapped file, or from the chain of files of an incremental graph.
/// It is an accelerator only: a commit that is not in it (anything newer than the last time it
/// was written) is read from the object database as usual.
final class CommitGraphFile: Sendable {
    /// One file of the graph. An incremental graph is a chain of them, each numbering its
    /// commits after those of the files below it.
    private struct Layer: Sendable {
        let file: MappedFile
        let names: SortedNames
        /// Offsets of the chunks with the per-commit data and the overflow parents.
        let data: Int
        let edges: Range<Int>
        /// Number of commits in the layers below.
        var base = 0

        var count: Int { names.count }
    }

    private let layers: [Layer]
    private let hashLength: Int
    private let total: Int

    private static let noParent: UInt32 = 0x7000_0000
    private static let hasMoreParents: UInt32 = 0x8000_0000
    private static let lastEdge: UInt32 = 0x8000_0000

    /// The graph of the object directory at `directory`, if it has one that can be read.
    init?(objectDirectory directory: String, hashLength: Int) {
        var layers: [Layer] = []
        let single = FileSystem.join(directory, "info/commit-graph")
        let chainDirectory = FileSystem.join(directory, "info/commit-graphs")
        if let layer = Self.read(single, hashLength: hashLength, expectedBases: 0) {
            layers = [layer]
        } else if let chain = FileSystem.text(of: FileSystem.join(chainDirectory, "commit-graph-chain")) {
            // One hash per line, the base of the chain first.
            for line in chain.split(whereSeparator: \.isNewline) {
                let path = FileSystem.join(chainDirectory, "graph-\(line).graph")
                guard var layer = Self.read(path, hashLength: hashLength, expectedBases: layers.count) else {
                    return nil
                }
                layer.base = layers.reduce(0) { $0 + $1.count }
                layers.append(layer)
            }
        }
        guard !layers.isEmpty else { return nil }
        self.layers = layers
        self.hashLength = hashLength
        total = layers.reduce(0) { $0 + $1.count }
    }

    /// What the graph records of the commit `id`; `nil` when it does not list it.
    func node(_ id: ObjectID) -> CommitNode? {
        // Newer layers hold the newer commits, which are asked about most.
        for layer in layers.reversed() {
            guard let position = layer.names.position(of: id) else { continue }
            return node(at: position, in: layer)
        }
        return nil
    }

    private func node(at position: Int, in layer: Layer) -> CommitNode? {
        let file = layer.file
        let record = layer.data + position * (hashLength + 16)
        let first = file.uint32(at: record + hashLength)
        let second = file.uint32(at: record + hashLength + 4)
        // The low 34 bits of the last eight bytes are the commit time.
        let time = Int64(file.uint64(at: record + hashLength + 8) & 0x3_FFFF_FFFF)

        var parents: [ObjectID] = []
        parents.reserveCapacity(2)
        if first != Self.noParent {
            guard let parent = id(at: Int(first)) else { return nil }
            parents.append(parent)
        }
        if second & Self.hasMoreParents != 0 {
            // More than two parents: the others are listed in the edge chunk, the last one flagged.
            var edge = layer.edges.lowerBound + Int(second & ~Self.hasMoreParents) * 4
            while true {
                guard edge + 4 <= layer.edges.upperBound else { return nil }
                let value = file.uint32(at: edge)
                guard let parent = id(at: Int(value & ~Self.lastEdge)) else { return nil }
                parents.append(parent)
                if value & Self.lastEdge != 0 { break }
                edge += 4
            }
        } else if second != Self.noParent {
            guard let parent = id(at: Int(second)) else { return nil }
            parents.append(parent)
        }
        return CommitNode(treeID: file.id(at: record, byteCount: hashLength), parentIDs: parents, time: time)
    }

    /// The ID of the commit numbered `position` across all layers.
    private func id(at position: Int) -> ObjectID? {
        guard position >= 0, position < total else { return nil }
        for layer in layers where position < layer.base + layer.count {
            return layer.names.id(at: position - layer.base)
        }
        return nil
    }

    /// Maps one graph file and checks that its chunks are where and as large as they claim.
    private static func read(_ path: String, hashLength: Int, expectedBases: Int) -> Layer? {
        guard let file = try? MappedFile(path: path), file.count >= 8 + 12 + hashLength,
            file.uint32(at: 0) == 0x4347_5048, file.byte(at: 4) == 1,
            file.byte(at: 5) == (hashLength == 20 ? 1 : 2), Int(file.byte(at: 7)) == expectedBases
        else { return nil }
        let chunkCount = Int(file.byte(at: 6))
        let end = file.count - hashLength
        guard 8 + (chunkCount + 1) * 12 <= end else { return nil }

        // The table of contents: an ID and an offset per chunk, each chunk ending where the next starts.
        var chunks: [UInt32: Range<Int>] = [:]
        for chunk in 0..<chunkCount {
            let entry = 8 + chunk * 12
            guard let start = Int(exactly: file.uint64(at: entry + 4)),
                let next = Int(exactly: file.uint64(at: entry + 16)),
                start <= next, next <= end
            else { return nil }
            chunks[file.uint32(at: entry)] = start..<next
        }
        guard let fanout = chunks[0x4F49_4446], fanout.count == SortedNames.fanoutSize,
            let names = chunks[0x4F49_444C], let data = chunks[0x4344_4154]
        else { return nil }
        let ids = SortedNames(
            file: file, fanout: fanout.lowerBound, start: names.lowerBound, stride: hashLength, hashLength: hashLength)
        guard names.count == ids.count * hashLength, data.count == ids.count * (hashLength + 16) else { return nil }
        let edges = chunks[0x4544_4745] ?? 0..<0
        return Layer(file: file, names: ids, data: data.lowerBound, edges: edges)
    }
}
