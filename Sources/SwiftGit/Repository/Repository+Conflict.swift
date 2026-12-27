import Foundation

/// The three index stages and the reviewed working file. A missing side represents deletion.
public struct ConflictVersions: Sendable, Hashable {
    public let path: String
    public let base: FileVersion?
    public let ours: FileVersion?
    public let theirs: FileVersion?
    public let workingTree: FileVersion?
}

public enum ConflictResolution: Sendable {
    case ours, theirs, workingTree
}

extension Repository {
    /// Inspect a regular-file conflict. Read a side with blob(_:) using its version's ID.
    public func conflict(at path: String) throws(GitError) -> ConflictVersions? {
        try conflict(path, index: readIndex())
    }

    private func conflict(_ name: String, index: GitIndex) throws(GitError) -> ConflictVersions? {
        try Self.validate(name)
        var path = name
        let range = path.withUTF8 { index.positions(of: $0) }
        guard let first = range.first, index.stage(first) != 0 else { return nil }
        var sides = [FileVersion?](repeating: nil, count: 4)
        for i in range {
            guard index.mode(i).kind == .blob else { throw .unsupported("non-file conflict") }
            sides[Int(index.stage(i))] = index.version(i)
        }
        let config = configuration()
        guard let (directory, filter) = workingTree(config) else { throw .bareRepository }
        try validateCheckout(name, config: config, filter: filter)
        let location = try Self.physical(directory) + "/" + name
        var working: FileVersion?
        if let info = try AtomicFile.original(at: location) {
            guard FileDescriptor(opening: location, flags: O_NOFOLLOW_ANY) != nil else {
                throw .unsupported("unsafe path")
            }
            var hash = ObjectHasher(type: .blob, size: Int(info.st_size), algorithm: objectFormat)
            guard try FileSystem.read(location, noFollow: true, { hash.update($0) }) else {
                throw .staleChange(path: name)
            }
            working = FileVersion(
                mode: info.st_mode & 0o100 != 0 ? .executable : .blob, id: hash.finalize(), source: .workingTree)
        }
        return ConflictVersions(path: name, base: sides[1], ours: sides[2], theirs: sides[3], workingTree: working)
    }

    /// Stage a side and update the working file, or stage the reviewed manual result.
    /// This does not continue or finish an in-progress merge or rebase.
    public func resolveConflict(_ reviewed: ConflictVersions, using side: ConflictResolution) throws(GitError) {
        try Cancellation.check()
        guard let root = layout.workingDirectory else { throw .bareRepository }
        let git = try Self.physical(layout.gitDirectory)
        let lock = try AtomicFile(git + "/index", lock: true)
        let stamp = try AtomicFile.original(at: git + "/index")
        let index = try readIndex()
        try index.validateForRestore(algorithm: objectFormat)
        var name = reviewed.path
        guard try conflict(name, index: index) == reviewed else { throw .staleChange(path: name) }
        let range = name.withUTF8 { index.positions(of: $0) }
        var replacement: FileVersion?
        let checkout = try FileTransaction(root: Self.physical(root), git: git)
        defer { checkout.cleanUp() }
        switch side {
        case .ours: replacement = reviewed.ours
        case .theirs: replacement = reviewed.theirs
        case .workingTree:
            if let working = reviewed.workingTree {
                guard let bytes = try FileSystem.contents(of: try Self.physical(root) + "/" + name, noFollow: true),
                    ObjectHasher.id(of: .blob, content: bytes, algorithm: objectFormat) == working.id
                else { throw .staleChange(path: name) }
                let id = try writableObjects().write(bytes, as: .blob)
                replacement = FileVersion(mode: working.mode, id: id, source: .objectDatabase)
            }
        }
        if let change = FileChange(path: name, old: reviewed.workingTree, new: replacement) {
            try checkout.prepare(change, repository: self, trustMode: true)
        }
        let edit = GitIndex.Edit(path: name, positions: range, replacement: replacement)
        try index.write([edit], to: lock, algorithm: objectFormat)
        do throws(GitError) {
            try checkout.apply()
            try lock.publish(replacing: stamp)
        } catch {
            try checkout.undo()
            throw error
        }
        statCache.removeAll()
    }
}
