import Darwin
import Synchronization

/// Objects stored one per file under `objects/ab/cdef…`, each a zlib stream of
/// `"<type> <size>\0" + content`.
struct LooseObjectStore: ObjectStore {
    let directory: String
    let algorithm: HashAlgorithm
    private let listings = FanoutListings()

    /// Longest header git writes: a type name, a space, twenty digits and a NUL.
    private static let headerCapacity = 32

    func read(_ id: ObjectID) throws(GitError) -> RawObject? {
        guard let compressed = try FileSystem.contents(of: path(of: id)) else { return nil }
        return try compressed.withUnsafeBufferPointer { (source) throws(GitError) -> RawObject in
            var inflater = try Inflater(UnsafeRawBufferPointer(source))
            // The header and the start of the content come out together; the rest of the
            // content is then inflated straight into its final storage.
            let start = try [UInt8](capacity: Self.headerCapacity) { (buffer) throws(GitError) in
                try inflater.read(into: buffer)
            }
            // DEFLATE cannot expand its input more than about a thousandfold: a size beyond
            // that is not one this file can hold, and is not allocated.
            guard let (header, contentStart) = Self.parseHeader(start.span), header.size <= Inflater.maximumSize,
                header.size / 1032 <= source.count
            else { throw GitError.corrupted("malformed loose object \(id.hex)") }
            let data = try [UInt8](capacity: header.size + 1) { (output) throws(GitError) in
                let leading = start[contentStart...].prefix(output.count)
                output.copyBytes(from: leading)
                return try leading.count + inflater.read(into: .init(rebasing: output[leading.count...]))
            }
            guard inflater.isFinished, data.count == header.size else {
                throw GitError.corrupted("loose object \(id.hex) does not match its header")
            }
            return RawObject(type: header.type, data: data)
        }
    }

    func header(_ id: ObjectID) throws(GitError) -> ObjectHeader? {
        // The header sits in the first few bytes of the stream: no need for the rest of the file.
        guard let compressed = try FileSystem.contents(of: path(of: id), limit: 256) else { return nil }
        let start = try compressed.withUnsafeBufferPointer { (source) throws(GitError) in
            try [UInt8](capacity: Self.headerCapacity) { (buffer) throws(GitError) in
                try Inflater.inflatePrefix(UnsafeRawBufferPointer(source), into: buffer)
            }
        }
        guard let (header, _) = Self.parseHeader(start.span) else {
            throw GitError.corrupted("malformed loose object \(id.hex)")
        }
        return header
    }

    private func path(of id: ObjectID) -> String {
        let hex = id.hex
        return "\(directory)/\(hex.prefix(2))/\(hex.dropFirst(2))"
    }

    /// Parses `"<type> <size>\0"`; `contentStart` is the offset just past it.
    private static func parseHeader(_ inflated: Span<UInt8>) -> (header: ObjectHeader, contentStart: Int)? {
        guard let terminator = inflated.firstIndex(of: 0),
            let space = inflated.firstIndex(of: 0x20), space < terminator,
            let type = ObjectType(name: inflated.extracting(..<space))
        else { return nil }
        var size = 0
        for position in (space + 1)..<terminator {
            let digit = inflated[position]
            guard digit >= 0x30, digit <= 0x39, size < Inflater.maximumSize else { return nil }
            size = size * 10 + Int(digit - 0x30)
        }
        guard terminator > space + 1 else { return nil }
        return (ObjectHeader(type: type, size: size), terminator + 1)
    }

    func ids(matching prefix: ObjectIDPrefix) throws(GitError) -> [ObjectID] {
        let fanout = String(prefix.hex.prefix(2))
        let remainder = prefix.hex.dropFirst(2)
        var matches: [ObjectID] = []
        for name in listings.names(in: "\(directory)/\(fanout)") where name.hasPrefix(remainder) {
            if let id = ObjectID(hex: fanout + name), id.byteCount == algorithm.byteCount {
                matches.append(id)
            }
        }
        return matches
    }
}

/// The names in each fan-out directory, listed again only when the directory changes:
/// abbreviating every ID of a large diff asks about the same few directories many times.
private final class FanoutListings: Sendable {
    private struct Listing {
        let stamp: Int64
        let names: [String]
    }

    private let listings = Mutex<[String: Listing]>([:])

    func names(in path: String) -> [String] {
        guard let status = FileSystem.status(of: path), status.kind == .directory else { return [] }
        let stamp = status.modificationStamp
        if let listing = listings.withLock({ $0[path] }), listing.stamp == stamp { return listing.names }
        let names = FileSystem.entries(of: path).map(\.name)
        listings.withLock { $0[path] = Listing(stamp: stamp, names: names) }
        return names
    }
}

extension LooseObjectStore {
    func write(_ bytes: [UInt8], as type: ObjectType) throws(GitError) -> ObjectID {
        let empty: [UInt8] = []
        return try writeSlices(type, prefix: empty.span, replacement: bytes.span, suffix: empty.span)
    }

    /// Stream the three slices directly into the object. Publish it before the index can refer to it.
    func writeBlob(
        prefix: Span<UInt8>, replacement: Span<UInt8>, suffix: Span<UInt8>
    ) throws(GitError) -> ObjectID {
        try writeSlices(.blob, prefix: prefix, replacement: replacement, suffix: suffix)
    }

    private func writeSlices(
        _ type: ObjectType, prefix: Span<UInt8>, replacement: Span<UInt8>, suffix: Span<UInt8>
    ) throws(GitError) -> ObjectID {
        let size = prefix.count + replacement.count + suffix.count
        guard size <= Inflater.maximumSize else { throw .unsupported("object too large") }
        let header = Array("\(type.rawValue) \(size)\0".utf8)
        var digest = Digest(algorithm)
        digest.update(header.span)
        digest.update(prefix)
        digest.update(replacement)
        digest.update(suffix)
        let id = digest.finalize(ObjectID.init)
        let hex = id.hex
        guard let parent = FileDescriptor(opening: directory, flags: O_DIRECTORY | O_NOFOLLOW_ANY) else {
            throw .io(path: directory, code: errno)
        }
        let fanout = String(hex.prefix(2))
        let folder = FileSystem.join(directory, fanout)
        if mkdirat(parent.rawValue, fanout, 0o755) != 0 && errno != EEXIST {
            throw .io(path: folder, code: errno)
        }
        let path = path(of: id)
        if try AtomicFile.original(at: path) != nil {
            // Validate the on-disk copy even when the repository has this object cached.
            guard let object = try read(id), object.type == type,
                ObjectHasher.id(of: type, content: object.data, algorithm: algorithm) == id
            else { throw .corrupted("invalid loose object \(hex)") }
            return id
        }
        let output = try AtomicFile(path, creationMode: 0o444)
        try writeDeflatedBlob(header: header.span, prefix: prefix, replacement: replacement, suffix: suffix, to: output)
        try output.publish(replacing: nil, synchronize: true)
        return id
    }
}
