import Foundation

/// Thin, allocation-light wrappers over the POSIX calls the library needs.
/// Everything here is read-only.
enum FileSystem {
    enum Kind: Sendable {
        case file, directory, symlink, other
    }

    /// What `lstat` reports that git cares about.
    struct Status: Sendable {
        let kind: Kind
        let isExecutable: Bool
        let size: Int64
        let modificationSeconds: Int64
        let modificationNanoseconds: Int64
        /// When the inode last changed: content, permissions, name or link count.
        let changeSeconds: Int64
        let changeNanoseconds: Int64
        let inode: UInt64
    }

    struct Entry: Sendable {
        let name: String
        let kind: Kind
    }

    /// `lstat`: describes the path itself, never following a final symlink.
    static func status(of path: String) -> Status? {
        var info = stat()
        guard lstat(path, &info) == 0 else { return nil }
        return Status(info)
    }

    static func status(ofCString path: UnsafePointer<CChar>) -> Status? {
        var info = stat()
        guard lstat(path, &info) == 0 else { return nil }
        return Status(info)
    }

    static func isDirectory(_ path: String) -> Bool {
        var info = stat()
        return stat(path, &info) == 0 && kind(ofMode: info.st_mode) == .directory
    }

    static func isFile(_ path: String) -> Bool {
        var info = stat()
        return stat(path, &info) == 0 && kind(ofMode: info.st_mode) == .file
    }

    /// File contents, or `nil` when the path does not name a readable regular file.
    /// - Parameter limit: read no more than this many bytes from the start of the file.
    static func contents(of path: String, limit: Int = .max, noFollow: Bool = false) throws(GitError) -> [UInt8]? {
        guard let file = try RegularFile(path, noFollow: noFollow) else { return nil }
        return try [UInt8](capacity: min(file.size, limit)) { (buffer) throws(GitError) in try file.read(into: buffer) }
    }

    /// Passes a file to `body` piece by piece, so that a file of any size can be
    /// digested in constant memory. Returns `false` when the path does not name
    /// a readable regular file.
    static func read(
        _ path: String, noFollow: Bool = false, _ body: (Span<UInt8>) throws(GitError) -> Void
    ) throws(GitError) -> Bool {
        guard let file = try RegularFile(path, noFollow: noFollow) else { return false }
        let chunk = UnsafeMutableRawBufferPointer.allocate(byteCount: max(1, min(file.size, 1 << 18)), alignment: 1)
        defer { chunk.deallocate() }
        while true {
            // A large file takes a while: stop between pieces when the work is cancelled.
            try Cancellation.check()
            let count = try file.read(into: chunk)
            if count == 0 { return true }
            try body(chunk.bindMemory(to: UInt8.self).extracting(..<count).span)
        }
    }

    /// A regular file opened for reading.
    private struct RegularFile: ~Copyable {
        private let descriptor: FileDescriptor
        private let path: String
        let size: Int

        /// `nil` when `path` does not name a regular file.
        init?(_ path: String, noFollow: Bool) throws(GitError) {
            guard let descriptor = FileDescriptor(opening: path, flags: noFollow ? O_NOFOLLOW_ANY | O_NONBLOCK : 0)
            else {
                if errno == ENOENT || errno == ENOTDIR { return nil }
                throw GitError.io(path: path, code: errno)
            }
            guard let info = descriptor.status() else { throw GitError.io(path: path, code: errno) }
            guard kind(ofMode: info.st_mode) == .file else { return nil }
            self.descriptor = descriptor
            self.path = path
            size = Int(info.st_size)
        }

        /// Reads until `buffer` is full or the file ends, and returns how much that was.
        func read(into buffer: UnsafeMutableRawBufferPointer) throws(GitError) -> Int {
            var total = 0
            while total < buffer.count, let base = buffer.baseAddress {
                let received = Darwin.read(descriptor.rawValue, base + total, buffer.count - total)
                if received < 0 {
                    if errno == EINTR { continue }
                    throw GitError.io(path: path, code: errno)
                }
                if received == 0 { break }
                total += received
            }
            return total
        }
    }

    /// File contents decoded as UTF-8, or `nil` when missing or unreadable.
    static func text(of path: String) -> String? {
        guard let bytes = try? contents(of: path) else { return nil }
        return String(decoding: bytes, as: UTF8.self)
    }

    /// Target of a symbolic link as raw bytes.
    static func linkTarget(of path: String) -> [UInt8]? {
        var buffer = [UInt8](repeating: 0, count: Int(PATH_MAX))
        let length = buffer.withUnsafeMutableBytes { raw in
            raw.baseAddress.map { readlink(path, $0.assumingMemoryBound(to: CChar.self), raw.count) } ?? -1
        }
        guard length >= 0 else { return nil }
        return Array(buffer[..<length])
    }

