import Foundation

/// A read-only memory mapping of a whole file (pack files, their indexes, the index).
///
/// The mapping stays valid if git later unlinks the file, so readers never see
/// a pack disappear mid-read.
///
/// What a repository's files say about their own layout is not to be trusted. Parsers check
/// it and report damage as an error; should one of them miss a case, every accessor here
/// still refuses to read outside the file, in optimised builds too.
final class MappedFile: Sendable {
    /// `nonisolated(unsafe)`: the pages are never written, and stay mapped until deinit.
    private nonisolated(unsafe) let bytes: UnsafeBufferPointer<UInt8>
    let count: Int
    /// When the mapped file was last modified.
    let modificationSeconds: Int64
    let modificationNanoseconds: Int64

    init(path: String) throws(GitError) {
        guard let descriptor = FileDescriptor(opening: path) else { throw GitError.io(path: path, code: errno) }
        guard let info = descriptor.status() else { throw GitError.io(path: path, code: errno) }
        count = Int(info.st_size)
        guard count > 0 else { throw GitError.corrupted("empty file: \(path)") }

        let address = mmap(nil, count, PROT_READ, MAP_PRIVATE, descriptor.rawValue, 0)
        guard let address, address != MAP_FAILED else { throw GitError.io(path: path, code: errno) }
        bytes = UnsafeBufferPointer(start: address.bindMemory(to: UInt8.self, capacity: count), count: count)
        modificationSeconds = Int64(info.st_mtimespec.tv_sec)
        modificationNanoseconds = Int64(info.st_mtimespec.tv_nsec)
    }

    deinit {
        munmap(UnsafeMutableRawPointer(mutating: bytes.baseAddress), count)
    }

    /// The address of `length` bytes from `offset` on, all of them inside the file.
    @inline(__always)
    private func address(_ offset: Int, _ length: Int) -> UnsafePointer<UInt8> {
        precondition(offset >= 0 && length >= 0 && offset <= count &- length, "read outside of a mapped file")
        return bytes.baseAddress.unsafelyUnwrapped + offset
    }

    @inline(__always)
    func byte(at offset: Int) -> UInt8 {
        address(offset, 1).pointee
    }

    @inline(__always)
    func uint32(at offset: Int) -> UInt32 {
        UInt32(bigEndian: UnsafeRawPointer(address(offset, 4)).loadUnaligned(as: UInt32.self))
    }

    @inline(__always)
    func uint64(at offset: Int) -> UInt64 {
        UInt64(bigEndian: UnsafeRawPointer(address(offset, 8)).loadUnaligned(as: UInt64.self))
    }

    @inline(__always)
    func id(at offset: Int, byteCount: Int) -> ObjectID {
        ObjectID(address(offset, byteCount), byteCount: byteCount)
    }

    /// Whether the ID stored at `offset` sorts before (negative), after (positive) or is `id`.
    @inline(__always)
    func compareID(at offset: Int, with id: ObjectID) -> Int32 {
        id.withSpan { span in
            span.withUnsafeBufferPointer { memcmp(address(offset, $0.count), $0.baseAddress, $0.count) }
        }
    }

    /// Offset of the first `byte` in `range`.
    @inline(__always)
    func firstIndex(of byte: UInt8, in range: Range<Int>) -> Int? {
        pointer(to: range).firstPosition(of: byte).map { range.lowerBound + $0 }
    }

    /// The bytes in `range`, in place: valid as long as the file is mapped.
    @inline(__always)
    func pointer(to range: Range<Int>) -> UnsafeBufferPointer<UInt8> {
        UnsafeBufferPointer(start: address(range.lowerBound, range.count), count: range.count)
    }
}
