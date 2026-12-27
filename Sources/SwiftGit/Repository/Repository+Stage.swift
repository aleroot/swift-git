import Foundation

extension Repository {
    /// Stage a working change. Unhashed untracked files are read at call time.
    /// Pass the patch's change to require the exact contents shown in a preview.
    public func stage(_ change: FileChange) throws(GitError) {
        try stage([change])
    }

    /// Stage only this run of lines. Leave the executable bit and other edits alone.
    public func stage(_ block: RestoreBlock) throws(GitError) {
        try stage([block.change], block: block)
    }

    /// Stage a set of distinct paths in a single index transaction.
    public func stage(_ changes: [FileChange]) throws(GitError) {
        try stage(changes, block: nil)
    }

    func editIndex(_ body: (GitIndex) throws(GitError) -> [GitIndex.Edit]) throws(GitError) {
        try Cancellation.check()
        let path = try Self.physical(layout.gitDirectory) + "/index"
        let lock = try AtomicFile(path, lock: true)
        let original = try AtomicFile.original(at: path)
        let index = try readIndex()
        try index.validateForRestore(algorithm: objectFormat)
        let edits = try body(index).sorted { pathPrecedes($0.path, $1.path) }
        guard !edits.isEmpty else { return }
        var seen = Set<String>()
        for edit in edits {
            guard seen.insert(edit.path).inserted else { throw .unsupported("duplicate path: \(edit.path)") }
            for slash in edit.path.utf8.indices where edit.path.utf8[slash] == 47 {
                if seen.contains(String(decoding: edit.path.utf8[..<slash], as: UTF8.self)) {
                    throw .unsupported("overlapping paths")
                }
            }
        }
        try index.write(edits, to: lock, algorithm: objectFormat)
        try lock.publish(replacing: original)
    }

    func writableObjects() throws(GitError) -> LooseObjectStore {
        LooseObjectStore(directory: try Self.physical(layout.commonDirectory) + "/objects", algorithm: objectFormat)
    }

    private func stage(_ changes: [FileChange], block: RestoreBlock?) throws(GitError) {
        guard !changes.isEmpty else { return }
        let config = configuration()
        guard let (directory, filter) = workingTree(config) else { throw .bareRepository }
        let root = try Self.physical(directory)
        let store = try writableObjects()
        try editIndex { (index) throws(GitError) in
            var edits = [GitIndex.Edit]()
            for change in changes {
                try Cancellation.check()
                let name = change.path
                try Self.validate(name)
                guard change.oldPath == nil, change.kind != .conflicted,
                    change.old == nil || change.old?.mode.kind == .blob,
                    change.new == nil || (change.new?.source == .workingTree && change.new?.mode.kind == .blob)
                else { throw .unsupported("expected an unstaged regular file: \(name)") }
                let range = try index.check(name, expected: change.old)
                let path = root + "/" + name
                let original = try AtomicFile.original(at: path)
                var replacement: FileVersion?
                if let new = change.new {
                    guard let original, original.st_size <= Inflater.maximumSize,
                        FileDescriptor(opening: path, flags: O_NOFOLLOW_ANY) != nil,
                        config.bool("core", "filemode") == false
                            || (original.st_mode & 0o100 != 0) == (new.mode == .executable)
                    else { throw .staleChange(path: name) }
                    if change.old == nil, try isIgnored(name) { throw .unsupported("ignored path: \(name)") }
                    let attributes = filter.attributes.attributes(of: name)
                    guard attributes["filter"] == nil, attributes["working-tree-encoding"] == nil else {
                        throw .unsupported("clean filter for \(name)")
                    }
                    guard
                        let bytes = try filter.content(
                            ofFileAt: path, path: name, noFollow: true, indexed: { change.old?.id }),
                        let after = try AtomicFile.original(at: path), AtomicFile.matches(after, original)
                    else { throw .staleChange(path: name) }
                    if let reviewed = new.id,
                        ObjectHasher.id(of: .blob, content: bytes, algorithm: objectFormat) != reviewed
                    {
                        throw .staleChange(path: name)
                    }
                    let id: ObjectID
                    var mode = new.mode
                    if let block, let old = change.old, let baseID = old.id {
                        let base = try checkedBlob(baseID)
                        let before = RestoreBlock.bytes(block.oldLines, in: base.span)
                        let selected = RestoreBlock.bytes(block.newLines, in: bytes.span)
                        id = try store.writeBlob(
                            prefix: base.span.extracting(..<before.lowerBound),
                            replacement: bytes.span.extracting(selected),
                            suffix: base.span.extracting(before.upperBound...))
                        mode = old.mode
                    } else {
                        id = try store.write(bytes, as: .blob)
                    }
                    replacement = FileVersion(mode: mode, id: id, source: .objectDatabase)
                } else if original != nil || change.old == nil {
                    throw .staleChange(path: name)
                }
                edits.append(.init(path: name, positions: range, replacement: replacement))
            }
            return edits
        }
    }

    /// Whether ignore rules exclude this path if untracked. Includes ignored parent directories.
    public func isIgnored(_ path: String, isDirectory: Bool = false) throws(GitError) -> Bool {
        try Self.validate(path)
        guard let root = layout.workingDirectory else { throw .bareRepository }
        var matcher = ignoreMatcher(configuration())
        var base = ""
        for part in path.utf8.split(separator: 47) {
            matcher = matcher.adding(
                IgnoreFile(base: base, path: root + "/" + base + ".gitignore", foldsCase: matcher.foldsCase))
            base += String(decoding: part, as: UTF8.self)
            let parent = base.utf8.count < path.utf8.count
            if matcher.isIgnored(base, isDirectory: parent || isDirectory) { return true }
            if parent, FileSystem.status(of: root + "/" + base)?.kind == .symlink {
                throw .unsupported("symlink in path")
            }
            base += "/"
        }
        return false
    }
}
