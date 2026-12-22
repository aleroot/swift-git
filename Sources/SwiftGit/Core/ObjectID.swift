/// A git object name: 20 bytes (SHA-1) or 32 bytes (SHA-256), stored inline.
///
/// The four words hold the bytes of the name in memory order, zero padded, so an ID is read
/// from a pack, an index or a tree with one fixed-size copy and compared with a few integer
/// comparisons. Nothing is allocated.
public struct ObjectID: Sendable, CustomStringConvertible {
    private var w0: UInt64
    private var w1: UInt64
    private var w2: UInt64
    private var w3: UInt64
    private let length: UInt8

    public var byteCount: Int { Int(length) }

    /// Reads an ID of `byteCount` bytes from `pointer`. Only 20 and 32 are meaningful; the
    /// caller has checked that many bytes are readable.
    @inline(__always)
    init(_ pointer: UnsafeRawPointer, byteCount: Int) {
        var words: (UInt64, UInt64, UInt64, UInt64) = (0, 0, 0, 0)
        withUnsafeMutableBytes(of: &words) { raw in
            // Two constant sizes, so each copy compiles to a few loads.
            if byteCount == 20 {
                raw.copyMemory(from: UnsafeRawBufferPointer(start: pointer, count: 20))
            } else {
                raw.copyMemory(from: UnsafeRawBufferPointer(start: pointer, count: 32))
            }
        }
        (w0, w1, w2, w3) = words
        length = byteCount == 20 ? 20 : 32
    }

    /// The ID that `bytes`, 20 or 32 of them, spell.
    init(_ bytes: Span<UInt8>) {
        precondition(bytes.count == 20 || bytes.count == 32, "not the length of an object ID")
        self = bytes.withUnsafeBytes { ObjectID($0.baseAddress.unsafelyUnwrapped, byteCount: $0.count) }
    }

    /// The all-zero ID of `byteCount` bytes.
    init(zeroOfByteCount byteCount: Int) {
        (w0, w1, w2, w3) = (0, 0, 0, 0)
        length = byteCount == 20 ? 20 : 32
    }

    /// Creates an ID from 20 or 32 raw bytes.
    public init?<Bytes: Collection>(bytes: Bytes) where Bytes.Element == UInt8 {
        let count = bytes.count
        guard count == 20 || count == 32 else { return nil }
        var buffer: (UInt64, UInt64, UInt64, UInt64) = (0, 0, 0, 0)
        withUnsafeMutableBytes(of: &buffer) { raw in
            var index = 0
            for byte in bytes {
                raw[index] = byte
                index += 1
            }
        }
        (w0, w1, w2, w3) = buffer
        length = UInt8(count)
    }

    /// Creates an ID from 40 or 64 hexadecimal ASCII characters.
    public init?<Hex: Collection>(hexBytes: Hex) where Hex.Element == UInt8 {
        let id =
            hexBytes.withContiguousStorageIfAvailable { ObjectID(hex: $0.span) }
            ?? Array(hexBytes).withSpan { ObjectID(hex: $0) }
        guard let id else { return nil }
        self = id
    }

    init?(hex: Span<UInt8>) {
        guard hex.count == 40 || hex.count == 64 else { return nil }
        var words: (UInt64, UInt64, UInt64, UInt64) = (0, 0, 0, 0)
        let isValid = withUnsafeMutableBytes(of: &words) { raw in
            for index in 0..<(hex.count / 2) {
                guard let high = HexCoding.nibble(hex[2 * index]), let low = HexCoding.nibble(hex[2 * index + 1]) else {
                    return false
                }
                raw[index] = high << 4 | low
            }
            return true
        }
        guard isValid else { return nil }
        (w0, w1, w2, w3) = words
        length = UInt8(hex.count / 2)
    }

    public init?(hex: String) {
        self.init(hexBytes: hex.utf8)
    }

    /// Calls `body` with the bytes of the name.
    @inline(__always)
    func withSpan<Result>(_ body: (Span<UInt8>) -> Result) -> Result {
        withUnsafeBytes(of: (w0, w1, w2, w3)) {
            body($0.bindMemory(to: UInt8.self).extracting(..<Int(length)).span)
        }
    }

    public func byte(at index: Int) -> UInt8 {
        withSpan { $0[index] }
    }

    public var bytes: [UInt8] {
        withSpan { $0.withUnsafeBufferPointer(Array.init) }
    }

