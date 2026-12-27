import Foundation

public struct ReflogEntry: Sendable, Hashable {
    public let oldID: ObjectID
    public let newID: ObjectID
    public let committer: Signature
    public let message: String
}

extension Signature {
    func gitIdentity() throws(GitError) -> String {
        guard !name.isEmpty, !email.isEmpty, timestamp >= 0, (-1439...1439).contains(timeZoneOffsetMinutes),
            !(name + email).unicodeScalars.contains(where: { $0.value < 32 || $0 == "<" || $0 == ">" })
        else { throw .unsupported("invalid git signature") }
        let minutes = abs(timeZoneOffsetMinutes)
        let zone = (timeZoneOffsetMinutes < 0 ? "-" : "+") + String(format: "%02d%02d", minutes / 60, minutes % 60)
        return "\(name) <\(email)> \(timestamp) \(zone)"
    }
}

extension Repository {
    /// Newest entries first. Use HEAD or a full reference such as refs/heads/main.
    public func reflog(_ reference: String = "HEAD", limit: Int = 100) throws(GitError) -> [ReflogEntry] {
        try Self.validate(reference)
        guard reference == "HEAD" || reference.hasPrefix("refs/") else { throw .invalidRevision(reference) }
        let directory = reference == "HEAD" ? layout.gitDirectory : layout.commonDirectory
        let path = try Self.physical(directory) + "/logs/" + reference
        guard limit > 0, let stamp = try AtomicFile.original(at: path), stamp.st_size > 0 else { return [] }
        guard FileDescriptor(opening: path, flags: O_NOFOLLOW_ANY) != nil else { throw .io(path: path, code: errno) }
        let file = try MappedFile(path: path)
        var end = file.count
        var entries = [ReflogEntry]()
        let width = objectFormat.byteCount * 2
        while end > 0 && entries.count < limit {
            try Cancellation.check()
            if file.byte(at: end - 1) == 10 { end -= 1 }
            var start = end
            while start > 0 && file.byte(at: start - 1) != 10 { start -= 1 }
            let body = start + 2 * width + 2
            let tab = body < end ? file.firstIndex(of: 9, in: body..<end) ?? end : end
            guard body < tab, file.byte(at: start + width) == 32, file.byte(at: body - 1) == 32,
                let old = ObjectID(hex: file.pointer(to: start..<(start + width)).span),
                let new = ObjectID(hex: file.pointer(to: (start + width + 1)..<(body - 1)).span),
                let committer = Signature(parsing: file.pointer(to: body..<tab).span)
            else { throw .corrupted("invalid reflog: \(reference)") }
            let message = String(decoding: file.pointer(to: min(end, tab + 1)..<end), as: UTF8.self)
            entries.append(ReflogEntry(oldID: old, newID: new, committer: committer, message: message))
            end = start
        }
        return entries
    }

    /// Commit the entire index without altering working files. Supports initial, ordinary
    /// and detached unsigned commits. Fails when signing or commit hooks are required.
    @discardableResult
    public func createCommit(
        message: String, author: Signature, committer: Signature? = nil
    ) throws(GitError) -> ObjectID {
        try Cancellation.check()
        guard layout.workingDirectory != nil else { throw .bareRepository }
        let git = try Self.physical(layout.gitDirectory)
        let common = try Self.physical(layout.commonDirectory)
        let config = configuration()
        guard config.bool("commit", "gpgsign") != true, config.string("core", "hookspath") == nil,
            state() == .none, FileSystem.status(of: git + "/sequencer") == nil
        else { throw .unsupported("commit requires signing, custom hooks or operation in progress") }
        for hook in ["pre-commit", "prepare-commit-msg", "commit-msg", "post-commit", "reference-transaction"] {
            if access(common + "/hooks/" + hook, X_OK) == 0 { throw .unsupported("commit hook: \(hook)") }
        }
        let indexLock = try AtomicFile(git + "/index", lock: true)
        let stamp = try AtomicFile.original(at: git + "/index")
        let index = try readIndex()
        try index.validateForRestore(algorithm: objectFormat)
        guard let head = try references.reference(named: "HEAD") else { throw .referenceNotFound("HEAD") }
        let ref: String
        let parent: ObjectID?
        switch head.target {
        case .direct(let id):
            ref = "HEAD"
            parent = id
        case .symbolic(let name):
            try Self.validateBranch(name)
            ref = name
            switch try references.reference(named: name)?.target {
            case nil: parent = nil
            case .direct(let id): parent = id
            case .symbolic: throw .unsupported("symbolic branch")
            }
        }
        let writer = try writableObjects()
        let tree = try writer.writeTree(index, objects: objects)
        if let parent {
            guard try objects.node(parent).treeID != tree else { throw .unsupported("nothing staged") }
        } else if index.count == 0 {
            throw .unsupported("nothing staged")
        }
        let signer = committer ?? author
        let id = try writer.writeCommit(
            tree: tree, parents: parent.map { [$0] } ?? [], message: message,
            author: author, committer: signer)
        try indexLock.validate(replacing: stamp)
        guard try references.reference(named: "HEAD") == head else { throw .staleChange(path: "HEAD") }
        let subject = String(message.prefix { !$0.isNewline })
        try publishReference(
            ref, replacing: parent, with: id, signer: signer, message: "commit: " + subject, logHead: true)
        return id
    }

