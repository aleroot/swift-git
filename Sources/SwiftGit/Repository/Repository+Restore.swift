import Foundation

/// Exactly one destination is changed by a restore.
public enum RestoreTarget: Sendable {
    /// Discard unstaged edits using the index. Keep the staged version.
    case workingTree
    /// Unstage using HEAD. Keep every working file, including newly added files.
    case index
}

extension Repository {
    /// Restores a reviewed file change. Pass an unstaged change for the working tree or
    /// a staged change for the index. A stale selection fails without replacing the destination.
    public func restore(_ change: FileChange, in target: RestoreTarget) throws(GitError) {
        try restore(change, block: nil, in: target)
    }

    /// Restores just the selected run of changed lines, preserving other edits byte for byte.
    public func restore(_ block: ChangeBlock, in target: RestoreTarget) throws(GitError) {
        try restore(block.change, block: block, in: target)
    }

    /// Restores a set of distinct paths in one transaction. An empty array is a no-op.
    /// Every change is verified before anything is written: a stale selection leaves the
    /// whole batch untouched. Pass unstaged changes for the working tree or staged changes
    /// for the index, exactly as for a single restore.
    public func restore(_ changes: [FileChange], in target: RestoreTarget) throws(GitError) {
        guard !changes.isEmpty else { return }
        try Cancellation.check()
        guard let root = layout.workingDirectory else { throw .bareRepository }
        let indexPath = FileSystem.join(try Self.physical(layout.gitDirectory), "index")
        // Serialize both destinations with Git. A working restore never publishes the lock file.
        let lock = try AtomicFile(indexPath, lock: true)
        let original = try AtomicFile.original(at: indexPath)
        let index = try readIndex()
        try index.validateForRestore(algorithm: objectFormat)
        switch target {
        case .workingTree:
            guard let original else { throw .staleChange(path: changes[0].path) }
            try restoreWorking(changes, root: root, lock: lock, index: index, indexStamp: original)
        case .index:
            try unstage(changes, index: index, lock: lock)
            try lock.publish(replacing: original)
        }
    }

    /// The checks every restored change must pass, shared by single and batch restores.
    private func validateRestore(_ change: FileChange) throws(GitError) {
        try Self.validate(change.path)
        if let source = change.oldPath { try Self.validate(source) }
        guard change.kind != .conflicted, change.kind != .untracked, change.kind != .typeChanged,
            (change.kind == .renamed) == (change.oldPath != nil)
        else { throw .unsupported("restore of \(change.kind.rawValue)") }
        for version in [change.old, change.new].compactMap({ $0 }) {
            guard version.mode == .blob || version.mode == .executable, version.id?.byteCount == objectFormat.byteCount
            else { throw .unsupported("restore requires a tracked regular file") }
        }
    }

    private func restore(_ change: FileChange, block: ChangeBlock?, in target: RestoreTarget) throws(GitError) {
        try Cancellation.check()
        guard let root = layout.workingDirectory else { throw .bareRepository }
        try validateRestore(change)
        let indexPath = FileSystem.join(try Self.physical(layout.gitDirectory), "index")
        // Serialize both destinations with Git. A working restore never publishes the lock file.
        let lock = try AtomicFile(indexPath, lock: true)
        let original = try AtomicFile.original(at: indexPath)
        let index = try readIndex()
        try index.validateForRestore(algorithm: objectFormat)
        switch target {
        case .workingTree:
            guard let original else { throw .staleChange(path: change.path) }
            _ = try index.check(change.path, expected: change.old)
            try restoreWorking(change, block: block, root: root, lock: lock, indexStamp: original)
        case .index:
            try unstage(change, block: block, index: index, lock: lock)
            try lock.publish(replacing: original)
        }
    }
    private func restoreWorking(
        _ change: FileChange, block: ChangeBlock?, root: String, lock: borrowing AtomicFile, indexStamp: stat
    ) throws(GitError) {
        let name = change.path
        guard let old = change.old, let id = old.id, change.oldPath == nil,
            change.new == nil || change.new?.source == .workingTree,
            FileChange(path: name, old: old, new: change.new) == change
        else { throw .unsupported("expected an unstaged change") }
        let path = FileSystem.join(try Self.physical(root), name)
        let creationMode: mode_t = old.mode == .executable ? 0o755 : 0o644
        let output = try AtomicFile(path, creationMode: change.new == nil ? creationMode : 0o600)
        let current = try AtomicFile.original(at: path)
        let config = configuration()
        guard let filter = workingTree(config)?.filter else { throw .bareRepository }
        try validateCheckout(name, config: config, filter: filter)
        var mode = current.map { $0.st_mode & 0o777 } ?? creationMode
        let trustsMode = config.bool("core", "filemode") ?? true
        if let current, let expected = change.new, let reviewed = expected.id {
            if trustsMode && (current.st_mode & 0o100 != 0) != (expected.mode == .executable) {
                throw .staleChange(path: name)
            }
            if let block {
                try writeBlock(block, base: id, reviewed: reviewed, path: path, size: Int(current.st_size), to: output)
            } else {
                var hash = ObjectHasher(type: .blob, size: Int(current.st_size), algorithm: objectFormat)
                guard try FileSystem.read(path, noFollow: true, { hash.update($0) }), hash.finalize() == reviewed else {
                    throw .staleChange(path: name)
                }
                let bytes = try checkedBlob(id)
                try output.write(bytes.span)
            }
        } else if current == nil && change.new == nil {
            let bytes = try checkedBlob(id)
            try output.write(bytes.span)
        } else {
            throw .staleChange(path: name)
        }
        if current != nil && block == nil && trustsMode && old.mode != change.new?.mode {
            mode = old.mode == .executable ? mode | ((mode & 0o444) >> 2) : mode & ~0o111
        }
        try lock.validate(replacing: indexStamp)
        try output.publish(replacing: current, mode: mode)
    }

