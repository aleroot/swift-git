import Darwin

// Functions that only look at bytes take a `Span<UInt8>`: a borrowed view that the compiler keeps
// from outliving the bytes and that checks its bounds in optimised builds too.

extension Span where Element == UInt8 {
    /// Position of the first `byte` at or after `start`.
    @inline(__always)
    func firstIndex(of byte: UInt8, from start: Int = 0) -> Int? {
        withUnsafeBufferPointer { $0.firstPosition(of: byte, from: start) }
    }

    func lastIndex(of byte: UInt8) -> Int? {
        var position = count
        while position > 0 {
            position -= 1
            if self[position] == byte { return position }
        }
        return nil
    }

    @inline(__always)
    func equals(_ other: Span<UInt8>) -> Bool {
        count == other.count
            && withUnsafeBufferPointer { lhs in
                other.withUnsafeBufferPointer { memcmp(lhs.baseAddress, $0.baseAddress, lhs.count) } == 0
            }
    }

    @inline(__always)
    func equals(_ text: StaticString) -> Bool {
        count == text.utf8CodeUnitCount
            && withUnsafeBufferPointer { memcmp($0.baseAddress, text.utf8Start, $0.count) } == 0
    }

    /// The bytes decoded as UTF-8.
    var text: String {
        withUnsafeBufferPointer { String(decoding: $0, as: UTF8.self) }
    }
}

extension UnsafeBufferPointer where Element == UInt8 {
    /// Position of the first `byte` at or after `start`.
    @inline(__always)
    func firstPosition(of byte: UInt8, from start: Int = 0) -> Int? {
        guard start < count, let base = baseAddress, let found = memchr(base + start, Int32(byte), count - start) else {
            return nil
        }
        return UnsafeRawPointer(found) - UnsafeRawPointer(base)
    }
}

extension Array where Element == UInt8 {
    /// Lends the bytes to `body`. (`Array.span` needs a newer system than the library does.)
    @inline(__always)
    func withSpan<Result, Failure: Error>(
        _ body: (Span<UInt8>) throws(Failure) -> Result
    ) throws(Failure) -> Result {
        try withUnsafeBufferPointer { (buffer) throws(Failure) in try body(buffer.span) }
    }

    /// Up to `capacity` bytes that `fill` writes into the array's own storage; it returns how many.
    init(
        capacity: Int, filledBy fill: (UnsafeMutableRawBufferPointer) throws(GitError) -> Int
    ) throws(GitError) {
        // Every empty array shares one storage, which must not be written to.
        guard capacity > 0 else {
            _ = try fill(UnsafeMutableRawBufferPointer(start: nil, count: 0))
            self = []
            return
        }
        var failure: GitError?
        self.init(unsafeUninitializedCapacity: capacity) { buffer, count in
            do throws(GitError) {
                count = try fill(UnsafeMutableRawBufferPointer(buffer))
            } catch {
                failure = error
            }
        }
        if let failure { throw failure }
    }
}

extension String {
    /// Lends the text to `body` as UTF-8.
    @inline(__always)
    func withSpan<Result>(_ body: (Span<UInt8>) -> Result) -> Result {
        var text = self
        return text.withUTF8 { body($0.span) }
    }
}
