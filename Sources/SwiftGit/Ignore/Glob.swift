/// A compiled glob pattern with the semantics of git's `wildmatch`: `?` and `[...]` match one
/// byte, `*` any run of bytes, and in path mode none of them matches `/` except `**` standing
/// for whole directories (`**/name`, `dir/**`, `a/**/b`).
///
/// The pattern is compiled once into elements. Matching then advances a set of text positions
/// through them, all alternatives at the same time, so its cost is bounded by pattern length
/// times text length whatever the pattern: no input makes it backtrack.
struct Glob: Sendable {
    private enum Element: Sendable {
        /// One byte equal to this one, compared after case folding when the glob folds case.
        case byte(UInt8)
        /// One byte in the set at this index.
        case set(Int)
        case star(crossesSlash: Bool)
        /// `**/` at the start of the pattern or after a slash: nothing, or any number of
        /// whole directories.
        case directories
    }

    /// `nil` when the pattern is malformed, which matches nothing.
    private let elements: [Element]?
    private let sets: [ByteSet]
    private let foldsCase: Bool

    /// - Parameters:
    ///   - isPathname: `*`, `?` and sets stop at `/` (git's `WM_PATHNAME`).
    ///   - foldsCase: ASCII letters match regardless of case (git's `WM_CASEFOLD`).
    init(_ pattern: [UInt8], isPathname: Bool, foldsCase: Bool) {
        var parser = Parser(pattern: pattern, isPathname: isPathname, foldsCase: foldsCase)
        elements = parser.parse()
        sets = parser.sets
        self.foldsCase = foldsCase
    }

    func matches(_ text: Span<UInt8>) -> Bool {
        guard let elements else { return false }
        // Most texts already differ from most patterns in their first byte.
        if case .byte(let first) = elements.first {
            guard !text.isEmpty, (foldsCase ? ASCII.lowercased(text[0]) : text[0]) == first else { return false }
        }
        // One bit per position in the text, from "nothing consumed" to "all consumed".
        let wordCount = text.count / 64 + 1
        return withUnsafeTemporaryAllocation(of: UInt64.self, capacity: wordCount * 2) { storage in
            storage.initialize(repeating: 0)
            var current = storage.extracting(..<wordCount)
            var next = storage.extracting(wordCount...)
            current[0] = 1
            for element in elements {
                var reached = next.mutableSpan
                guard advance(element, text, from: current.span, to: &reached) else { return false }
                swap(&current, &next)
                next.update(repeating: 0)
            }
            return current[text.count >> 6] >> UInt64(text.count & 63) & 1 == 1
        }
    }

    /// Computes the positions reachable from `current` by matching `element`; `false` when
    /// there are none.
    private func advance(
        _ element: Element, _ text: Span<UInt8>, from current: Span<UInt64>, to next: inout MutableSpan<UInt64>
    ) -> Bool {
        @inline(__always) func mark(_ position: Int, _ next: inout MutableSpan<UInt64>) {
            next[position >> 6] |= 1 << UInt64(position & 63)
        }
        var isAny = false
        /// The last position a star has reached so far.
        var covered = -1

        for word in 0..<current.count {
            var bits = current[word]
            while bits != 0 {
                let position = word << 6 | bits.trailingZeroBitCount
                bits &= bits &- 1
                switch element {
                case .byte(let expected):
                    guard position < text.count else { continue }
                    let byte = foldsCase ? ASCII.lowercased(text[position]) : text[position]
                    if byte == expected {
                        mark(position + 1, &next)
                        isAny = true
                    }
                case .set(let index):
                    if position < text.count, sets[index].contains(text[position]) {
                        mark(position + 1, &next)
                        isAny = true
                    }
                case .star(let crossesSlash):
                    isAny = true
                    if crossesSlash {
                        for end in position...text.count { mark(end, &next) }
                        return true
                    }
                    // Up to the next slash. A starting point inside a stretch that is already
                    // covered ends at the same slash.
                    if position <= covered { continue }
                    var end = position
                    while true {
                        mark(end, &next)
                        if end == text.count || text[end] == 0x2F { break }
                        end += 1
                    }
                    covered = end
                case .directories:
                    mark(position, &next)
                    var slash = position
                    while slash < text.count {
                        if text[slash] == 0x2F { mark(slash + 1, &next) }
                        slash += 1
                    }
                    return true
                }
            }
        }
        return isAny
    }

