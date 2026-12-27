/// Walks the commit graph: history listing, merge bases, ahead/behind counts.
struct CommitGraph {
    let objects: any ObjectStore
    let differ: SnapshotDiffer
    /// Commits whose parents were cut off by a shallow clone.
    var shallow: Set<ObjectID> = []

    /// Commits reachable from `starts`, newest first.
    /// - Parameter path: when set, only the commits that changed this file or directory, with
    ///   history simplified the way `git log -- <path>` simplifies it: a commit that has the path
    ///   exactly as one of its parents has it is left out, and of its parents only that one is
    ///   followed. A change that was made on a side branch and did not survive the merge is
    ///   therefore not history.
    func log(from starts: [ObjectID], limit: Int?, touching path: String?) throws(GitError) -> [Commit] {
        try log(from: starts, limit: limit, touching: path, matching: nil)
    }

    /// The one walk behind both entry points. `filter` keeps only the commits that match;
    /// `limit` counts what is kept. Date bounds read the committer time the walk already has,
    /// so a date-only filter still decodes the kept commits on several cores afterwards; an
    /// author or message constraint decodes during the walk, because only the text decides.
    func log(
        from starts: [ObjectID], limit: Int?, touching path: String?, matching filter: LogFilter?
    ) throws(GitError) -> [Commit] {
        let filter = filter.flatMap { $0.isEmpty ? nil : $0 }
        var table = CommitTable(objects: objects, shallow: shallow)
        var queue = PriorityQueue<Visit>()
        var queued: Set<Int> = []
        var lookup = path.map { PathLookup(objects: objects, hashLength: differ.hashLength, path: $0) }
        var found: [ObjectID] = []
        // Commits already decoded to test the filter, aligned with `found`; only allocated
        // when a text constraint decodes during the walk, so the fast path carries no extra.
        var decoded: [Commit?]? = filter?.decodesDuringWalk == true ? [] : nil

        func enqueue(_ slot: Int) {
            guard queued.insert(slot).inserted else { return }
            queue.push(Visit(time: table.nodes[slot].time, sequence: queued.count, slot: slot))
        }

        for start in starts { enqueue(try table.slot(of: objects.peel(start, to: .commit))) }
        var checkpoint = CancellationCheckpoint()
        walk: while let next = queue.pop() {
            try checkpoint.step()
            let node = table.nodes[next.slot]
            if lookup != nil {
                let current = try lookup?.entry(in: node.treeID)
                for parent in node.parentIDs {
                    let slot = try table.slot(of: parent)
                    if try lookup?.entry(in: table.nodes[slot].treeID) == current {
                        enqueue(slot)
                        continue walk
                    }
                }
                // Different from every parent; a commit without parents introduces what it has.
                if node.parentIDs.isEmpty, current == nil { continue }
            }
            var keep = true
            if let since = filter?.since, node.time < since { keep = false }
            if let until = filter?.until, node.time > until { keep = false }
            var commit: Commit?
            if keep, let filter, filter.decodesDuringWalk {
                let id = table.ids[next.slot]
                let candidate = try Commit(id: id, data: objects.object(id, as: .commit, once: true).data)
                if filter.matches(candidate) { commit = candidate } else { keep = false }
            }
            if keep {
                found.append(table.ids[next.slot])
                decoded?.append(commit)
                if let limit, found.count >= limit { break }
            }
            for parent in node.parentIDs { enqueue(try table.slot(of: parent)) }
        }
        // What the walk did not decode already is decoded on several cores.
        let isLong = found.count > 1000
        return try Parallel.map(found.count, minimumPerWorker: 64) { (item) throws(GitError) -> Commit in
            if let commit = decoded?[item] { return commit }
            return try Commit(id: found[item], data: objects.object(found[item], as: .commit, once: isLong).data)
        }
    }

    /// The best common ancestor of two commits, or `nil` when their histories are unrelated.
    func mergeBase(_ first: ObjectID, _ second: ObjectID) throws(GitError) -> ObjectID? {
        try paint(first, second).bases.first
    }

    /// Commits reachable only from `local` (ahead) and only from `upstream` (behind).
    func aheadBehind(local: ObjectID, upstream: ObjectID) throws(GitError) -> (ahead: Int, behind: Int) {
        let result = try paint(local, upstream)
        return (result.ahead, result.behind)
    }

    /// Colours the ancestors of two commits, newest first, until everything left to visit is
    /// known to be shared.
    private func paint(
        _ first: ObjectID, _ second: ObjectID
    ) throws(GitError) -> (bases: [ObjectID], ahead: Int, behind: Int) {
        var painter = Painter(objects: objects, shallow: shallow)
        try painter.run(try objects.peel(first, to: .commit), try objects.peel(second, to: .commit))
        return (painter.bases, painter.ahead, painter.behind)
    }
}

