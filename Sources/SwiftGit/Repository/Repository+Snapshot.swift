import Foundation

/// A temporary baseline for a single working tree. Release the last reference to remove its private blobs.
public final class RepositorySnapshot: Sendable {
    public let head: Head
    fileprivate let git: String
    fileprivate let paths: [String]
    fileprivate let store: LooseObjectStore
    fileprivate let baseline: SnapshotState
    fileprivate let id = UUID()

    fileprivate init(head: Head, git: String, paths: [String], store: LooseObjectStore, baseline: SnapshotState) {
        self.head = head
        self.git = git
        self.paths = paths
        self.store = store
        self.baseline = baseline
    }

    deinit { try? FileManager.default.removeItem(atPath: store.directory) }
}

/// Differences in file contents and staging since the baseline, including concurrent edits.
public struct SessionChanges: Sendable, Hashable {
    public let workingTree: [FileChange]
    public let index: [FileChange]
    fileprivate let baseline: UUID
}

private struct SnapshotState {
    var workingTree = [String: FileChange]()
    var index = [String: FileChange]()

    // Both maps describe deviations from the same commit, so one missing side means HEAD.
    static func compare(_ before: [String: FileChange], _ after: [String: FileChange]) -> [FileChange] {
        Set(before.keys).union(after.keys).sorted(by: pathPrecedes).compactMap { path in
            let a = before[path], b = after[path]
            let old = a == nil ? b?.old : a?.new
            let new = b == nil ? a?.old : b?.new
            return FileChange(path: path, old: old, new: new)
        }
    }
}

extension Repository {
    /// Capture staged and working changes, including nonignored untracked regular files.
    /// Empty paths cover the repository. No Git reference or index entry is written.
    public func snapshot(paths: [String] = []) throws(GitError) -> RepositorySnapshot {
        guard layout.workingDirectory != nil else { throw .bareRepository }
        let git = try Self.physical(layout.gitDirectory)
        let head = try head()
        let folder = try Self.physical(FileManager.default.temporaryDirectory.path) + "/swiftgit-" + UUID().uuidString
        guard mkdir(folder, 0o700) == 0 else { throw .io(path: folder, code: errno) }
        let store = LooseObjectStore(directory: folder, algorithm: objectFormat)
        do throws(GitError) {
            let state = try snapshotState(paths: paths, head: head, storing: store)
            return RepositorySnapshot(head: head, git: git, paths: paths, store: store, baseline: state)
        } catch {
            try? FileManager.default.removeItem(atPath: folder)
            throw error
        }
    }

    private func snapshotState(
        paths: [String], head: Head, storing store: LooseObjectStore?
    ) throws(GitError) -> SnapshotState {
        guard state() == .none, try self.head() == head else { throw .staleChange(path: "HEAD") }
        var options = DiffOptions()
        options.detectRenames = false
        options.paths = paths
        let config = configuration()
        guard let (directory, filter) = workingTree(config) else { throw .bareRepository }
        let root = try Self.physical(directory)
        var result = SnapshotState()
        for change in try changes(.staged, options: options) {
            guard result.index.updateValue(change, forKey: change.path) == nil else {
                throw .unsupported("ambiguous path")
            }
        }
        for var change in try changes(.workingTree(), options: options) {
            let name = change.path
            try Self.validate(name)
            guard change.kind != .conflicted, change.old == nil || change.old?.mode.kind == .blob,
                change.new == nil || change.new?.mode.kind == .blob
            else { throw .unsupported("snapshot of \(name)") }
            try validateCheckout(name, config: config, filter: filter)
            if let new = change.new, new.source == .workingTree {
                let path = root + "/" + name
                guard let stamp = try AtomicFile.original(at: path), stamp.st_size <= Inflater.maximumSize,
                    FileDescriptor(opening: path, flags: O_NOFOLLOW_ANY) != nil,
                    let bytes = try FileSystem.contents(of: path, noFollow: true),
                    let after = try AtomicFile.original(at: path), AtomicFile.matches(stamp, after)
                else { throw .staleChange(path: name) }
                let id = ObjectHasher.id(of: .blob, content: bytes, algorithm: objectFormat)
                guard new.id == nil || new.id == id else { throw .staleChange(path: name) }
                if let store { _ = try store.write(bytes, as: .blob) }
                change.new = FileVersion(mode: new.mode, id: id, source: store == nil ? .workingTree : .objectDatabase)
            }
            guard result.workingTree.updateValue(change, forKey: name) == nil else {
                throw .unsupported("ambiguous path")
            }
        }
        guard try self.head() == head else { throw .staleChange(path: "HEAD") }
        return result
    }

    public func changes(since snapshot: RepositorySnapshot) throws(GitError) -> SessionChanges {
        guard try Self.physical(layout.gitDirectory) == snapshot.git else { throw .staleChange(path: "HEAD") }
        let now = try snapshotState(paths: snapshot.paths, head: snapshot.head, storing: nil)
        return SessionChanges(
            workingTree: SnapshotState.compare(snapshot.baseline.workingTree, now.workingTree),
            index: SnapshotState.compare(snapshot.baseline.index, now.index), baseline: snapshot.id)
    }

    /// Diff working contents against the private baseline, including pre-existing edits.
    public func diff(since snapshot: RepositorySnapshot, options: DiffOptions = DiffOptions()) throws(GitError) -> Diff
    {
        let changes = try changes(since: snapshot).workingTree.filter(options.includes)
        return try buildDiff(changes, options: options, refreshIDs: true, snapshot: snapshot.store)
    }

    /// Restore only after reviewing the full session delta. Reject a moved HEAD or a later edit.
    public func restore(_ snapshot: RepositorySnapshot, verifying reviewed: SessionChanges) throws(GitError) {
        guard let root = layout.workingDirectory else { throw .bareRepository }
        let git = try Self.physical(layout.gitDirectory)
        let lock = try AtomicFile(git + "/index", lock: true)
        let stamp = try AtomicFile.original(at: git + "/index")
        let index = try readIndex()
        try index.validateForRestore(algorithm: objectFormat)
        guard try changes(since: snapshot) == reviewed else { throw .staleChange(path: "session") }
        let checkout = try FileTransaction(root: Self.physical(root), git: git)
        defer { checkout.cleanUp() }
        let trust = configuration().bool("core", "filemode") ?? true
        for change in reviewed.workingTree {
            try Self.validate(change.path)
            guard let reverse = FileChange(path: change.path, old: change.new, new: change.old) else { continue }
            try checkout.prepare(reverse, repository: self, trustMode: trust, snapshot: snapshot.store)
        }
        var edits = [GitIndex.Edit]()
        for change in reviewed.index {
            let range = try index.check(change.path, expected: change.new)
            if let id = change.old?.id { _ = try checkedBlob(id) }
            edits.append(.init(path: change.path, positions: range, replacement: change.old))
        }
        if !edits.isEmpty {
            try checkout.prepareIndex(
                index, edits: edits, path: git + "/index", original: stamp, algorithm: objectFormat)
        }
        try lock.validate(replacing: stamp)
        do throws(GitError) {
            try checkout.apply()
            try lock.validate(replacing: nil)
            guard try head() == snapshot.head else { throw .staleChange(path: "HEAD") }
        } catch {
            try checkout.undo()
            throw error
        }
        statCache.removeAll()
    }
}
