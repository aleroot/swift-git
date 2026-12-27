import Foundation

extension Repository {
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