    /// 256 bits, one per byte value.
    private struct ByteSet: Sendable {
        private var words: (UInt64, UInt64, UInt64, UInt64) = (0, 0, 0, 0)

        @inline(__always)
        func contains(_ byte: UInt8) -> Bool {
            let word: UInt64 =
                switch byte >> 6 {
                case 0: words.0
                case 1: words.1
                case 2: words.2
                default: words.3
                }
            return word >> UInt64(byte & 63) & 1 == 1
        }

        mutating func insert(_ byte: UInt8) {
            let bit: UInt64 = 1 << UInt64(byte & 63)
            switch byte >> 6 {
            case 0: words.0 |= bit
            case 1: words.1 |= bit
            case 2: words.2 |= bit
            default: words.3 |= bit
            }
        }
    }

    // MARK: Compiling

    private struct Parser {
        let pattern: [UInt8]
        let isPathname: Bool
        let foldsCase: Bool
        var sets: [ByteSet] = []
        private var position = 0

        init(pattern: [UInt8], isPathname: Bool, foldsCase: Bool) {
            self.pattern = pattern
            self.isPathname = isPathname
            self.foldsCase = foldsCase
        }

        private func peek(_ offset: Int = 0) -> UInt8? {
            position + offset < pattern.count ? pattern[position + offset] : nil
        }

        mutating func parse() -> [Element]? {
            var elements: [Element] = []
            while let byte = peek() {
                switch byte {
                case UInt8(ascii: "\\"):
                    // The next byte stands for itself, and keeps its case even when folding.
                    guard let escaped = peek(1) else { return nil }
                    elements.append(.byte(escaped))
                    position += 2
                case UInt8(ascii: "?"):
                    elements.append(.set(anyByte()))
                    position += 1
                case UInt8(ascii: "*"):
                    elements.append(star())
                case UInt8(ascii: "["):
                    position += 1
                    guard let set = set() else { return nil }
                    elements.append(.set(set))
                default:
                    elements.append(.byte(foldsCase ? ASCII.lowercased(byte) : byte))
                    position += 1
                }
            }
            return elements
        }

        /// Index of the set of every byte `?` matches.
        private mutating func anyByte() -> Int {
            var set = ByteSet()
            for byte in UInt8.min...UInt8.max where !(isPathname && byte == 0x2F) { set.insert(byte) }
            sets.append(set)
            return sets.count - 1
        }

        /// A run of asterisks. Two or more that stand where a directory name could, between
        /// slashes or the ends of the pattern, cross directory boundaries.
        private mutating func star() -> Element {
            let start = position
            while peek() == UInt8(ascii: "*") { position += 1 }
            guard isPathname else { return .star(crossesSlash: true) }
            let isAfterSlash = start == 0 || pattern[start - 1] == 0x2F
            let next = peek()
            let isBeforeSlash = next == nil || next == 0x2F || (next == UInt8(ascii: "\\") && peek(1) == 0x2F)
            guard position - start >= 2, isAfterSlash, isBeforeSlash else { return .star(crossesSlash: false) }
            if next == 0x2F {
                position += 1
                return .directories
            }
            return .star(crossesSlash: true)
        }

        /// The members of a bracket expression, `position` being just past its `[`.
        /// `nil` when it is not closed or names a character class that does not exist.
        private mutating func set() -> Int? {
            var isNegated = false
            if peek() == UInt8(ascii: "!") || peek() == UInt8(ascii: "^") {
                isNegated = true
                position += 1
            }
            /// The bytes that match, as the text is compared: lowercased first when folding.
            var members = ByteSet()
            // The first member may be `]`; after that `]` closes the set.
            var isFirst = true
            /// The single byte the previous member was: what a range can start from.
            var previous: UInt8?
            while true {
                guard var member = peek() else { return nil }
                if member == UInt8(ascii: "]"), !isFirst { break }
                isFirst = false

                if member == UInt8(ascii: "["), peek(1) == UInt8(ascii: ":"), let name = className() {
                    // A name between `[:` and `:]`.
                    guard let isMember = ASCII.membership(ofClass: name, foldingCase: foldsCase) else { return nil }
                    for byte in UInt8.min...UInt8.max where isMember(byte) { members.insert(byte) }
                    previous = nil
                    continue
                }
                if member == UInt8(ascii: "-"), let low = previous, let after = peek(1), after != UInt8(ascii: "]") {
                    position += 1
                    var high = after
                    if high == UInt8(ascii: "\\") {
                        guard let escaped = peek(1) else { return nil }
                        high = escaped
                        position += 1
                    }
                    position += 1
                    if low <= high {
                        for byte in low...high { members.insert(byte) }
                        // A folded text byte is also looked for among the capitals of a range.
                        if foldsCase {
                            for byte in low...high where ASCII.isUpper(byte) { members.insert(byte | 0x20) }
                        }
                    }
                    previous = nil
                    continue
                }
                if member == UInt8(ascii: "\\") {
                    guard let escaped = peek(1) else { return nil }
                    member = escaped
                    position += 1
                }
                members.insert(member)
                previous = member
                position += 1
            }
            position += 1

            var set = ByteSet()
            for byte in UInt8.min...UInt8.max {
                if isPathname, byte == 0x2F { continue }
                if members.contains(foldsCase ? ASCII.lowercased(byte) : byte) != isNegated { set.insert(byte) }
            }
            sets.append(set)
            return sets.count - 1
        }

