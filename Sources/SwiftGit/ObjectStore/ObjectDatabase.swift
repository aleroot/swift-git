import Synchronization

/// The repository's complete object storage: loose objects and packs of the
/// main object directory plus any alternates, behind one `ObjectStore`.
final class ObjectDatabase: ObjectStore {
    let algorithm: HashAlgorithm
    private let looseStores: [LooseObjectStore]
    private let packDirectories: [String]

    private struct Packs: Sendable {
        var files: [PackFile] = []
        /// Modification stamp of each pack directory when it was last listed.
        var stamps: [String: Int64] = [:]
    }

    private let packs = Mutex(Packs())
    private let refreshing = Mutex(())
    /// Objects read recently. Independent of the pack list, so readers of cached objects never
    /// wait behind a directory listing.
    private let cache = BoundedCache<ObjectID, RawObject>(limit: 16 << 20)
    /// The graph of the commits that history walks have visited. Commits never change, so
    /// asking again how two branches relate costs no object reads; when full it starts over.
    private let history = Mutex(History())

    private struct History: Sendable {
        var nodes: [ObjectID: CommitNode] = [:]
        /// The blocks of each pack that were read ahead into `nodes`.
        var blocks: [String: Set<Int>] = [:]
        private static let capacity = 1 << 17

        mutating func makeRoom(for count: Int) {
            guard nodes.count + count > Self.capacity else { return }
            nodes.removeAll(keepingCapacity: true)
            blocks = [:]
        }
    }
    /// The commit-graph of each object directory that has one.
    private let graphs = Mutex<[CommitGraphFile]>([])
    private let objectDirectories: [String]
    /// The pack that answered the last read. Objects that are read together were usually
    /// packed together, so it is asked first.
    private let lastPack = Atomic<Int>(0)

    /// - Parameter directory: the `objects` directory of the repository.
    init(directory: String, algorithm: HashAlgorithm) {
        self.algorithm = algorithm
        let directories = Self.withAlternates(directory)
        looseStores = directories.map { LooseObjectStore(directory: $0, algorithm: algorithm) }
        packDirectories = directories.map { FileSystem.join($0, "pack") }
        objectDirectories = directories
        refreshPacks()
    }

    func read(_ id: ObjectID) throws(GitError) -> RawObject? {
        if let cached = cache[id] { return cached }

        // A damaged copy is not the end: like git, the object is looked for in the other packs
        // and among the loose objects, and the damage only reported when no copy is readable.
        var damage: GitError?
        var found: RawObject?
        do { found = try readFromPacks(id) } catch { damage = error }
        if found == nil {
            for store in looseStores {
                do { found = try store.read(id) } catch { damage = damage ?? error }
                if found != nil { break }
            }
        }
        // git may have repacked since the packs were listed: look again once. Also when the list
        // is current by now: another thread may have refreshed it after this one had looked.
        if found == nil {
            refreshPacks()
            found = try readFromPacks(id)
        }
        if let found {
            cache.insert(found, for: id, cost: found.data.count + 64)
        } else if let damage {
            throw damage
        }
        return found
    }

    func readOnce(_ id: ObjectID) throws(GitError) -> RawObject? {
        // Only packs hold enough objects for the cache to get in the way. Loose objects are slow
        // to open, so they are kept.
        if let found = try? readFromPacks(id) { return found }
        return try read(id)
    }

    func node(_ id: ObjectID, visited: Int) throws(GitError) -> CommitNode {
        if let known = history.withLock({ $0.nodes[id] }) { return known }
        // A commit-graph answers from its table; only commits newer than it are parsed.
        for graph in graphs.withLock({ $0 }) {
            if let node = graph.node(id) { return node }
        }
        if visited >= Self.longWalk, let node = try readAhead(from: id, visited: visited) { return node }
        let node = try parseNode(id, isWalkLong: visited >= Self.longWalk)
        history.withLock { history in
            history.makeRoom(for: 1)
            history.nodes[id] = node
        }
        return node
    }

    /// How many commits a walk visits before others are read ahead for it. Most walks end sooner.
    private static let longWalk = 512
    /// The most commits read ahead at once.
    private static let maximumReadAhead = 4096

    /// Decodes the commit `id` and many of those stored after it on several cores.
    ///
    /// A walk alone cannot be spread over cores: which commit comes next is only known once
    /// this one is read. But git packs commits next to each other, newest first, so what is
    /// stored after a commit is mostly what the walk will ask for. No block is read twice, and
    /// none before the walk is as long as all that was read ahead: what turns out not to be needed
    /// stays in proportion to what is.
    /// Returns `nil` when `id` is not to be read this way.
    private func readAhead(from id: ObjectID, visited: Int) throws(GitError) -> CommitNode? {
        for pack in packs.withLock({ $0.files }) {
            let done = history.withLock { $0.blocks[pack.path] ?? [] }
            guard done.count * PackFile.blockLength < visited, let first = pack.block(of: id) else { continue }
            let last = first + min(2 * visited, Self.maximumReadAhead) / PackFile.blockLength
            let blocks = (first..<last).filter { !done.contains($0) }
            let read = try Parallel.map(blocks.count) { pack.nodes(inBlock: blocks[$0], externalBases: self) }
            return history.withLock { history in
                history.makeRoom(for: blocks.count * PackFile.blockLength)
                history.blocks[pack.path, default: []].formUnion(blocks)
                for (id, node) in read.joined() { history.nodes[id] = node }
                return history.nodes[id]
            }
        }
        return nil
    }

