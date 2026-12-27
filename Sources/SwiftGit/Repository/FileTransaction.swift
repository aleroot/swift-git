import Foundation

/// Keep preimages on disk until HEAD is published. Only one blob and a bounded
/// number of file descriptors are needed even for a large switch.
final class FileTransaction {
    private struct Entry {
        let path: String
        let original: stat?
        let temporary: String
        let deletion: Bool
        var installed: stat?
    }

    private let root: String
    private let staging: String
    private var entries: [Entry] = []
    private var created: [String] = []
    private var applied = 0
    private var preserve = false

    init(root: String, git: String) throws(GitError) {
        self.root = root
        staging = git + "/swiftgit-" + UUID().uuidString
        guard mkdir(staging, 0o700) == 0 else { throw .io(path: staging, code: errno) }
    }

    func prepare(
        _ change: FileChange, repository: Repository, trustMode: Bool, snapshot: LooseObjectStore? = nil
    ) throws(GitError) {
        let path = root + "/" + change.path
        try prepareParent(change.path)
        let original = try AtomicFile.original(at: path)
        if let old = change.old, let original {
            var hash = ObjectHasher(type: .blob, size: Int(original.st_size), algorithm: repository.objectFormat)
            guard !trustMode || (original.st_mode & 0o100 != 0) == (old.mode == .executable),
                try FileSystem.read(path, noFollow: true, { hash.update($0) }), hash.finalize() == old.id
            else { throw .staleChange(path: change.path) }
        } else if original != nil || change.old != nil {
            throw .staleChange(path: change.path)
        }
        let temporary: String
        if let next = change.new {
            guard let id = next.id else { throw .corrupted("missing checkout blob") }
            let bytes = try repository.checkedBlob(id, snapshot: snapshot)
            var mode = original.map { $0.st_mode & 0o777 } ?? 0o644
            if trustMode || original == nil {
                mode = next.mode == .executable ? mode | ((mode & 0o444) >> 2) : mode & ~0o111
            }
            let file = try AtomicFile(staging + "/\(entries.count)", creationMode: mode)
            try file.write(bytes.span)
            temporary = try file.takeTemporary()
        } else {
            temporary = String(entries.count)
        }
        entries.append(Entry(path: path, original: original, temporary: temporary, deletion: change.new == nil))
    }

    private func prepareParent(_ name: String) throws(GitError) {
        let path = root + "/" + name
        let parent = String(decoding: path.utf8[..<path.utf8.lastIndex(of: 47)!], as: UTF8.self)
        if !FileSystem.isDirectory(parent) {
            var directory = root
            for part in name.utf8.split(separator: 47).dropLast() {
                let name = String(decoding: part, as: UTF8.self)
                guard let fd = FileDescriptor(opening: directory, flags: O_DIRECTORY | O_NOFOLLOW_ANY) else {
                    throw .io(path: directory, code: errno)
                }
                directory += "/" + name
                if mkdirat(fd.rawValue, name, 0o755) == 0 {
                    created.append(directory)
                } else if errno != EEXIST {
                    throw .io(path: directory, code: errno)
                }
            }
        }
        guard FileDescriptor(opening: parent, flags: O_DIRECTORY | O_NOFOLLOW_ANY) != nil else {
            throw .io(path: parent, code: errno)
        }
    }

    /// The caller read the preimage after capturing its stamp. move() checks that same
    /// stamp again at publication. Patch bytes never enter the repository object store.
    func preparePatch(_ name: String, original: stat?, bytes: [UInt8]?, mode: FileMode?) throws(GitError) {
        try prepareParent(name)
        let path = root + "/" + name
        var temporary = String(entries.count)
        if let bytes {
            let permissions: mode_t = original.map { $0.st_mode & 0o777 } ?? (mode == .executable ? 0o755 : 0o644)
            let file = try AtomicFile(staging + "/" + temporary, creationMode: permissions)
            try file.write(bytes.span)
            temporary = try file.takeTemporary()
        }
        entries.append(Entry(path: path, original: original, temporary: temporary, deletion: bytes == nil))
    }

