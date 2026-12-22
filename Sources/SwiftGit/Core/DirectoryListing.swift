import Foundation

/// The entries of one directory together with what `lstat` would say about each of them.
///
/// On Apple platforms a directory is read with `getattrlistbulk`, which returns names and
/// attributes of many entries per system call. Looking at a working tree this way costs one
/// pass over its directories, where `readdir` followed by `lstat` on every tracked file costs
/// two, and it is the pass that parallelises: path lookups of concurrent `lstat` calls contend
/// in the kernel, whole-directory reads much less.
///
/// An instance is scratch memory for one thread: `read` replaces what the previous call found,
/// and names are valid until the next call.
final class DirectoryListing {
    struct Entry {
        fileprivate var nameOffset: Int32
        fileprivate var nameLength: Int32
        var status: FileSystem.Status
    }

    private var entries = OwnedBuffer<Entry>(minimumCapacity: 64)
    private var names = OwnedBuffer<UInt8>(minimumCapacity: 4096)
    /// What the system call fills.
    private let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: 64 << 10, alignment: 8)

    deinit {
        buffer.deallocate()
    }

    var count: Int { entries.count }

    @inline(__always)
    subscript(position: Int) -> Entry { entries[position] }

    /// Name of the entry at `position`; valid until the next `read`.
    @inline(__always)
    func name(_ position: Int) -> UnsafeBufferPointer<UInt8> {
        let entry = entries[position]
        return names.pointer(to: Int(entry.nameOffset)..<Int(entry.nameOffset + entry.nameLength))
    }

    /// Lists the directory at `path`, leaving out `.` and `..`. Returns `false`, with no
    /// entries, when it cannot be read.
    /// - Parameter precomposing: convert names to Unicode NFC, as git does on file systems
    ///   that hand back decomposed names (`core.precomposeUnicode`).
    func read(_ path: String, precomposing: Bool = false) -> Bool {
        removeAll()
        guard let descriptor = FileDescriptor(opening: path, flags: O_DIRECTORY) else { return false }
        if !readBulk(descriptor) {
            removeAll()
            guard readPortably(path) else { return false }
        }
        if precomposing { precomposeNames() }
        return true
    }

    /// What `lstat` says about the entry `name` of the directory at `path`: for a name the
    /// caller already knows, or one the listing does not spell the way the caller does
    /// (letter case, normalisation).
    /// - Parameter scratch: reused storage for the path.
    static func status(
        of name: UnsafeBufferPointer<UInt8>, inDirectory path: String, scratch: inout [UInt8]
    ) -> FileSystem.Status? {
        scratch.removeAll(keepingCapacity: true)
        scratch.append(contentsOf: path.utf8)
        if scratch.last != 0x2F { scratch.append(0x2F) }
        scratch.append(contentsOf: name)
        scratch.append(0)
        return scratch.withUnsafeBufferPointer { cString in
            cString.withMemoryRebound(to: CChar.self) { $0.baseAddress.flatMap(FileSystem.status(ofCString:)) }
        }
    }

    // MARK: Storage

    private func removeAll() {
        entries.removeAll()
        names.removeAll()
    }

    private func append(name: UnsafeBufferPointer<UInt8>, status: FileSystem.Status) {
        let stored = names.append(contentsOf: name)
        entries.append(
            Entry(nameOffset: Int32(stored.lowerBound), nameLength: Int32(stored.count), status: status))
    }

    private static func isDotOrDotDot(_ name: UnsafeBufferPointer<UInt8>) -> Bool {
        name.span.equals(".") || name.span.equals("..")
    }

    /// Rewrites names that are not ASCII in their precomposed form.
    private func precomposeNames() {
        for position in 0..<count {
            let name = name(position)
            guard name.contains(where: { $0 >= 0x80 }) else { continue }
            let composed = Array(String(decoding: name, as: UTF8.self).precomposedStringWithCanonicalMapping.utf8)
            guard !composed.elementsEqual(name) else { continue }
            let stored = composed.withUnsafeBufferPointer { names.append(contentsOf: $0) }
            entries[position].nameOffset = Int32(stored.lowerBound)
            entries[position].nameLength = Int32(stored.count)
        }
    }

    // MARK: Bulk reading

    /// The object types `ATTR_CMN_OBJTYPE` reports (`enum vtype`, which the iOS SDK does not declare).
    private static let regularFile: UInt32 = 1
    private static let directory: UInt32 = 2
    private static let symbolicLink: UInt32 = 5

    /// Reads every entry with `getattrlistbulk`. Returns `false` when the file system does
    /// not offer the call or the answer cannot be trusted.
    private func readBulk(_ descriptor: borrowing FileDescriptor) -> Bool {
        var request = attrlist()
        request.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
        request.commonattr =
            attrgroup_t(ATTR_CMN_RETURNED_ATTRS) | attrgroup_t(ATTR_CMN_ERROR)
            | attrgroup_t(ATTR_CMN_NAME) | attrgroup_t(ATTR_CMN_OBJTYPE) | attrgroup_t(ATTR_CMN_MODTIME)
            | attrgroup_t(ATTR_CMN_CHGTIME) | attrgroup_t(ATTR_CMN_ACCESSMASK) | attrgroup_t(ATTR_CMN_FILEID)
        request.fileattr = attrgroup_t(ATTR_FILE_DATALENGTH)
        let wanted = request.commonattr & ~(attrgroup_t(ATTR_CMN_RETURNED_ATTRS) | attrgroup_t(ATTR_CMN_ERROR))

        guard let base = buffer.baseAddress else { return false }
        while true {
            let found = getattrlistbulk(descriptor.rawValue, &request, base, buffer.count, 0)
            if found == 0 { return true }
            guard found > 0 else { return false }

            var record = UnsafeRawPointer(base)
            let end = record + buffer.count
            for _ in 0..<found {
                guard record + 4 + MemoryLayout<attribute_set_t>.size <= end else { return false }
                let length = Int(record.loadUnaligned(as: UInt32.self))
                guard length > 0, record + length <= end else { return false }
                var field = record + 4
                let returned = field.loadUnaligned(as: attribute_set_t.self)
                field += MemoryLayout<attribute_set_t>.size
                record += length

                // Attributes come in the order of their bits, each only when it was returned.
                var failure: UInt32 = 0
                if returned.commonattr & attrgroup_t(ATTR_CMN_ERROR) != 0 {
                    failure = field.loadUnaligned(as: UInt32.self)
                    field += 4
                }
                guard returned.commonattr & attrgroup_t(ATTR_CMN_NAME) != 0 else { return false }
                let reference = field.loadUnaligned(as: attrreference_t.self)
                let nameStart = field + Int(reference.attr_dataoffset)
                // The stored length counts the terminating NUL.
                guard nameStart >= field, nameStart + Int(reference.attr_length) <= record else { return false }
                let name = UnsafeRawBufferPointer(start: nameStart, count: max(Int(reference.attr_length) - 1, 0))
                    .bindMemory(to: UInt8.self)
                field += MemoryLayout<attrreference_t>.size
                if Self.isDotOrDotDot(name) { continue }

                // An entry whose attributes did not all arrive is looked at on its own.
                guard failure == 0, returned.commonattr & wanted == wanted else {
                    if let status = fstatat(descriptor.rawValue, name) { append(name: name, status: status) }
                    continue
                }
                let type = field.loadUnaligned(as: UInt32.self)
                field += 4
                let modified = field.loadUnaligned(as: timespec.self)
                field += MemoryLayout<timespec>.size
                let changed = field.loadUnaligned(as: timespec.self)
                field += MemoryLayout<timespec>.size
                let access = field.loadUnaligned(as: UInt32.self)
                field += 4
                let inode = field.loadUnaligned(as: UInt64.self)
                field += 8

                let kind: FileSystem.Kind
                var size: Int64 = 0
                switch type {
                case Self.regularFile:
                    guard returned.fileattr & attrgroup_t(ATTR_FILE_DATALENGTH) != 0 else {
                        if let status = fstatat(descriptor.rawValue, name) { append(name: name, status: status) }
                        continue
                    }
                    kind = .file
                    size = field.loadUnaligned(as: Int64.self)
                case Self.directory: kind = .directory
                case Self.symbolicLink:
                    // The length of a link's target is not among the bulk attributes of every
                    // file system; git compares it, so it is asked for.
                    if let status = fstatat(descriptor.rawValue, name) { append(name: name, status: status) }
                    continue
                default: kind = .other
                }
                append(
                    name: name,
                    status: FileSystem.Status(
                        kind: kind,
                        isExecutable: access & 0o100 != 0,
                        size: size,
                        modificationSeconds: Int64(modified.tv_sec),
                        modificationNanoseconds: Int64(modified.tv_nsec),
                        changeSeconds: Int64(changed.tv_sec),
                        changeNanoseconds: Int64(changed.tv_nsec),
                        inode: inode
                    ))
            }
        }
    }

    private func fstatat(_ descriptor: Int32, _ name: UnsafeBufferPointer<UInt8>) -> FileSystem.Status? {
        withUnsafeTemporaryAllocation(of: CChar.self, capacity: name.count + 1) { cString in
            UnsafeMutableRawBufferPointer(cString).copyMemory(from: UnsafeRawBufferPointer(name))
            cString[name.count] = 0
            var info = stat()
            guard let start = cString.baseAddress, Darwin.fstatat(descriptor, start, &info, AT_SYMLINK_NOFOLLOW) == 0
            else { return nil }
            return FileSystem.Status(info)
        }
    }

    // MARK: Portable reading

    /// `readdir` and one `lstat` per entry: for file systems without bulk attributes.
    private func readPortably(_ path: String) -> Bool {
        guard let directory = opendir(path) else { return false }
        defer { closedir(directory) }
        while let entry = readdir(directory) {
            let length = Int(entry.pointee.d_namlen)
            withUnsafeBytes(of: &entry.pointee.d_name) { raw in
                let name = raw.bindMemory(to: UInt8.self).extracting(..<length)
                if !Self.isDotOrDotDot(name), let status = fstatat(dirfd(directory), name) {
                    append(name: name, status: status)
                }
            }
        }
        return true
    }
}
