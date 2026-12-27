import Darwin
import Synchronization

/// A named pointer to an object (`refs/heads/main`) or to another reference (`HEAD`).
public struct Reference: Sendable, Hashable {
    public enum Target: Sendable, Hashable {
        case direct(ObjectID)
        case symbolic(String)
    }

    public let name: String
    public let target: Target

    public init(name: String, target: Target) {
        self.name = name
        self.target = target
    }
}

/// Read access to a reference back end. `FilesReferenceStore` is the classic
/// loose + packed layout; a reftable reader would be another conformance.
protocol ReferenceStore: Sendable {
    /// Exact spelling is required before writing a symbolic HEAD.
    func localBranchTip(named name: String) throws(GitError) -> ObjectID?
    func reference(named name: String) throws(GitError) -> Reference?
    /// All references whose name starts with `prefix` (which must start with `refs/`), sorted by name.
    func references(withPrefix prefix: String) throws(GitError) -> [Reference]
}

extension ReferenceStore {
    /// Follows symbolic references from `name`.
    /// - Returns: the final reference name and the object it points at (`nil`
    ///   for a branch that has no commit yet), or `nil` when `name` does not exist.
    func resolve(_ name: String) throws(GitError) -> (name: String, id: ObjectID?)? {
        var current = name
        for depth in 0..<8 {
            guard let reference = try reference(named: current) else {
                return depth == 0 ? nil : (current, nil)
            }
            switch reference.target {
            case .direct(let id): return (current, id)
            case .symbolic(let target): current = target
            }
        }
        throw GitError.corrupted("symbolic reference loop at \(name)")
    }
}

/// References stored as files under the git directory, with `packed-refs` as fallback.
final class FilesReferenceStore: ReferenceStore {
    private let gitDirectory: String
    private let commonDirectory: String

    private struct PackedReferences: Sendable {
        var stamp: Int64 = -1
        var byName: [String: ObjectID] = [:]
    }

    private let packed = Mutex(PackedReferences())

    /// - Parameters:
    ///   - gitDirectory: holds the per-worktree references (`HEAD`, `MERGE_HEAD`, …).
    ///   - commonDirectory: holds the shared references; equal to `gitDirectory` outside linked worktrees.
    init(gitDirectory: String, commonDirectory: String) {
        self.gitDirectory = gitDirectory
        self.commonDirectory = commonDirectory
    }

    func localBranchTip(named name: String) throws(GitError) -> ObjectID? {
        guard name.hasPrefix("refs/heads/"), Self.isSafe(name) else { return nil }
        if let reference = try loose(named: name, in: commonDirectory) {
            // A case-insensitive volume can open "Main" when the ref on disk is "main".
            // Writing the wrong spelling would break HEAD when the branch is packed.
            guard case .direct(let id) = reference.target,
                let actual = realpath(FileSystem.join(commonDirectory, name), nil)
            else { return nil }
            defer { free(actual) }
            guard String(cString: actual).utf8.suffix(name.utf8.count + 1).elementsEqual(("/" + name).utf8)
            else { return nil }
            return id
        }
        let packed = packedReferences()
        guard let index = packed.index(forKey: name), packed[index].key.utf8.elementsEqual(name.utf8) else {
            return nil
        }
        return packed[index].value
    }

    func reference(named name: String) throws(GitError) -> Reference? {
        guard Self.isSafe(name) else { return nil }
        if let loose = try loose(named: name, in: directory(for: name)) { return loose }
        return packedReferences()[name].map { Reference(name: name, target: .direct($0)) }
    }

    func references(withPrefix prefix: String) throws(GitError) -> [Reference] {
        guard prefix.hasPrefix("refs/"), Self.isSafe(prefix) else { return [] }
        var byName: [String: Reference] = [:]
        var broken: Set<String> = []
        // Loose references override packed ones. They are read first: git packs a reference
        // before it deletes the file, so one that is gone by now is in `packed-refs` after.
        let directory = prefix.hasSuffix("/") ? String(prefix.dropLast()) : FileSystem.parent(of: prefix)
        collectLoose(under: directory, prefix: prefix, into: &byName, broken: &broken)
        for (name, id) in packedReferences()
        where name.hasPrefix(prefix) && byName[name] == nil && !broken.contains(name) {
            byName[name] = Reference(name: name, target: .direct(id))
        }
        return byName.values.sorted { pathPrecedes($0.name, $1.name) }
    }

