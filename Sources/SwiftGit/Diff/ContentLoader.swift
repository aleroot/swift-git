/// Reads the content behind a `FileVersion`, wherever it lives, in the form
/// git compares it in.
struct ContentLoader: Sendable {
    let objects: any ObjectStore
    var snapshot: LooseObjectStore? = nil
    /// Root of the checked-out files and how they convert to blobs; `nil` for a bare repository.
    var workingTree: (root: String, filter: WorkingTreeFilter)?
    /// The blob the index has for a path, if any.
    var indexedID: @Sendable (String) -> ObjectID? = { _ in nil }
    /// Diff drivers configured with `diff.<driver>.binary`: paths given `diff=<driver>` are binary.
    var binaryDrivers: Set<String> = []

    func bytes(of version: FileVersion?, at path: String) throws(GitError) -> [UInt8] {
        guard let version else { return [] }
        if version.mode.kind == .gitlink {
            // Submodules are shown the way git shows them: by the commit they point at.
            return Array("Subproject commit \(version.id?.hex ?? "unknown")\(version.isDirty ? "-dirty" : "")\n".utf8)
        }
        switch version.source {
        case .objectDatabase:
            guard let id = version.id else { return [] }
            if let stored = try snapshot?.read(id) { return stored.data }
            return try objects.object(id, as: .blob).data
        case .workingTree:
            guard let workingTree else { throw GitError.bareRepository }
            let location = FileSystem.join(workingTree.root, path)
            if version.mode.kind == .symlink { return try FileSystem.symlinkContent(of: location) ?? [] }
            return try workingTree.filter.content(ofFileAt: location, path: path) { indexedID(path) } ?? []
        }
    }

    /// How long the content of `version` is at most, found without loading it.
    func size(of version: FileVersion?, at path: String) throws(GitError) -> Int {
        guard let version, version.mode.kind == .blob else { return 0 }
        switch version.source {
        case .objectDatabase:
            guard let id = version.id else { return 0 }
            if let stored = try snapshot?.header(id) { return stored.size }
            guard let header = try objects.header(id) else { throw GitError.objectNotFound(id.hex) }
            return header.size
        case .workingTree:
            guard let workingTree else { throw GitError.bareRepository }
            return workingTree.filter.contentSize(ofFileAt: FileSystem.join(workingTree.root, path), path: path)
        }
    }

    /// The `diff` attribute of a path: `true` forces a text diff, `false` forbids one.
    func isDiffable(_ path: String) -> Bool? {
        switch workingTree?.filter.attributes.attributes(of: path)["diff"] {
        case .set: true
        case .unset: false
        case .value(let driver) where binaryDrivers.contains(driver): false
        default: nil
        }
    }
}