    /// Reads the commit `id` for a walk. A long one gets by with the start of most commits and
    /// does not keep them; the commits of a short one are often asked for in full right after.
    private func parseNode(_ id: ObjectID, isWalkLong: Bool) throws(GitError) -> CommitNode {
        if isWalkLong {
            for pack in packs.withLock({ $0.files }) {
                // A damaged copy is left to `read`, which looks for another one.
                if let node = try? pack.node(id, externalBases: self) { return node }
            }
        }
        return try CommitNode(id: id, data: object(id, as: .commit).data)
    }

    func header(_ id: ObjectID) throws(GitError) -> ObjectHeader? {
        if let cached = cache[id] { return ObjectHeader(type: cached.type, size: cached.data.count) }

        // As in `read`, damage only counts when no other copy is readable: the last look reports it.
        var found = try? headerFromPacks(id)
        if found == nil {
            for store in looseStores {
                found = try store.header(id)
                if found != nil { break }
            }
        }
        if found == nil {
            refreshPacks()
            found = try headerFromPacks(id)
        }
        return found
    }

    func ids(matching prefix: ObjectIDPrefix) throws(GitError) -> [ObjectID] {
        try prefixLookup().ids(matching: prefix)
    }

    /// One pack listing for all the abbreviated IDs in one diff. Workers can search
    /// immutable pack indexes without serialising on the directory refresh lock.
    func prefixLookup() -> PrefixLookup {
        refreshPacks()
        return PrefixLookup(packs: packs.withLock { $0.files }, looseStores: looseStores)
    }

    struct PrefixLookup: Sendable {
        let packs: [PackFile]
        let looseStores: [LooseObjectStore]

        func ids(matching prefix: ObjectIDPrefix) throws(GitError) -> [ObjectID] {
            var matches: [ObjectID] = []
            for pack in packs { matches += pack.ids(matching: prefix) }
            for store in looseStores { matches += try store.ids(matching: prefix) }
            return matches
        }
    }

    /// Releases every cached object and delta base. What is mapped stays mapped: those pages
    /// belong to the file cache and the system reclaims them by itself.
    func purge() {
        cache.removeAll()
        history.withLock { $0 = History() }
        for pack in packs.withLock({ $0.files }) { pack.purge() }
    }

    private func readFromPacks(_ id: ObjectID) throws(GitError) -> RawObject? {
        let files = packs.withLock { $0.files }
        guard !files.isEmpty else { return nil }
        let first = min(lastPack.load(ordering: .relaxed), files.count - 1)
        var damage: GitError?
        do {
            if let object = try files[first].read(id, externalBases: self) { return object }
        } catch {
            damage = error
        }
        for (position, pack) in files.enumerated() where position != first {
            do {
                if let object = try pack.read(id, externalBases: self) {
                    lastPack.store(position, ordering: .relaxed)
                    return object
                }
            } catch {
                damage = damage ?? error
            }
        }
        if let damage { throw damage }
        return nil
    }

    private func headerFromPacks(_ id: ObjectID) throws(GitError) -> ObjectHeader? {
        var damage: GitError?
        for pack in packs.withLock({ $0.files }) {
            do {
                if let header = try pack.header(id, externalBases: self) { return header }
            } catch {
                damage = damage ?? error
            }
        }
        if let damage { throw damage }
        return nil
    }

    /// Re-lists the pack directories that changed. One thread at a time, so that whoever
    /// returns from here sees a list at least as recent as its call.
    private func refreshPacks() {
        refreshing.withLock { _ in relistPacks() }
    }

    private func relistPacks() {
        var changed = false
        for directory in packDirectories {
            let stamp = FileSystem.status(of: directory)?.modificationStamp ?? -1
            guard packs.withLock({ $0.stamps[directory] }) != stamp else { continue }

            let known = packs.withLock { $0.files }
            var current: [PackFile] = []
            for entry in FileSystem.entries(of: directory) where entry.name.hasSuffix(".idx") {
                let indexPath = FileSystem.join(directory, entry.name)
                let packPath = String(indexPath.dropLast(4)) + ".pack"
                if let existing = known.first(where: { $0.path == packPath }) {
                    current.append(existing)
                } else if let pack = try? PackFile(indexPath: indexPath, hashLength: algorithm.byteCount) {
                    // An index whose pack is still being written is picked up on a later refresh.
                    current.append(pack)
                }
            }
            packs.withLock { packs in
                packs.files.removeAll { FileSystem.parent(of: $0.path) == directory }
                packs.files += current
                packs.stamps[directory] = stamp
            }
            changed = true
        }
        // Whatever repacks also rewrites the commit-graph.
        if changed {
            let current = objectDirectories.compactMap {
                CommitGraphFile(objectDirectory: $0, hashLength: algorithm.byteCount)
            }
            graphs.withLock { $0 = current }
        }
    }

    /// `directory` followed by every object directory reachable through `info/alternates`.
    private static func withAlternates(_ directory: String) -> [String] {
        var directories = [directory]
        var next = 0
        while next < directories.count, directories.count < 16 {
            let current = directories[next]
            next += 1
            guard let listing = FileSystem.text(of: FileSystem.join(current, "info/alternates")) else { continue }
            for line in listing.split(whereSeparator: \.isNewline) where !line.hasPrefix("#") {
                let alternate = FileSystem.absolute(String(line), relativeTo: current)
                if !directories.contains(alternate) { directories.append(alternate) }
            }
        }
        return directories
    }
}
