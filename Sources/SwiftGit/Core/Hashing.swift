import CryptoKit
import Foundation

/// The hash function a repository names its objects with (`extensions.objectFormat`).
public enum HashAlgorithm: String, Sendable, Hashable {
    case sha1
    case sha256

    public var byteCount: Int {
        switch self {
        case .sha1: 20
        case .sha256: 32
        }
    }

    var hexCount: Int { byteCount * 2 }
}

/// An incremental hash computation. The only place that touches a hash implementation:
/// CryptoKit, which uses the processor's SHA instructions. It cannot be copied, and is used up by
/// `finalize`: a digest that goes on after it was read is a mistake the compiler catches.
struct Digest: ~Copyable {
    private enum State {
        case sha1(Insecure.SHA1)
        case sha256(SHA256)
    }

    private var state: State

    init(_ algorithm: HashAlgorithm) {
        switch algorithm {
        case .sha1: state = .sha1(Insecure.SHA1())
        case .sha256: state = .sha256(SHA256())
        }
    }

    mutating func update(_ bytes: Span<UInt8>) {
        bytes.withUnsafeBytes { bytes in
            switch state {
            case .sha1(var hasher):
                hasher.update(bufferPointer: bytes)
                state = .sha1(hasher)
            case .sha256(var hasher):
                hasher.update(bufferPointer: bytes)
                state = .sha256(hasher)
            }
        }
    }

    /// Calls `body` with the bytes of the finished digest.
    consuming func finalize<Result>(_ body: (Span<UInt8>) -> Result) -> Result {
        func lend(_ digest: some CryptoKit.Digest) -> Result {
            digest.withUnsafeBytes { body($0.bindMemory(to: UInt8.self).span) }
        }
        return switch state {
        case .sha1(let hasher): lend(hasher.finalize())
        case .sha256(let hasher): lend(hasher.finalize())
        }
    }
}

/// Computes git object names: `hash("<type> <size>\0" + content)`. The content
/// can be supplied in pieces, so large files are never held in memory.
struct ObjectHasher: ~Copyable {
    private var digest: Digest

    /// - Parameter size: length of the content that will be supplied.
    init(type: ObjectType, size: Int, algorithm: HashAlgorithm) {
        digest = Digest(algorithm)
        "\(type.rawValue) \(size)\0".withSpan { digest.update($0) }
    }

    mutating func update(_ bytes: Span<UInt8>) {
        digest.update(bytes)
    }

    consuming func finalize() -> ObjectID {
        digest.finalize(ObjectID.init)
    }

    /// Name of an object with the given type and content.
    static func id(of type: ObjectType, content: [UInt8], algorithm: HashAlgorithm) -> ObjectID {
        var hasher = ObjectHasher(type: type, size: content.count, algorithm: algorithm)
        content.withSpan { hasher.update($0) }
        return hasher.finalize()
    }
}