    func prepareIndex(
        _ index: GitIndex, edits: [GitIndex.Edit], path: String, original: stat?, algorithm: HashAlgorithm
    ) throws(GitError) {
        let file = try AtomicFile(
            staging + "/\(entries.count)", creationMode: original.map { $0.st_mode & 0o777 } ?? 0o644)
        try index.write(edits, to: file, algorithm: algorithm)
        let temporary = try file.takeTemporary()
        entries.append(Entry(path: path, original: original, temporary: temporary, deletion: false))
    }

    /// Stage an appended log next to the other files, so a failed publication can undo it.
    func append(_ bytes: [UInt8], to path: String) throws(GitError) {
        let original = try AtomicFile.original(at: path)
        let file = try AtomicFile(
            staging + "/\(entries.count)", creationMode: original.map { $0.st_mode & 0o777 } ?? 0o644)
        if original != nil {
            guard try FileSystem.read(path, noFollow: true, { (chunk) throws(GitError) in try file.write(chunk) })
            else {
                throw .staleChange(path: path)
            }
        }
        try file.write(bytes.span)
        let temporary = try file.takeTemporary()
        entries.append(Entry(path: path, original: original, temporary: temporary, deletion: false))
    }

    func apply() throws(GitError) {
        for i in entries.indices {
            try Cancellation.check()
            try move(i, undo: false)
            applied += 1
            if !entries[i].deletion {
                let stamp = try AtomicFile.original(at: entries[i].path)
                entries[i].installed = stamp
            }
        }
    }

    func undo() throws(GitError) {
        while applied > 0 {
            applied -= 1
            do { try move(applied, undo: true) } catch { preserve = true }
        }
        if preserve { throw .unsupported("incomplete rollback, recovery files in \(staging)") }
    }

    private func move(_ i: Int, undo: Bool) throws(GitError) {
        let entry = entries[i]
        let path = entry.path
        let parent = String(decoding: path.utf8[..<path.utf8.lastIndex(of: 47)!], as: UTF8.self)
        guard let directory = FileDescriptor(opening: parent, flags: O_DIRECTORY | O_NOFOLLOW_ANY) else {
            throw .io(path: parent, code: errno)
        }
        let name = String(decoding: path.utf8.dropFirst(parent.utf8.count + 1), as: UTF8.self)
        let temporary = staging + "/" + entry.temporary
        let fd = directory.rawValue
        // Never discard an intervening save when rolling back a failed switch.
        if undo && !entry.deletion && entry.installed == nil { throw .staleChange(path: path) }
        if let original = undo ? entry.installed : entry.original {
            var info = stat()
            guard fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0, AtomicFile.matches(info, original)
            else { throw .staleChange(path: path) }
        }
        let result: Int32
        if entry.original != nil && !entry.deletion {
            result = renameatx_np(AT_FDCWD, temporary, fd, name, UInt32(RENAME_SWAP))
        } else if entry.deletion != undo {
            result = renameatx_np(fd, name, AT_FDCWD, temporary, UInt32(RENAME_EXCL))
        } else {
            result = renameatx_np(AT_FDCWD, temporary, fd, name, UInt32(RENAME_EXCL))
        }
        guard result == 0 else { throw .io(path: path, code: errno) }
    }

    func cleanUp() {
        guard !preserve else { return }
        for entry in entries { unlink(staging + "/" + entry.temporary) }
        rmdir(staging)
        if applied == 0 {
            for directory in created.reversed() {
                let slash = directory.utf8.lastIndex(of: 47)!
                let parent = String(decoding: directory.utf8[..<slash], as: UTF8.self)
                if let fd = FileDescriptor(opening: parent, flags: O_DIRECTORY | O_NOFOLLOW_ANY) {
                    let name = String(decoding: directory.utf8.dropFirst(parent.utf8.count + 1), as: UTF8.self)
                    unlinkat(fd.rawValue, name, AT_REMOVEDIR)
                }
            }
        }
    }
}