    /// Hash the reviewed file and splice the replacement in one pass. Discard the temporary
    /// output if the hash differs. No working file or assembled result is held in memory.
    private func writeBlock(
        _ block: ChangeBlock, base id: ObjectID, reviewed: ObjectID, path: String, size: Int,
        to output: borrowing AtomicFile
    ) throws(GitError) {
        let base = try checkedBlob(id)
        let range = ChangeBlock.bytes(block.oldLines, in: base.span)
        var prefix = block.newLines.lowerBound, skip = block.newLines.count
        var inserted = false
        var hash = ObjectHasher(type: .blob, size: size, algorithm: objectFormat)
        let found = try FileSystem.read(path, noFollow: true) { (chunk) throws(GitError) in
            hash.update(chunk)
            let start = ChangeBlock.advance(&prefix, in: chunk)
            if start > 0 { try output.write(chunk.extracting(..<start)) }
            guard prefix == 0 else { return }
            if !inserted {
                try output.write(base.span.extracting(range))
                inserted = true
            }
            let end = ChangeBlock.advance(&skip, in: chunk, from: start)
            if end < chunk.count { try output.write(chunk.extracting(end...)) }
        }
        guard found, hash.finalize() == reviewed else { throw .staleChange(path: block.change.path) }
        if !inserted { try output.write(base.span.extracting(range)) }
    }

    private func unstage(
        _ change: FileChange, block: ChangeBlock?, index: GitIndex, lock: borrowing AtomicFile
    ) throws(GitError) {
        let tip = try head().commitID
        let tree = try tip.map { (id) throws(GitError) in try objects.peel(id, to: .tree) }
        func version(_ path: String) throws(GitError) -> FileVersion? {
            guard let tree, let entry = try differ.entry(at: path, in: tree) else { return nil }
            return FileVersion(mode: entry.mode, id: entry.id, source: .objectDatabase)
        }
        let edits = try unstageEdits(change, block: block, index: index, version: version)
        try index.write(edits, to: lock, algorithm: objectFormat)
        guard try head().commitID == tip else { throw .staleChange(path: change.path) }
    }

    /// Unstage a batch of distinct paths with one index write. The caller publishes the lock.
    private func unstage(
        _ changes: [FileChange], index: GitIndex, lock: borrowing AtomicFile
    ) throws(GitError) {
        let tip = try head().commitID
        let tree = try tip.map { (id) throws(GitError) in try objects.peel(id, to: .tree) }
        func version(_ path: String) throws(GitError) -> FileVersion? {
            guard let tree, let entry = try differ.entry(at: path, in: tree) else { return nil }
            return FileVersion(mode: entry.mode, id: entry.id, source: .objectDatabase)
        }
        var edits: [GitIndex.Edit] = []
        for change in changes {
            try Cancellation.check()
            try validateRestore(change)
            edits.append(contentsOf: try unstageEdits(change, block: nil, index: index, version: version))
        }
        edits.sort { pathPrecedes($0.path, $1.path) }
        try checkDistinctPaths(edits.map(\.path))
        try index.write(edits, to: lock, algorithm: objectFormat)
        guard try head().commitID == tip else { throw .staleChange(path: changes[0].path) }
    }

