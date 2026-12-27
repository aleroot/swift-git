import Foundation

// Shared path, content and checkout checks for repository mutations.
extension Repository {
    // Resolve the repository boundary only. O_NOFOLLOW_ANY rejects symlinks below it.
    static func physical(_ directory: String) throws(GitError) -> String {
        guard FileSystem.status(of: directory)?.kind == .directory else {
            throw .unsupported("invalid repository directory")
        }
        guard let path = realpath(directory, nil) else { throw .io(path: directory, code: errno) }
        defer { free(path) }
        return String(cString: path)
    }

    static func validate(_ path: String) throws(GitError) {
        guard !path.utf8.contains(0),
            path.utf8.split(separator: 47, omittingEmptySubsequences: false).allSatisfy({ bytes in
                let component = String(decoding: bytes, as: UTF8.self)
                let visible = component.unicodeScalars.filter { !$0.properties.isDefaultIgnorableCodePoint }
                return !bytes.isEmpty && component != "." && component != ".." && String(visible).lowercased() != ".git"
            })
        else { throw .unsupported("unsafe working tree path") }
    }

    func checkedBlob(_ id: ObjectID, snapshot: LooseObjectStore? = nil) throws(GitError) -> [UInt8] {
        let bytes: [UInt8]
        if let stored = try snapshot?.read(id) { bytes = stored.data } else { bytes = try blob(id) }
        guard ObjectHasher.id(of: .blob, content: bytes, algorithm: objectFormat) == id else {
            throw .corrupted("blob content does not match \(id.hex)")
        }
        return bytes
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

    func writableObjects() throws(GitError) -> LooseObjectStore {
        LooseObjectStore(directory: try Self.physical(layout.commonDirectory) + "/objects", algorithm: objectFormat)
    }

    func validateCheckout(_ name: String, config: GitConfig, filter: WorkingTreeFilter) throws(GitError) {
        let attributes = filter.attributes.attributes(of: name)
        guard attributes["filter"] == nil, attributes["working-tree-encoding"] == nil,
            attributes["ident"] != .set, attributes["eol"] != .value("crlf"),
            config.bool("core", "autocrlf") != true, config.string("core", "eol")?.lowercased() != "crlf"
        else { throw .unsupported("checkout conversion for \(name)") }
    }
}
