import Foundation

extension Repository {
    /// Create a branch without switching. Defaults to the checked-out commit.
    @discardableResult
    public func createBranch(_ name: String, from start: ObjectID? = nil) throws(GitError) -> Branch {
        try Cancellation.check()
        let ref = "refs/heads/" + name
        try Self.validateBranch(ref)
        guard !name.hasPrefix("-"), name != "HEAD" else { throw .invalidRevision(name) }
        let currentTip = try head().commitID
        guard let tip = start ?? currentTip else { throw .referenceNotFound("HEAD") }
        _ = try objects.node(tip)
        let common = try Self.physical(layout.commonDirectory)
        let path = common + "/" + ref
        for slash in name.utf8.indices where name.utf8[slash] == 47 {
            let prefix = "refs/heads/" + String(decoding: name.utf8[..<slash], as: UTF8.self)
            guard try references.reference(named: prefix) == nil else { throw .unsupported("branch prefix in use") }
        }
        try Self.ensureDirectory(FileSystem.parent(of: path), below: common)
        let lock = try AtomicFile(path, lock: true, creationMode: 0o644)
        guard try references.reference(named: ref) == nil,
            try references.references(withPrefix: ref + "/").isEmpty
        else {
            throw .unsupported("branch already exists or contains other branches: \(name)")
        }
        let bytes = Array((tip.hex + "\n").utf8)
        try lock.write(bytes.span)
        let current = try references.reference(named: "HEAD")?.target == .symbolic(ref)
        try lock.publish(replacing: nil, synchronize: true)
        return Branch(name: name, referenceName: ref, kind: .local, tip: tip, isCurrent: current, upstream: nil)
    }

    /// Create only real directories beneath the resolved repository boundary.
    static func ensureDirectory(_ path: String, below root: String) throws(GitError) {
        if path == root { return }
        guard path.utf8.starts(with: (root + "/").utf8) else { throw .unsupported("invalid directory") }
        var parent = root
        for component in path.utf8.dropFirst(root.utf8.count + 1).split(separator: 47) {
            let name = String(decoding: component, as: UTF8.self)
            try validate(name)
            guard let fd = FileDescriptor(opening: parent, flags: O_DIRECTORY | O_NOFOLLOW_ANY) else {
                throw .io(path: parent, code: errno)
            }
            parent += "/" + name
            if mkdirat(fd.rawValue, name, 0o755) != 0 && errno != EEXIST { throw .io(path: parent, code: errno) }
            guard FileSystem.status(of: parent)?.kind == .directory else {
                throw .unsupported("invalid directory: \(parent)")
            }
        }
    }
}
