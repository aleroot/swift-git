import Foundation

/// A sibling temporary file. The directory descriptor pins the destination through the rename.
struct AtomicFile: ~Copyable {
    private let directory: FileDescriptor
    private let temporary: String
    private let name: String
    private let path: String
    private let inode: ino_t
    private var descriptor: Int32
    private var published = false

    init(_ path: String, lock: Bool = false, creationMode: mode_t = 0o600) throws(GitError) {
        guard let slash = path.utf8.lastIndex(of: 47) else { throw .unsupported("missing parent directory") }
        let parent = String(decoding: path.utf8[..<slash], as: UTF8.self)
        guard let directory = FileDescriptor(opening: parent, flags: O_DIRECTORY | O_NOFOLLOW_ANY) else {
            throw .io(path: parent, code: errno)
        }
        let name = String(decoding: path.utf8[path.utf8.index(after: slash)...], as: UTF8.self)
        let temporary = lock ? name + ".lock" : ".swiftgit-" + UUID().uuidString
        let fd = openat(directory.rawValue, temporary, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC, creationMode)
        guard fd >= 0 else { throw .io(path: FileSystem.join(parent, temporary), code: errno) }
        var info = stat()
        guard fstat(fd, &info) == 0 else {
            let code = errno
            close(fd)
            unlinkat(directory.rawValue, temporary, 0)
            throw .io(path: path, code: code)
        }
        inode = info.st_ino
        self.directory = directory
        self.descriptor = fd
        self.name = name
        self.path = path
        self.temporary = temporary
    }

    deinit {
        if descriptor >= 0 { close(descriptor) }
        if !published && ownsTemporary { unlinkat(directory.rawValue, temporary, 0) }
    }

    // An external recovery tool can remove a stale lock and another writer can take its name.
    private var ownsTemporary: Bool {
        var info = stat()
        return fstatat(directory.rawValue, temporary, &info, AT_SYMLINK_NOFOLLOW) == 0 && info.st_ino == inode
    }

    func validate(replacing original: stat?) throws(GitError) {
        guard ownsTemporary else { throw .staleChange(path: path) }
        if let original {
            var current = stat()
            guard fstatat(directory.rawValue, name, &current, AT_SYMLINK_NOFOLLOW) == 0,
                Self.matches(current, original)
            else { throw .staleChange(path: path) }
        }
    }

    /// Remove a validated reference relative to its locked directory. The caller
    /// keeps the lock through any remaining cleanup.
    func removeOriginal() throws(GitError) {
        guard unlinkat(directory.rawValue, name, 0) == 0 else { throw .io(path: path, code: errno) }
    }

    func write(_ bytes: Span<UInt8>) throws(GitError) {
        try bytes.withUnsafeBytes { (buffer) throws(GitError) in
            guard let base = buffer.baseAddress else { return }
            var offset = 0
            while offset < buffer.count {
                try Cancellation.check()
                let n = Darwin.write(descriptor, base + offset, min(1 << 20, buffer.count - offset))
                if n < 0 && errno == EINTR { continue }
                guard n > 0 else { throw .io(path: path, code: n == 0 ? EIO : errno) }
                offset += n
            }
        }
    }

    private mutating func finish() throws(GitError) {
        let result = close(descriptor)
        descriptor = -1
        guard result == 0 else { throw .io(path: path, code: errno) }
        try Cancellation.check()
    }

    /// Hand the closed file to a multi-file checkout in its private staging directory.
    /// The caller takes responsibility for moving or removing the returned sibling name.
    consuming func takeTemporary() throws(GitError) -> String {
        try finish()
        try validate(replacing: nil)
        published = true
        return temporary
    }

    /// The last cancellation point precedes the rename. Once visible, the write succeeded.
    consuming func publish(replacing original: stat?, mode: mode_t? = nil, synchronize: Bool = false) throws(GitError) {
        // Keep the process creation mask on new files. Replacements retain the prior permissions.
        if let original, fchmod(descriptor, (mode ?? original.st_mode) & 0o777) != 0 {
            throw .io(path: path, code: errno)
        }
        if synchronize && fsync(descriptor) != 0 { throw .io(path: path, code: errno) }
        try finish()
        try validate(replacing: original)
        let flags = original == nil ? UInt32(RENAME_EXCL) : 0
        guard renameatx_np(directory.rawValue, temporary, directory.rawValue, name, flags) == 0 else {
            throw .io(path: path, code: errno)
        }
        published = true
    }

    static func matches(_ current: stat, _ original: stat) -> Bool {
        current.st_ino == original.st_ino && current.st_dev == original.st_dev && current.st_size == original.st_size
            && current.st_ctimespec.tv_sec == original.st_ctimespec.tv_sec
            && current.st_ctimespec.tv_nsec == original.st_ctimespec.tv_nsec
            && current.st_mtimespec.tv_sec == original.st_mtimespec.tv_sec
            && current.st_mtimespec.tv_nsec == original.st_mtimespec.tv_nsec
    }

    static func original(at path: String) throws(GitError) -> stat? {
        var info = stat()
        guard lstat(path, &info) == 0 else {
            if errno == ENOENT { return nil }
            throw .io(path: path, code: errno)
        }
        guard info.st_mode & S_IFMT == S_IFREG else { throw .unsupported("non-regular file: \(path)") }
        return info
    }
}
