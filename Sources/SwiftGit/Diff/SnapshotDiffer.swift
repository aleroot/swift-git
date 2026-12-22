import Foundation

extension FileChange {
    /// The change between two versions of the file at `path`, or `nil` when they are identical.
    init?(path: String, old: FileVersion?, new: FileVersion?) {
        switch (old, new) {
        case (nil, nil):
            return nil
        case (nil, .some):
            self.init(kind: .added, path: path, old: nil, new: new)
        case (.some, nil):
            self.init(kind: .deleted, path: path, old: old, new: nil)
        case (let old?, let new?):
            if old.isIdentical(to: new) { return nil }
            self.init(kind: old.mode.kind == new.mode.kind ? .modified : .typeChanged, path: path, old: old, new: new)
        }
    }
}

/// Compares snapshots of the repository: trees of the object database with each other and
/// with the index.
///
/// Both kinds of snapshot keep their entries sorted the same way, so two of them are compared
/// by walking them side by side. Trees are read in place, subtrees with equal IDs are skipped
/// without being read, and so are directories of the index whose cache tree names the very
/// tree they are compared with: the cost follows what changed, not the size of the repository.
/// Changes come out sorted by path.
struct SnapshotDiffer {
    let objects: any ObjectStore
    let hashLength: Int

    init(objects: any ObjectStore, algorithm: HashAlgorithm) {
        self.objects = objects
        hashLength = algorithm.byteCount
    }

    /// Changes between two trees (`nil` is the empty tree).
    func changes(from old: ObjectID?, to new: ObjectID?) throws(GitError) -> [FileChange] {
        var changes: [FileChange] = []
        var path: [UInt8] = []
        try compare(old, new, &path, into: &changes)
        return changes
    }

    /// What is staged: changes from a tree (`nil` is the empty tree) to the index. Paths in
    /// conflict are left out, and paths added with `git add -N` count as not staged.
    func changes(from tree: ObjectID?, to index: GitIndex) throws(GitError) -> [FileChange] {
        var changes: [FileChange] = []
        var path: [UInt8] = []
        try compare(tree, index, 0..<index.count, node: index.cacheTreeRoot, &path, into: &changes)
        return changes
    }

    /// The entry at a slash-separated path below `tree`.
    func entry(at path: String, in tree: ObjectID) throws(GitError) -> TreeEntry? {
        var current = tree
        var found: TreeEntry?
        for component in path.split(separator: "/") {
            if let found, found.mode.kind != .tree { return nil }
            let data = try objects.object(current, as: .tree).data
            let name = String(component)
            guard let entry = name.withSpan({ TreeCursor.entry(named: $0, in: data, hashLength: hashLength) }) else {
                return nil
            }
            found = TreeEntry(mode: entry.mode, name: name, id: entry.id)
            current = entry.id
        }
        return found
    }

    // MARK: Tree against tree

    private func compare(
        _ old: ObjectID?, _ new: ObjectID?, _ path: inout [UInt8], into changes: inout [FileChange]
    ) throws(GitError) {
        guard old != new else { return }
        try Cancellation.check()
        let oldData = try old.map { (id) throws(GitError) in try objects.object(id, as: .tree).data } ?? []
        let newData = try new.map { (id) throws(GitError) in try objects.object(id, as: .tree).data } ?? []

        try oldData.withUnsafeBufferPointer { (oldBytes) throws(GitError) in
            try newData.withUnsafeBufferPointer { (newBytes) throws(GitError) in
                var oldCursor = TreeCursor(oldBytes, hashLength: hashLength)
                var newCursor = TreeCursor(newBytes, hashLength: hashLength)
                var oldEntry = oldCursor.next()
                var newEntry = newCursor.next()
                while oldEntry != nil || newEntry != nil {
                    let order = Self.order(oldEntry.map { ($0.name, $0.isTree) }, newEntry.map { ($0.name, $0.isTree) })
                    if order < 0, let entry = oldEntry {
                        try list(entry, &path, isOld: true, into: &changes)
                        oldEntry = oldCursor.next()
                    } else if order > 0, let entry = newEntry {
                        try list(entry, &path, isOld: false, into: &changes)
                        newEntry = newCursor.next()
                    } else if let before = oldEntry, let after = newEntry {
                        if before.id != after.id || before.mode != after.mode {
                            if before.isTree {
                                try descend(into: before.name, &path) { (path) throws(GitError) in
                                    try compare(before.id, after.id, &path, into: &changes)
                                }
                            } else if let change = FileChange(
                                path: Self.string(path, before.name), old: Self.version(of: before),
                                new: Self.version(of: after)
                            ) {
                                changes.append(change)
                            }
                        }
                        oldEntry = oldCursor.next()
                        newEntry = newCursor.next()
                    }
                }
                guard !oldCursor.isMalformed, !newCursor.isMalformed else { throw GitError.corrupted("malformed tree") }
            }
        }
    }