    /// Reject a repeated path or one contained in another selected directory, in either order.
    private func checkDistinctPaths(_ paths: [String]) throws(GitError) {
        var seen = Set<String>()
        for path in paths.sorted(by: pathPrecedes) {
            guard seen.insert(path).inserted else { throw .unsupported("duplicate path: \(path)") }
            for slash in path.utf8.indices where path.utf8[slash] == 47 {
                if seen.contains(String(decoding: path.utf8[..<slash], as: UTF8.self)) {
                    throw .unsupported("overlapping paths")
                }
            }
        }
    }

    /// The index edits that unstage one change, without writing or publishing them.
    private func unstageEdits(
        _ change: FileChange, block: ChangeBlock?, index: GitIndex,
        version: (String) throws(GitError) -> FileVersion?
    ) throws(GitError) -> [GitIndex.Edit] {
        let name = change.path
        let source = change.oldPath ?? name
        guard try version(source) == change.old else { throw .staleChange(path: source) }
        let range = try index.check(name, expected: change.new)
        if block == nil || change.new == nil, let id = change.old?.id {
            let object = try header(of: id)
            guard object.type == .blob else {
                throw .unexpectedObjectType(id: id, expected: .blob, actual: object.type)
            }
        }
        if change.kind == .renamed {
            guard block == nil, change.old != nil, change.new != nil, try version(name) == nil else {
                throw .unsupported("partial rename or occupied destination")
            }
            let previous = try index.check(source, expected: nil)
            return [
                .init(path: name, positions: range, replacement: nil),
                .init(path: source, positions: previous, replacement: change.old),
            ].sorted { pathPrecedes($0.path, $1.path) }
        } else {
            guard FileChange(path: name, old: change.old, new: change.new) == change else {
                throw .staleChange(path: name)
            }
            var replacement = change.old
            // Additions and deletions have one block that covers the whole file.
            if let block, let old = change.old?.id, let new = change.new?.id, let mode = change.new?.mode {
                let id = try restoredBlob(block, old: old, new: new)
                replacement = FileVersion(mode: mode, id: id, source: .objectDatabase)
            }
            return [.init(path: name, positions: range, replacement: replacement)]
        }
    }

    /// Restore a batch of working files: prepare every replacement first, then publish them
    /// together, rolling back if any publication fails. The index lock only serializes writers.
    private func restoreWorking(
        _ changes: [FileChange], root: String, lock: borrowing AtomicFile, index: GitIndex, indexStamp: stat
    ) throws(GitError) {
        let config = configuration()
        guard let filter = workingTree(config)?.filter else { throw .bareRepository }
        let trust = config.bool("core", "filemode") ?? true
        // Reject a repeated or directory-overlapping selection before preparing any file.
        try checkDistinctPaths(changes.map(\.path))
        let checkout = try FileTransaction(root: try Self.physical(root), git: try Self.physical(layout.gitDirectory))
        defer { checkout.cleanUp() }
        for change in changes {
            try Cancellation.check()
            try validateRestore(change)
            guard let old = change.old, old.id != nil, change.oldPath == nil,
                change.new == nil || change.new?.source == .workingTree,
                FileChange(path: change.path, old: old, new: change.new) == change
            else { throw .unsupported("expected an unstaged change") }
            _ = try index.check(change.path, expected: change.old)
            try validateCheckout(change.path, config: config, filter: filter)
            // The working file is the preimage; the index version is what goes back.
            guard let reverse = FileChange(path: change.path, old: change.new, new: change.old) else { continue }
            try checkout.prepare(reverse, repository: self, trustMode: trust)
        }
        try lock.validate(replacing: indexStamp)
        do throws(GitError) {
            try checkout.apply()
            try lock.validate(replacing: nil)
        } catch {
            try checkout.undo()
            throw error
        }
    }

    private func restoredBlob(_ block: ChangeBlock, old: ObjectID, new: ObjectID) throws(GitError) -> ObjectID {
        let base = try checkedBlob(old)
        let staged = try checkedBlob(new)
        let range = ChangeBlock.bytes(block.newLines, in: staged.span)
        let original = ChangeBlock.bytes(block.oldLines, in: base.span)
        if range.count == staged.count && original.count == base.count {
            return old
        }
        let prefix = staged.span.extracting(..<range.lowerBound)
        let replacement = base.span.extracting(original)
        let suffix = staged.span.extracting(range.upperBound...)
        let directory = FileSystem.join(try Self.physical(layout.commonDirectory), "objects")
        let store = LooseObjectStore(directory: directory, algorithm: objectFormat)
        return try store.writeBlob(prefix: prefix, replacement: replacement, suffix: suffix)
    }
}