    /// Checkout and branch creation can run without an identity. Only log them when configured.
    func configuredSigner() -> Signature? {
        let config = configuration()
        guard config.bool("core", "logallrefupdates") != false,
            let name = config.string("user", "name"), let email = config.string("user", "email")
        else { return nil }
        let date = Date()
        return Signature(
            name: name, email: email, timestamp: Int64(date.timeIntervalSince1970),
            timeZoneOffsetMinutes: TimeZone.current.secondsFromGMT(for: date) / 60)
    }

    func publishReference(
        _ ref: String, replacing old: ObjectID?, with id: ObjectID, signer: Signature?,
        message: String, logHead: Bool
    ) throws(GitError) {
        try Self.validate(ref)
        let git = try Self.physical(layout.gitDirectory)
        let common = try Self.physical(layout.commonDirectory)
        // A symbolic checkout writes two reflogs. Keep HEAD stable while updating its branch.
        let headLock: AtomicFile?
        if logHead && ref != "HEAD" {
            headLock = try AtomicFile(git + "/HEAD", lock: true)
            guard try references.reference(named: "HEAD")?.target == .symbolic(ref) else {
                throw .staleChange(path: "HEAD")
            }
        } else {
            headLock = nil
        }
        let base = ref == "HEAD" ? git : common
        let path = base + "/" + ref
        try Self.ensureDirectory(FileSystem.parent(of: path), below: base)
        let lock = try AtomicFile(path, lock: true, creationMode: 0o644)
        let original = try AtomicFile.original(at: path)
        if old == nil && original != nil { throw .staleChange(path: ref) }
        guard try references.reference(named: ref)?.target == old.map(Reference.Target.direct) else {
            throw .staleChange(path: ref)
        }
        let bytes = Array((id.hex + "\n").utf8)
        try lock.write(bytes.span)
        guard let signer else {
            try lock.publish(replacing: original, synchronize: true)
            return
        }
        let previous = old ?? ObjectID(zeroOfByteCount: objectFormat.byteCount)
        let summary = message.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let line = Array("\(previous.hex) \(id.hex) \(try signer.gitIdentity())\t\(summary)\n".utf8)
        let logs = try FileTransaction(root: git, git: git)
        defer { logs.cleanUp() }
        var entries = [(base, ref)]
        if logHead && ref != "HEAD" { entries.append((git, "HEAD")) }
        for (root, name) in entries {
            let log = root + "/logs/" + name
            try Self.ensureDirectory(FileSystem.parent(of: log), below: root)
            try logs.append(line, to: log)
        }
        do throws(GitError) {
            try logs.apply()
            try headLock?.validate(replacing: nil)
            try lock.publish(replacing: original, synchronize: true)
        } catch {
            try logs.undo()
            throw error
        }
    }
}

extension LooseObjectStore {
    func writeTree(_ index: GitIndex, objects: any ObjectStore) throws(GitError) -> ObjectID {
        func directory(_ range: Range<Int>, prefix: Int, node: Int?) throws(GitError) -> ObjectID {
            try StackGuard.check()
            if let cached = index.cacheTreeID(of: node, entryCount: range.count),
                try objects.header(cached)?.type == .tree
            {
                return cached
            }
            var bytes = [UInt8]()
            var cursor = index.children(of: range, prefixLength: prefix)
            while let child = cursor.next() {
                try Cancellation.check()
                let i = child.range.lowerBound
                let mode: FileMode
                let id: ObjectID
                try Repository.validate(String(decoding: child.name, as: UTF8.self))
                if child.isDirectory {
                    mode = .tree
                    id = try directory(
                        child.range, prefix: prefix + child.name.count + 1,
                        node: index.cacheTreeNode(named: child.name, in: node))
                } else {
                    guard child.range.count == 1, index.stage(i) == 0, !index.isIntentToAdd(i),
                        !index.skipsWorkingTree(i)
                    else { throw .unsupported("unmerged or special index entry") }
                    mode = index.mode(i)
                    id = index.id(i)
                    if mode != .gitlink, try objects.header(id)?.type != .blob { throw .objectNotFound(id.hex) }
                }
                bytes += String(mode.rawValue, radix: 8).utf8
                bytes.append(32)
                bytes.append(contentsOf: child.name)
                bytes.append(0)
                bytes += id.bytes
            }
            return try write(bytes, as: .tree)
        }
        return try directory(0..<index.count, prefix: 0, node: index.cacheTreeRoot)
    }

    func writeCommit(
        tree: ObjectID, parents: [ObjectID], message: String, author: Signature,
        committer: Signature
    ) throws(GitError) -> ObjectID {
        guard !message.utf8.contains(0), message.contains(where: { !$0.isWhitespace }) else {
            throw .unsupported("invalid commit message")
        }
        var text = "tree \(tree.hex)\n"
        for parent in parents { text += "parent \(parent.hex)\n" }
        text += "author \(try author.gitIdentity())\ncommitter \(try committer.gitIdentity())\n\n"
        text += message
        if !message.hasSuffix("\n") { text += "\n" }
        return try write(Array(text.utf8), as: .commit)
    }
}