/// A commit waiting for its turn in a walk.
private struct Visit: Comparable {
    let time: Int64
    let sequence: Int
    let slot: Int

    /// Newer commits first; ties in the order they were discovered.
    static func < (lhs: Visit, rhs: Visit) -> Bool {
        lhs.time != rhs.time ? lhs.time < rhs.time : lhs.sequence > rhs.sequence
    }
}

/// The commits a walk has met. Each gets a slot in flat arrays, so that a link to a parent costs
/// one dictionary lookup and everything else about a commit an array access.
private struct CommitTable {
    let objects: any ObjectStore
    /// Commits whose parents were cut off by a shallow clone.
    let shallow: Set<ObjectID>
    private(set) var ids: [ObjectID] = []
    private(set) var nodes: [CommitNode] = []
    private var slots: [ObjectID: Int] = [:]

    init(objects: any ObjectStore, shallow: Set<ObjectID>) {
        self.objects = objects
        self.shallow = shallow
    }

    mutating func slot(of id: ObjectID) throws(GitError) -> Int {
        if let known = slots[id] { return known }
        var node = try objects.node(id, visited: ids.count)
        if shallow.contains(id) { node = CommitNode(treeID: node.treeID, parentIDs: [], time: node.time) }
        slots[id] = ids.count
        ids.append(id)
        nodes.append(node)
        return ids.count - 1
    }
}

/// The walk behind merge bases and ahead/behind counts.
private struct Painter {
    private(set) var bases: [ObjectID] = []
    private(set) var ahead = 0
    private(set) var behind = 0

    private var table: CommitTable
    /// What is known about the commit in each slot.
    private var state: [UInt8] = []
    private var queue = PriorityQueue<Visit>()
    private var sequence = 0
    /// Queued commits not yet known to be shared: what the walk is still about.
    private var unsettled = 0

    /// Reachable from the first commit, from the second, and known to be shared history.
    private static let firstSide: UInt8 = 1
    private static let secondSide: UInt8 = 2
    private static let stale: UInt8 = 4
    private static let inherited: UInt8 = 0b111
    /// Currently counted as ahead, or as behind.
    private static let countedFirst: UInt8 = 8
    private static let countedSecond: UInt8 = 16
    private static let isUnsettled: UInt8 = 32
    /// How many commits to look past the point where the walk seems finished.
    private static let slop = 5

    init(objects: any ObjectStore, shallow: Set<ObjectID>) {
        table = CommitTable(objects: objects, shallow: shallow)
    }

    private mutating func slot(of id: ObjectID) throws(GitError) -> Int {
        let slot = try table.slot(of: id)
        if slot == state.count { state.append(0) }
        return slot
    }

    /// Adds `bits` to what is known about a commit and queues it to pass them on.
    private mutating func mark(_ slot: Int, _ bits: UInt8) {
        let existing = state[slot]
        guard existing & bits != bits else { return }
        var updated = existing | bits
        let isUnsettled = updated & Self.stale == 0
        if isUnsettled != (existing & Self.isUnsettled != 0) {
            unsettled += isUnsettled ? 1 : -1
            updated ^= Self.isUnsettled
        }
        state[slot] = updated
        queue.push(Visit(time: table.nodes[slot].time, sequence: sequence, slot: slot))
        sequence += 1
    }

    mutating func run(_ first: ObjectID, _ second: ObjectID) throws(GitError) {
        mark(try slot(of: first), Self.firstSide)
        mark(try slot(of: second), Self.secondSide)
        var oldestCounted = Int64.max
        var slop = Self.slop
        var checkpoint = CancellationCheckpoint()
        while let newest = queue.first {
            try checkpoint.step()
            if unsettled > 0 {
                slop = Self.slop
            } else if ahead + behind == 0 {
                break
            } else if newest.time >= oldestCounted {
                // Everything left is shared history, but commit dates can lie: a
                // commit counted on one side may still turn out to be an ancestor
                // of what is left, as long as that is not older than all of them.
                slop = Self.slop
            } else {
                // Past that point git looks a few commits further, and so does this.
                slop -= 1
                if slop < 0 { break }
            }
            guard let next = queue.pop() else { break }
            let current = next.slot
            var bits = state[current]
            if bits & Self.isUnsettled != 0 {
                unsettled -= 1
                bits &= ~Self.isUnsettled
            }
            // A commit can be revisited once more is known about it: undo its earlier count.
            if bits & Self.countedFirst != 0 { ahead -= 1 }
            if bits & Self.countedSecond != 0 { behind -= 1 }
            bits &= ~(Self.countedFirst | Self.countedSecond)

            let sides = bits & (Self.firstSide | Self.secondSide)
            if sides == Self.firstSide {
                ahead += 1
                bits |= Self.countedFirst
                oldestCounted = min(oldestCounted, next.time)
            } else if sides == Self.secondSide {
                behind += 1
                bits |= Self.countedSecond
                oldestCounted = min(oldestCounted, next.time)
            } else if bits & Self.stale == 0 {
                bases.append(table.ids[current])
                bits |= Self.stale
            }
            state[current] = bits
            for parent in table.nodes[current].parentIDs { mark(try slot(of: parent), bits & Self.inherited) }
        }
        try removeRedundantBases()
    }

