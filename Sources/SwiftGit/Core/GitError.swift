import Darwin

/// Every failure the library can report. All throwing APIs use `throws(GitError)`.
public enum GitError: Error, Sendable, Hashable, CustomStringConvertible {
    /// No repository was found at or above the given path.
    case notARepository(path: String)
    /// The operation needs a working tree but the repository is bare.
    case bareRepository
    /// No object with this ID (or abbreviation) exists.
    case objectNotFound(String)
    /// An abbreviated ID matches more than one object.
    case ambiguousObjectID(String)
    /// The object exists but is not of the requested type.
    case unexpectedObjectType(id: ObjectID, expected: ObjectType, actual: ObjectType)
    /// No reference with this name exists.
    case referenceNotFound(String)
    /// A revision expression (`HEAD~2`, `main^{tree}`, ...) could not be resolved.
    case invalidRevision(String)
    /// On-disk data does not follow the git format.
    case corrupted(String)
    /// Valid git data that this library does not read yet.
    case unsupported(String)
    /// A selected branch moved or a file differs from the version required for a write.
    case staleChange(path: String)
    /// A system call failed; `code` is the `errno` value.
    case io(path: String, code: Int32)
    /// The task that made the call was cancelled before the call finished. Nothing it had
    /// computed is kept: calling again starts over.
    case cancelled

    /// The system does not let this process read the file.
    var isAccessDenied: Bool {
        if case .io(_, let code) = self { return code == EACCES || code == EPERM }
        return false
    }

    public var description: String {
        switch self {
        case .notARepository(let path): "not a git repository: \(path)"
        case .bareRepository: "operation requires a working tree"
        case .objectNotFound(let id): "object not found: \(id)"
        case .ambiguousObjectID(let id): "ambiguous object id: \(id)"
        case .unexpectedObjectType(let id, let expected, let actual):
            "object \(id) is a \(actual.rawValue), expected a \(expected.rawValue)"
        case .referenceNotFound(let name): "reference not found: \(name)"
        case .invalidRevision(let spec): "invalid revision: \(spec)"
        case .corrupted(let detail): "corrupted repository data: \(detail)"
        case .unsupported(let detail): "unsupported: \(detail)"
        case .staleChange(let path): "change is out of date: \(path)"
        case .io(let path, let code): "I/O error \(code) at \(path)"
        case .cancelled: "cancelled"
        }
    }
}