    /// What a tracked symbolic link holds: its target, or, where it was checked out as a plain
    /// file because `core.symlinks` is off, the file's content, which is the target.
    static func symlinkContent(of path: String) throws(GitError) -> [UInt8]? {
        if let target = linkTarget(of: path) { return target }
        return try contents(of: path)
    }

    /// Immediate children of a directory, excluding `.` and `..`. Empty when unreadable.
    static func entries(of path: String) -> [Entry] {
        guard let directory = opendir(path) else { return [] }
        defer { closedir(directory) }

        var entries: [Entry] = []
        while let entry = readdir(directory) {
            let length = Int(entry.pointee.d_namlen)
            let name = withUnsafeBytes(of: &entry.pointee.d_name) { raw in
                String(decoding: raw.prefix(length), as: UTF8.self)
            }
            if name == "." || name == ".." { continue }

            let kind: Kind
            switch Int32(entry.pointee.d_type) {
            case DT_REG: kind = .file
            case DT_DIR: kind = .directory
            case DT_LNK: kind = .symlink
            case DT_UNKNOWN: kind = status(of: join(path, name))?.kind ?? .other
            default: kind = .other
            }
            entries.append(Entry(name: name, kind: kind))
        }
        return entries
    }

    static func join(_ base: String, _ component: String) -> String {
        if base.isEmpty { return component }
        return base.hasSuffix("/") ? base + component : base + "/" + component
    }

    /// Absolute, `.`/`..`-free form of `path`, resolved against `base` when relative.
    static func absolute(_ path: String, relativeTo base: String) -> String {
        let joined = path.hasPrefix("/") ? path : join(base, path)
        return URL(fileURLWithPath: joined).standardizedFileURL.path
    }

    static func parent(of path: String) -> String {
        guard let slash = path.lastIndex(of: "/") else { return "" }
        return slash == path.startIndex ? "/" : String(path[..<slash])
    }

    fileprivate static func kind(ofMode mode: mode_t) -> Kind {
        switch mode & S_IFMT {
        case S_IFREG: .file
        case S_IFDIR: .directory
        case S_IFLNK: .symlink
        default: .other
        }
    }
}

extension FileSystem.Status {
    init(_ info: stat) {
        self.init(
            kind: FileSystem.kind(ofMode: info.st_mode),
            isExecutable: info.st_mode & 0o100 != 0,
            size: Int64(info.st_size),
            modificationSeconds: Int64(info.st_mtimespec.tv_sec),
            modificationNanoseconds: Int64(info.st_mtimespec.tv_nsec),
            changeSeconds: Int64(info.st_ctimespec.tv_sec),
            changeNanoseconds: Int64(info.st_ctimespec.tv_nsec),
            inode: UInt64(info.st_ino)
        )
    }

    /// The modification time as one number: a directory that still has it lists as it did.
    var modificationStamp: Int64 { modificationSeconds &* 1_000_000_000 &+ modificationNanoseconds }
}

/// An open file, closed when its only owner goes away.
struct FileDescriptor: ~Copyable {
    let rawValue: Int32

    /// `nil`, with the reason in `errno`, when `path` cannot be opened for reading.
    init?(opening path: String, flags: Int32 = 0) {
        let descriptor = open(path, O_RDONLY | O_CLOEXEC | flags)
        // Nothing is owned yet: were it stored first, giving up would close it and change `errno`.
        guard descriptor >= 0 else { return nil }
        rawValue = descriptor
    }

    deinit {
        close(rawValue)
    }

    /// `nil`, with the reason in `errno`, when the system cannot tell.
    func status() -> stat? {
        var info = stat()
        return fstat(rawValue, &info) == 0 ? info : nil
    }
}

extension Array where Element == UInt8 {
    func uint32(at offset: Int) -> UInt32 {
        var value: UInt32 = 0
        for index in 0..<4 { value = value << 8 | UInt32(self[offset + index]) }
        return value
    }

    func uint16(at offset: Int) -> UInt16 {
        UInt16(self[offset]) << 8 | UInt16(self[offset + 1])
    }
}

/// Byte-wise path ordering, the order git uses everywhere (Swift's `String <` is Unicode-aware).
func pathPrecedes(_ lhs: String, _ rhs: String) -> Bool {
    lhs.utf8.lexicographicallyPrecedes(rhs.utf8)
}

extension String {
    /// The text without the UTF-8 byte order mark some editors start a file with, which git
    /// skips in ignore and attributes files.
    var withoutByteOrderMark: Substring {
        first == "\u{FEFF}" ? dropFirst() : self[...]
    }
}
