import zlib

/// Inflates zlib (RFC 1950) streams, the compression git uses for every object.
///
/// Backed by the system's libz, the library git itself links: it decodes a commit in under two
/// microseconds, several times faster than the Compression framework's streaming interface, and
/// verifies the Adler-32 checksum that ends each stream. This is the only file that depends on it.
struct Inflater: ~Copyable {
    /// zlib keeps a pointer back to its stream, so the stream needs a stable address.
    private let stream: UnsafeMutablePointer<z_stream>
    private(set) var isFinished = false

    /// Largest object the library reads into memory.
    static let maximumSize = 1 << 31

    /// Starts decoding the stream at `source[0]`. Bytes after the end of the stream are ignored,
    /// which is what reading an entry out of a pack needs. `source` must outlive the inflater.
    init(_ source: UnsafeRawBufferPointer) throws(GitError) {
        stream = .allocate(capacity: 1)
        stream.initialize(to: z_stream())
        stream.pointee.next_in = UnsafeMutablePointer(mutating: source.baseAddress?.assumingMemoryBound(to: Bytef.self))
        stream.pointee.avail_in = uInt(truncatingIfNeeded: min(source.count, Int(UInt32.max)))
        guard inflateInit_(stream, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else {
            stream.deallocate()
            throw GitError.corrupted("cannot initialise zlib decoder")
        }
    }

    deinit {
        inflateEnd(stream)
        stream.deallocate()
    }

    /// Decodes into `destination` until it is full, the stream ends or the input runs dry,
    /// and returns the number of bytes written.
    mutating func read(into destination: UnsafeMutableRawBufferPointer) throws(GitError) -> Int {
        guard !isFinished else { return 0 }
        stream.pointee.next_out = destination.baseAddress?.assumingMemoryBound(to: Bytef.self)
        stream.pointee.avail_out = uInt(truncatingIfNeeded: min(destination.count, Int(UInt32.max)))
        let available = Int(stream.pointee.avail_out)
        switch zlib.inflate(stream, Z_SYNC_FLUSH) {
        case Z_STREAM_END: isFinished = true
        // Z_BUF_ERROR only says that this call could not make progress.
        case Z_OK, Z_BUF_ERROR: break
        default: throw GitError.corrupted("invalid zlib stream")
        }
        return available - Int(stream.pointee.avail_out)
    }

    /// Sizes up to this are allocated at once. A larger one is only a claim until the stream
    /// has produced that much, so its storage grows as the bytes arrive: a corrupt header
    /// cannot make the library ask for gigabytes.
    private static let trustedSize = 16 << 20

    /// Decodes a stream that must inflate to exactly `size` bytes.
    static func inflate(_ source: UnsafeRawBufferPointer, size: Int) throws(GitError) -> [UInt8] {
        guard size >= 0, size <= maximumSize else { throw GitError.corrupted("implausible object size \(size)") }
        var inflater = try Inflater(source)
        var output: [UInt8]
        if size <= trustedSize {
            // One spare byte lets the decoder reach the end of the stream, and shows a stream that
            // holds more than it should.
            output = try [UInt8](capacity: size + 1) { (buffer) throws(GitError) in try inflater.read(into: buffer) }
        } else {
            output = []
            var capacity = trustedSize
            while !inflater.isFinished, output.count <= size {
                // Each round inflates at least as much as all before it.
                try Cancellation.check()
                capacity = min(capacity * 2, size + 1)
                let inflated = output
                output = try [UInt8](capacity: capacity) { (buffer) throws(GitError) in
                    buffer.copyBytes(from: inflated)
                    return try inflated.count + inflater.read(into: .init(rebasing: buffer[inflated.count...]))
                }
                // No progress with room to spare: the input ran dry.
                if output.count == inflated.count { break }
            }
        }
        guard inflater.isFinished, output.count == size else {
            throw GitError.corrupted("zlib stream does not inflate to the expected \(size) bytes")
        }
        return output
    }

    /// The first bytes of a stream, as many as fit in `destination`. The source may be cut
    /// short: this reads the start of an object without inflating all of it.
    static func inflatePrefix(
        _ source: UnsafeRawBufferPointer, into destination: UnsafeMutableRawBufferPointer
    ) throws(GitError) -> Int {
        var inflater = try Inflater(source)
        return try inflater.read(into: destination)
    }
}

/// Compresses a loose blob straight into its temporary file, with bounded scratch space.
func writeDeflatedBlob(
    header: Span<UInt8>, prefix: Span<UInt8>, replacement: Span<UInt8>, suffix: Span<UInt8>,
    to file: borrowing AtomicFile
) throws(GitError) {
    var state = z_stream()
    try withUnsafeMutablePointer(to: &state) { (stream) throws(GitError) in
        guard deflateInit_(stream, Z_BEST_SPEED, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK
        else { throw .corrupted("cannot initialise zlib encoder") }
        defer { deflateEnd(stream) }
        let buffer = UnsafeMutableBufferPointer<UInt8>.allocate(capacity: 65536)
        defer { buffer.deallocate() }
        func push(_ bytes: Span<UInt8>, finish: Bool = false) throws(GitError) {
            try bytes.withUnsafeBufferPointer { (input) throws(GitError) in
                stream.pointee.next_in = UnsafeMutablePointer(mutating: input.baseAddress)
                stream.pointee.avail_in = uInt(input.count)
                repeat {
                    stream.pointee.next_out = buffer.baseAddress
                    stream.pointee.avail_out = uInt(buffer.count)
                    let code = deflate(stream, finish ? Z_FINISH : Z_NO_FLUSH)
                    guard code == Z_OK || code == Z_STREAM_END else { throw .corrupted("cannot compress blob") }
                    let n = buffer.count - Int(stream.pointee.avail_out)
                    if n > 0 { try file.write(buffer.span.extracting(..<n)) }
                    if code == Z_STREAM_END { return }
                } while finish || stream.pointee.avail_in != 0
            }
        }
        try push(header)
        if !prefix.isEmpty { try push(prefix) }
        if !replacement.isEmpty { try push(replacement) }
        try push(suffix, finish: true)
    }
}
