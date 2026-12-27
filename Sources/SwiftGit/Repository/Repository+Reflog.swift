import Foundation

public struct ReflogEntry: Sendable, Hashable {
    public let oldID: ObjectID
    public let newID: ObjectID
    public let committer: Signature
    public let message: String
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
}