    /// Reports `entry`, or every file below it, as deleted (`isOld`) or added.
    private func list(
        _ entry: RawTreeEntry, _ path: inout [UInt8], isOld: Bool, into changes: inout [FileChange]
    ) throws(GitError) {
        guard entry.isTree else {
            let version = Self.version(of: entry)
            changes.append(
                FileChange(
                    kind: isOld ? .deleted : .added, path: Self.string(path, entry.name), old: isOld ? version : nil,
                    new: isOld ? nil : version
                ))
            return
        }
        try Cancellation.check()
        let data = try objects.object(entry.id, as: .tree).data
        try descend(into: entry.name, &path) { (path) throws(GitError) in
            try data.withUnsafeBufferPointer { (bytes) throws(GitError) in
                var cursor = TreeCursor(bytes, hashLength: hashLength)
                while let child = cursor.next() { try list(child, &path, isOld: isOld, into: &changes) }
                guard !cursor.isMalformed else { throw GitError.corrupted("malformed tree \(entry.id)") }
            }
        }
    }

    // MARK: Tree against index

    private func compare(
        _ tree: ObjectID?, _ index: GitIndex, _ entries: Range<Int>, node: Int?, _ path: inout [UInt8],
        into changes: inout [FileChange]
    ) throws(GitError) {
        // The index already knows which tree this directory amounts to.
        if let tree, index.cacheTreeID(of: node, entryCount: entries.count) == tree { return }
        try Cancellation.check()
        let data = try tree.map { (id) throws(GitError) in try objects.object(id, as: .tree).data } ?? []
        let prefixLength = path.count

        try data.withUnsafeBufferPointer { (bytes) throws(GitError) in
            var cursor = TreeCursor(bytes, hashLength: hashLength)
            var children = index.children(of: entries, prefixLength: prefixLength)
            var entry = cursor.next()
            var child = children.next()
            while entry != nil || child != nil {
                let order = Self.order(entry.map { ($0.name, $0.isTree) }, child.map { ($0.name, $0.isDirectory) })
                if order < 0, let removed = entry {
                    try list(removed, &path, isOld: true, into: &changes)
                    entry = cursor.next()
                } else if order > 0, let added = child {
                    stage(nil, index, added, into: &changes)
                    child = children.next()
                } else if let before = entry, let after = child {
                    if before.isTree {
                        try descend(into: before.name, &path) { (path) throws(GitError) in
                            try compare(
                                before.id, index, after.range, node: index.cacheTreeNode(named: before.name, in: node),
                                &path, into: &changes
                            )
                        }
                    } else {
                        stage(before, index, after, into: &changes)
                    }
                    entry = cursor.next()
                    child = children.next()
                }
            }
            guard !cursor.isMalformed else { throw GitError.corrupted("malformed tree") }
        }
    }

    /// Reports what the index has at `child` against the file the tree has there, if any.
    private func stage(
        _ before: RawTreeEntry?, _ index: GitIndex, _ child: GitIndex.Child, into changes: inout [FileChange]
    ) {
        var start = child.range.lowerBound
        while start < child.range.upperBound {
            // One path at a time: a directory is a run of paths, a path a run of stages.
            let end = index.endOfPath(at: start, limit: child.range.upperBound)
            defer { start = end }
            guard index.stage(start) == 0 else { continue }
            let staged = index.stagedPosition(in: start..<end).map(index.version)
            if let change = FileChange(path: index.pathString(start), old: before.map(Self.version(of:)), new: staged) {
                changes.append(change)
            }
        }
    }

    // MARK: Order and paths

    /// How two entries of one directory sort: by name, a directory as if its name ended in a
    /// slash. `nil` is the end of a listing and sorts last; 0 means the same name and kind.
    private static func order(
        _ lhs: (name: UnsafeBufferPointer<UInt8>, isDirectory: Bool)?,
        _ rhs: (name: UnsafeBufferPointer<UInt8>, isDirectory: Bool)?
    ) -> Int {
        guard let lhs else { return rhs == nil ? 0 : 1 }
        guard let rhs else { return -1 }
        let common = min(lhs.name.count, rhs.name.count)
        let difference = memcmp(lhs.name.baseAddress, rhs.name.baseAddress, common)
        if difference != 0 { return Int(difference) }
        let left = lhs.name.count > common ? lhs.name[common] : (lhs.isDirectory ? 0x2F : 0)
        let right = rhs.name.count > common ? rhs.name[common] : (rhs.isDirectory ? 0x2F : 0)
        return Int(left) - Int(right)
    }

    /// Runs `body` with `name/` appended to `path`.
    private func descend(
        into name: UnsafeBufferPointer<UInt8>, _ path: inout [UInt8], _ body: (inout [UInt8]) throws(GitError) -> Void
    ) throws(GitError) {
        try StackGuard.check()
        let length = path.count
        path.append(contentsOf: name)
        path.append(0x2F)
        defer { path.removeSubrange(length...) }
        try body(&path)
    }

    private static func string(_ path: [UInt8], _ name: UnsafeBufferPointer<UInt8>) -> String {
        String(unsafeUninitializedCapacity: path.count + name.count) { buffer in
            let end = buffer.initialize(fromContentsOf: path)
            return buffer[end...].initialize(fromContentsOf: name)
        }
    }

    private static func version(of entry: RawTreeEntry) -> FileVersion {
        FileVersion(mode: entry.mode, id: entry.id, source: .objectDatabase)
    }
}