        /// The class name at `position`, which is at `[:`, when the next `]` ends a `:]`;
        /// moves past it. Otherwise the `[` is an ordinary member and nothing moves.
        private mutating func className() -> String? {
            var end = position + 2
            while end < pattern.count, pattern[end] != UInt8(ascii: "]") { end += 1 }
            guard end < pattern.count, end - 1 >= position + 2, pattern[end - 1] == UInt8(ascii: ":") else {
                return nil
            }
            let name = String(decoding: pattern[(position + 2)..<(end - 1)], as: UTF8.self)
            position = end + 1
            return name
        }
    }
}

/// Character classes of the C locale, which is what git's patterns are defined over.
enum ASCII {
    @inline(__always) static func isUpper(_ byte: UInt8) -> Bool { byte >= 0x41 && byte <= 0x5A }
    @inline(__always) static func isLower(_ byte: UInt8) -> Bool { byte >= 0x61 && byte <= 0x7A }
    @inline(__always) static func isDigit(_ byte: UInt8) -> Bool { byte >= 0x30 && byte <= 0x39 }

    /// Lowercases ASCII letters only, which is how git compares names when `core.ignoreCase` is set.
    @inline(__always) static func lowercased(_ byte: UInt8) -> UInt8 { isUpper(byte) ? byte | 0x20 : byte }

    /// Whether two byte strings are equal, optionally regardless of the case of ASCII letters.
    static func equal(_ lhs: Span<UInt8>, _ rhs: Span<UInt8>, foldingCase: Bool) -> Bool {
        guard foldingCase else { return lhs.equals(rhs) }
        guard lhs.count == rhs.count else { return false }
        for index in lhs.indices where lowercased(lhs[index]) != lowercased(rhs[index]) { return false }
        return true
    }

    /// Whether a byte belongs to the POSIX class called `name` (`alpha`, `digit`, ...);
    /// `nil` when there is no such class.
    /// - Parameter foldingCase: text is lowercased before it is compared, so `upper` has to
    ///   accept lowercase letters to match anything at all.
    static func membership(ofClass name: String, foldingCase: Bool) -> ((UInt8) -> Bool)? {
        func isAlpha(_ byte: UInt8) -> Bool { isUpper(byte) || isLower(byte) }
        func isGraph(_ byte: UInt8) -> Bool { byte > 0x20 && byte < 0x7F }
        return switch name {
        case "alnum": { isAlpha($0) || isDigit($0) }
        case "alpha": isAlpha
        case "blank": { $0 == 0x20 || $0 == 0x09 }
        case "cntrl": { $0 < 0x20 || $0 == 0x7F }
        case "digit": isDigit
        case "graph": isGraph
        case "lower": isLower
        case "print": { isGraph($0) || $0 == 0x20 }
        case "punct": { isGraph($0) && !isAlpha($0) && !isDigit($0) }
        case "space": { $0 == 0x20 || ($0 >= 0x09 && $0 <= 0x0D) }
        case "upper": { isUpper($0) || (foldingCase && isLower($0)) }
        case "xdigit": { isDigit($0) || ($0 >= 0x41 && $0 <= 0x46) || ($0 >= 0x61 && $0 <= 0x66) }
        default: nil
        }
    }
}