    /// The first eight bytes as a big-endian integer: the order of this value is the order of
    /// the names, which is what a search through a sorted table of names compares first.
    @inline(__always)
    var leadingWord: UInt64 { UInt64(bigEndian: w0) }

    /// Full lowercase hexadecimal name.
    public var hex: String {
        withSpan(HexCoding.encode)
    }

    /// Abbreviated name, as shown by `git log --oneline`.
    public func abbreviated(_ count: Int = 7) -> String {
        String(hex.prefix(count))
    }

    /// The all-zero ID git uses for "no object".
    public var isZero: Bool { w0 | w1 | w2 | w3 == 0 }

    public var description: String { hex }
}

extension ObjectID: Hashable {
    @inline(__always)
    public static func == (lhs: ObjectID, rhs: ObjectID) -> Bool {
        lhs.w0 == rhs.w0 && lhs.w1 == rhs.w1 && lhs.w2 == rhs.w2 && lhs.w3 == rhs.w3 && lhs.length == rhs.length
    }

    /// The leading word of a cryptographic hash is already uniformly distributed: hashing the
    /// other three would cost more without spreading the names any better.
    @inline(__always)
    public func hash(into hasher: inout Hasher) {
        hasher.combine(w0)
    }
}

extension ObjectID: Comparable {
    /// Byte-wise order of the names, the order of every sorted table git writes.
    public static func < (lhs: ObjectID, rhs: ObjectID) -> Bool {
        if lhs.w0 != rhs.w0 { return UInt64(bigEndian: lhs.w0) < UInt64(bigEndian: rhs.w0) }
        if lhs.w1 != rhs.w1 { return UInt64(bigEndian: lhs.w1) < UInt64(bigEndian: rhs.w1) }
        if lhs.w2 != rhs.w2 { return UInt64(bigEndian: lhs.w2) < UInt64(bigEndian: rhs.w2) }
        if lhs.w3 != rhs.w3 { return UInt64(bigEndian: lhs.w3) < UInt64(bigEndian: rhs.w3) }
        return lhs.length < rhs.length
    }
}

/// A hexadecimal abbreviation of an object ID (`git show 1a2b3c`).
struct ObjectIDPrefix: Sendable {
    let hex: String
    private let nibbles: [UInt8]

    init?(_ text: String) {
        guard text.utf8.count >= 4, text.utf8.count <= 64 else { return nil }
        var nibbles = [UInt8]()
        for character in text.utf8 {
            guard let nibble = HexCoding.nibble(character) else { return nil }
            nibbles.append(nibble)
        }
        self.nibbles = nibbles
        hex = text.lowercased()
    }

    func matches(_ id: ObjectID) -> Bool {
        guard nibbles.count <= id.byteCount * 2 else { return false }
        return id.withSpan { bytes in
            for (index, nibble) in nibbles.enumerated() {
                let byte = bytes[index >> 1]
                if (index & 1 == 0 ? byte >> 4 : byte & 0x0F) != nibble { return false }
            }
            return true
        }
    }

    /// The smallest ID that can match this prefix (zero padded).
    func lowerBound(byteCount: Int) -> ObjectID? {
        var bytes = [UInt8](repeating: 0, count: byteCount)
        for (index, nibble) in nibbles.enumerated() where index >> 1 < byteCount {
            bytes[index >> 1] |= index & 1 == 0 ? nibble << 4 : nibble
        }
        return ObjectID(bytes: bytes)
    }
}

enum HexCoding {
    @inline(__always)
    static func nibble(_ character: UInt8) -> UInt8? {
        switch character {
        case 0x30...0x39: character &- 0x30
        case 0x61...0x66: character &- 0x61 &+ 10
        case 0x41...0x46: character &- 0x41 &+ 10
        default: nil
        }
    }

    @inline(__always)
    private static func digit(_ nibble: UInt8) -> UInt8 {
        nibble < 10 ? 0x30 &+ nibble : 0x61 &+ nibble &- 10
    }

    static func encode(_ bytes: Span<UInt8>) -> String {
        String(unsafeUninitializedCapacity: bytes.count * 2) { output in
            for index in bytes.indices {
                output[2 * index] = digit(bytes[index] >> 4)
                output[2 * index + 1] = digit(bytes[index] & 0x0F)
            }
            return bytes.count * 2
        }
    }
}