    private func collectLoose(
        under directory: String, prefix: String, into result: inout [String: Reference], broken: inout Set<String>
    ) {
        for entry in FileSystem.entries(of: FileSystem.join(commonDirectory, directory)) {
            let name = FileSystem.join(directory, entry.name)
            switch entry.kind {
            case .directory:
                collectLoose(under: name, prefix: prefix, into: &result, broken: &broken)
            case .file where name.hasPrefix(prefix) && !name.hasSuffix(".lock"):
                // Like git, a listing skips a broken reference, whatever `packed-refs` has for it.
                do {
                    if let reference = try loose(named: name, in: commonDirectory) { result[name] = reference }
                } catch {
                    broken.insert(name)
                }
            default:
                break
            }
        }
    }

    /// - Returns: `nil` when there is no such file. A file that names neither an object nor
    ///   a reference is broken, not missing: git refuses to use it, and so does this.
    private func loose(named name: String, in directory: String) throws(GitError) -> Reference? {
        let bytes: [UInt8]?
        do throws(GitError) {
            bytes = try FileSystem.contents(of: FileSystem.join(directory, name))
        } catch {
            // A file that exists but may not be read is an error: `packed-refs` may hold an older
            // value. Anything else, such as a name too long for a file, is no reference.
            if error.isAccessDenied { throw error }
            return nil
        }
        guard let bytes else { return nil }
        let content = String(decoding: bytes, as: UTF8.self).trimmingWhitespace()
        if content.hasPrefix("ref:") {
            return Reference(name: name, target: .symbolic(content.dropFirst(4).trimmingWhitespace()))
        }
        // An ID may be followed by more after whitespace, as in `FETCH_HEAD`.
        let word = content.prefix { !$0.isWhitespace }
        guard let id = ObjectID(hex: String(word)) else { throw GitError.corrupted("broken reference \(name)") }
        return Reference(name: name, target: .direct(id))
    }

    /// `packed-refs`, re-parsed only when the file changes.
    private func packedReferences() -> [String: ObjectID] {
        let path = FileSystem.join(commonDirectory, "packed-refs")
        guard let status = FileSystem.status(of: path) else { return [:] }
        let stamp = (status.modificationSeconds &* 1_000_000_000 &+ status.modificationNanoseconds) ^ status.size
        if let cached = packed.withLock({ $0.stamp == stamp ? $0.byName : nil }) { return cached }

        var byName: [String: ObjectID] = [:]
        for line in (FileSystem.text(of: path) ?? "").split(whereSeparator: \.isNewline) {
            // `#` lines are headers, `^` lines are peeled tag targets.
            guard let first = line.first, first != "#", first != "^",
                let space = line.firstIndex(of: " "),
                let id = ObjectID(hex: String(line[..<space]))
            else { continue }
            byName[String(line[line.index(after: space)...])] = id
        }
        packed.withLock { $0 = PackedReferences(stamp: stamp, byName: byName) }
        return byName
    }

    /// Pseudo-references and a few `refs/` namespaces belong to the worktree, the rest is shared.
    private func directory(for name: String) -> String {
        let perWorktree =
            !name.hasPrefix("refs/")
            || name.hasPrefix("refs/bisect/")
            || name.hasPrefix("refs/worktree/")
            || name.hasPrefix("refs/rewritten/")
        return perWorktree ? gitDirectory : commonDirectory
    }

    /// Rejects names that could escape the git directory.
    private static func isSafe(_ name: String) -> Bool {
        !name.isEmpty && !name.hasPrefix("/") && !name.contains("..") && !name.utf8.contains(0)
    }
}