    /// Keeps only the common ancestors no other one descends from. The walk can meet an
    /// ancestor of the best base first, when commit dates do not tell them apart.
    private mutating func removeRedundantBases() throws(GitError) {
        guard bases.count > 1 else { return }
        var kept: [ObjectID] = []
        for (position, candidate) in bases.enumerated() {
            let others = bases.enumerated().filter { $0.offset != position }.map(\.element)
            if try !isAncestor(candidate, ofAnyOf: others) { kept.append(candidate) }
        }
        bases = kept
    }

    /// Walks back from `descendants`, never past commits older than `ancestor`, which
    /// cannot lead to it as long as commit dates hold.
    private mutating func isAncestor(_ ancestor: ObjectID, ofAnyOf descendants: [ObjectID]) throws(GitError) -> Bool {
        let cutoff = table.nodes[try slot(of: ancestor)].time
        var seen = Set(descendants)
        var pending = descendants
        var checkpoint = CancellationCheckpoint()
        while let id = pending.popLast() {
            try checkpoint.step()
            if id == ancestor { return true }
            let node = table.nodes[try slot(of: id)]
            guard node.time >= cutoff else { continue }
            for parent in node.parentIDs where seen.insert(parent).inserted { pending.append(parent) }
        }
        return false
    }
}

/// Finds what one path names in tree after tree.
///
/// Walking the history of a path asks the same question of every commit. Most commits leave
/// most directories alone, so the answer is remembered per directory tree: only the trees that
/// actually changed on the way down to the path are read.
struct PathLookup {
    struct Entry: Equatable {
        let id: ObjectID
        let mode: FileMode
    }

    let objects: any ObjectStore
    let hashLength: Int
    private let components: [[UInt8]]
    /// Per component of the path: what it names in the trees that were already searched.
    private var known: [[ObjectID: Entry?]]
    private static let capacity = 4096

    init(objects: any ObjectStore, hashLength: Int, path: String) {
        self.objects = objects
        self.hashLength = hashLength
        components = path.split(separator: "/").map { Array($0.utf8) }
        known = Array(repeating: [:], count: components.count)
    }

    /// The file or directory at the path below `root`, or `nil` when there is none.
    mutating func entry(in root: ObjectID) throws(GitError) -> Entry? {
        var tree = root
        for (depth, component) in components.enumerated() {
            let found: Entry?
            if let remembered = known[depth][tree] {
                found = remembered
            } else {
                let data = try objects.object(tree, as: .tree).data
                found = TreeCursor.entry(named: component.span, in: data, hashLength: hashLength)
                    .map { Entry(id: $0.id, mode: $0.mode) }
                if known[depth].count >= Self.capacity { known[depth].removeAll(keepingCapacity: true) }
                known[depth][tree] = .some(found)
            }
            guard let found else { return nil }
            if depth == components.count - 1 { return found }
            guard found.mode.kind == .tree else { return nil }
            tree = found.id
        }
        return nil
    }
}

/// A binary max-heap.
struct PriorityQueue<Element: Comparable> {
    private var heap: [Element] = []

    var isEmpty: Bool { heap.isEmpty }
    /// The greatest element, which `pop()` would return.
    var first: Element? { heap.first }

    mutating func push(_ element: Element) {
        heap.append(element)
        var child = heap.count - 1
        while child > 0 {
            let parent = (child - 1) / 2
            guard heap[parent] < heap[child] else { break }
            heap.swapAt(parent, child)
            child = parent
        }
    }

    mutating func pop() -> Element? {
        guard !heap.isEmpty else { return nil }
        heap.swapAt(0, heap.count - 1)
        let top = heap.removeLast()
        var parent = 0
        while true {
            let left = 2 * parent + 1, right = left + 1
            var largest = parent
            if left < heap.count, heap[largest] < heap[left] { largest = left }
            if right < heap.count, heap[largest] < heap[right] { largest = right }
            guard largest != parent else { break }
            heap.swapAt(parent, largest)
            parent = largest
        }
        return top
    }
}
