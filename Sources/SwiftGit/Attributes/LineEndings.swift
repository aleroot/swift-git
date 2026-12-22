/// What git looks at to decide whether content is text whose line endings it
/// may convert. Content can be supplied in pieces.
struct TextStatistics {
    /// Number of CRLF pairs.
    private(set) var crlf = 0
    private var loneCR = 0
    private var nul = 0
    private var printable = 0
    private var nonPrintable = 0
    /// The last byte seen was a CR whose successor is not known yet.
    private var hasPendingCR = false
    private var lastByte: UInt8 = 0

    init() {}

    init(_ bytes: [UInt8]) {
        bytes.withSpan { add($0) }
    }

    mutating func add(_ bytes: Span<UInt8>) {
        for index in bytes.indices {
            let byte = bytes[index]
            if hasPendingCR {
                hasPendingCR = false
                if byte == 0x0A {
                    crlf += 1
                    lastByte = byte
                    continue
                }
                loneCR += 1
            }
            switch byte {
            case 0x0D: hasPendingCR = true
            case 0x0A: break
            case 0:
                nul += 1
                nonPrintable += 1
            // Backspace, tab, form feed and escape are at home in text.
            case 0x08, 0x09, 0x0C, 0x1B: printable += 1
            case 0..<0x20, 0x7F: nonPrintable += 1
            default: printable += 1
            }
            lastByte = byte
        }
    }

    /// git's test for content it must not convert (`convert_is_binary`).
    var isBinary: Bool {
        if hasPendingCR || loneCR > 0 || nul > 0 { return true }
        // A trailing DOS end-of-file mark does not count against the content.
        return (printable >> 7) < nonPrintable - (lastByte == 0x1A ? 1 : 0)
    }
}

/// Turns CRLF line endings into LF, one piece of content at a time.
struct LineEndingNormalizer {
    /// A CR was held back until the byte after it is known.
    private var holdsCR = false

    mutating func append(_ bytes: Span<UInt8>, to output: inout [UInt8]) {
        for index in bytes.indices {
            let byte = bytes[index]
            if holdsCR {
                holdsCR = false
                if byte != 0x0A { output.append(0x0D) }
            }
            if byte == 0x0D {
                holdsCR = true
            } else {
                output.append(byte)
            }
        }
    }

    /// Call once after the last piece.
    mutating func finish(into output: inout [UInt8]) {
        if holdsCR { output.append(0x0D) }
        holdsCR = false
    }
}
