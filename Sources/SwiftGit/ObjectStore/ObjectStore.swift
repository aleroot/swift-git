/// Read access to a collection of git objects.
///
/// Storage back ends (loose files, packs, and whatever comes later) conform to
/// this; everything above depends only on the protocol.
protocol ObjectStore: Sendable {
    /// The object named `id`, or `nil` when this store does not have it.
    func read(_ id: ObjectID) throws(GitError) -> RawObject?
    /// Like `read`, for one of many objects that are not likely to be asked for again: stores do
    /// not trade what they remember for it.
    func readOnce(_ id: ObjectID) throws(GitError) -> RawObject?
    /// Type and size of the object named `id`, or `nil` when this store does not have it.
    /// Stores answer this without reading the content where their format allows.
    func header(_ id: ObjectID) throws(GitError) -> ObjectHeader?
    /// Every stored ID that starts with `prefix`.
    func ids(matching prefix: ObjectIDPrefix) throws(GitError) -> [ObjectID]
    /// The part of a commit that walking history needs. Stores may remember it.
    /// - Parameter visited: how many commits the walk has met so far. A store may read about as
    ///   many ahead of a long walk, which is likely to ask for them next.
    func node(_ id: ObjectID, visited: Int) throws(GitError) -> CommitNode
}

extension ObjectStore {
    func readOnce(_ id: ObjectID) throws(GitError) -> RawObject? { try read(id) }

    func header(_ id: ObjectID) throws(GitError) -> ObjectHeader? {
        guard let object = try read(id) else { return nil }
        return ObjectHeader(type: object.type, size: object.data.count)
    }

    func node(_ id: ObjectID, visited: Int) throws(GitError) -> CommitNode {
        try CommitNode(id: id, data: object(id, as: .commit).data)
    }

    /// The part of a single commit that walking history needs.
    func node(_ id: ObjectID) throws(GitError) -> CommitNode {
        try node(id, visited: 0)
    }

    /// The object named `id`; throws when it is missing.
    func object(_ id: ObjectID) throws(GitError) -> RawObject {
        guard let object = try read(id) else { throw GitError.objectNotFound(id.hex) }
        return object
    }

    /// The object named `id`, checked to be of type `type`.
    /// - Parameter once: see `readOnce`.
    func object(_ id: ObjectID, as type: ObjectType, once: Bool = false) throws(GitError) -> RawObject {
        guard let object = try once ? readOnce(id) : read(id) else { throw GitError.objectNotFound(id.hex) }
        guard object.type == type else {
            throw GitError.unexpectedObjectType(id: id, expected: type, actual: object.type)
        }
        return object
    }

    func commit(_ id: ObjectID) throws(GitError) -> Commit {
        try Commit(id: id, data: object(id, as: .commit).data)
    }

    func tree(_ id: ObjectID) throws(GitError) -> Tree {
        try Tree(id: id, data: object(id, as: .tree).data)
    }

    func tag(_ id: ObjectID) throws(GitError) -> Tag {
        try Tag(id: id, data: object(id, as: .tag).data)
    }

    /// Follows tags (and, for `.tree`, commits) until an object of `type` is reached.
    func peel(_ id: ObjectID, to type: ObjectType) throws(GitError) -> ObjectID {
        var current = id
        for _ in 0..<32 {
            let object = try object(current)
            if object.type == type { return current }
            switch object.type {
            case .tag:
                current = try Tag(id: current, data: object.data).targetID
            case .commit where type == .tree:
                current = try Commit(id: current, data: object.data).treeID
            default:
                throw GitError.unexpectedObjectType(id: current, expected: type, actual: object.type)
            }
        }
        throw GitError.corrupted("tag chain too deep at \(id)")
    }

    /// Resolves an abbreviation to the single object it names.
    func resolve(_ prefix: ObjectIDPrefix) throws(GitError) -> ObjectID {
        let matches = Set(try ids(matching: prefix))
        guard let first = matches.first else { throw GitError.objectNotFound(prefix.hex) }
        guard matches.count == 1 else { throw GitError.ambiguousObjectID(prefix.hex) }
        return first
    }
}
