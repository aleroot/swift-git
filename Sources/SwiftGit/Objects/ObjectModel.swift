/// The four kinds of object git stores.
public enum ObjectType: String, Sendable, Hashable, CaseIterable {
    case commit, tree, blob, tag

    /// The type spelled by `name`, as in the header of an object or of a tag.
    init?(name: Span<UInt8>) {
        if name.equals("commit") {
            self = .commit
        } else if name.equals("tree") {
            self = .tree
        } else if name.equals("blob") {
            self = .blob
        } else if name.equals("tag") {
            self = .tag
        } else {
            return nil
        }
    }
}

/// An object as stored: its type and uncompressed content.
public struct RawObject: Sendable, Hashable {
    public let type: ObjectType
    public let data: [UInt8]

    public init(type: ObjectType, data: [UInt8]) {
        self.type = type
        self.data = data
    }
}

/// What is known about an object without reading its content.
public struct ObjectHeader: Sendable, Hashable {
    public let type: ObjectType
    /// Length of the content in bytes.
    public let size: Int
}

/// The type and permission bits git records for a tree or index entry.
public struct FileMode: RawRepresentable, Hashable, Sendable, CustomStringConvertible {
    public enum Kind: Sendable, Hashable {
        case tree, blob, symlink, gitlink
    }

    public let rawValue: UInt32

    public init(rawValue: UInt32) {
        self.rawValue = rawValue
    }

    public static let tree = FileMode(rawValue: 0o040000)
    public static let blob = FileMode(rawValue: 0o100644)
    public static let executable = FileMode(rawValue: 0o100755)
    public static let symlink = FileMode(rawValue: 0o120000)
    /// A submodule: the entry names a commit in another repository.
    public static let gitlink = FileMode(rawValue: 0o160000)

    public var kind: Kind {
        switch rawValue & 0o170000 {
        case 0o040000: .tree
        case 0o120000: .symlink
        case 0o160000: .gitlink
        default: .blob
        }
    }

    public var isExecutable: Bool { kind == .blob && rawValue & 0o100 != 0 }

    /// Six octal digits, as printed in patches (`100644`).
    public var description: String {
        let digits = String(rawValue, radix: 8)
        return String(repeating: "0", count: max(0, 6 - digits.count)) + digits
    }
}

/// Author or committer identity with its timestamp.
public struct Signature: Sendable, Hashable {
    public let name: String
    public let email: String
    /// Seconds since the Unix epoch.
    public let timestamp: Int64
    /// Offset of the author's time zone from UTC, in minutes.
    public let timeZoneOffsetMinutes: Int

    public init(name: String, email: String, timestamp: Int64, timeZoneOffsetMinutes: Int) {
        self.name = name
        self.email = email
        self.timestamp = timestamp
        self.timeZoneOffsetMinutes = timeZoneOffsetMinutes
    }

    /// Parses `Name <email> 1700000000 +0100`.
    init?(parsing bytes: Span<UInt8>) {
        guard let open = bytes.firstIndex(of: 0x3C), let close = bytes.lastIndex(of: 0x3E), open < close else {
            return nil
        }
        var nameEnd = open
        while nameEnd > 0, bytes[nameEnd - 1] == 0x20 { nameEnd -= 1 }
        var nameStart = 0
        while nameStart < nameEnd, bytes[nameStart] == 0x20 { nameStart += 1 }
        name = bytes.extracting(nameStart..<nameEnd).text
        email = bytes.extracting((open + 1)..<close).text

        var position = close + 1
        timestamp = Self.integer(in: bytes, at: &position)
        let zone = Self.integer(in: bytes, at: &position)
        let magnitude = abs(zone)
        timeZoneOffsetMinutes = Int((zone < 0 ? -1 : 1) * (magnitude / 100 * 60 + magnitude % 100))
    }

    /// The timestamp of a signature line, without decoding the identity before it.
    static func timestamp(in bytes: Span<UInt8>) -> Int64 {
        guard let close = bytes.lastIndex(of: 0x3E) else { return 0 }
        var position = close + 1
        return integer(in: bytes, at: &position)
    }

    /// Reads an optionally signed decimal number after any spaces; 0 when there is none.
    private static func integer(in bytes: Span<UInt8>, at position: inout Int) -> Int64 {
        while position < bytes.count, bytes[position] == 0x20 { position += 1 }
        var isNegative = false
        if position < bytes.count, bytes[position] == 0x2D || bytes[position] == 0x2B {
            isNegative = bytes[position] == 0x2D
            position += 1
        }
        var value: Int64 = 0
        while position < bytes.count, bytes[position] >= 0x30, bytes[position] <= 0x39, value < Int64.max / 16 {
            value = value * 10 + Int64(bytes[position] - 0x30)
            position += 1
        }
        return isNegative ? -value : value
    }
}

extension StringProtocol {
    func trimmingWhitespace() -> String {
        var view = self[...]
        while let first = view.first, first.isWhitespace { view = view.dropFirst() }
        while let last = view.last, last.isWhitespace { view = view.dropLast() }
        return String(view)
    }
}
