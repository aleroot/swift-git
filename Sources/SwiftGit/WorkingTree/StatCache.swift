import Foundation
import Synchronization

/// Remembers the blob ID of working tree files whose content had to be read.
///
/// The index vouches for a file as long as its size and timestamps are the ones git recorded.
/// Once a file is edited that stops, and the only way to tell whether (and how) it differs is to
/// hash it: git does so on every `git status` until the file is staged. This cache keeps the
/// answer for as long as the file's `lstat` data stays the same, so that asking again about a
/// working tree full of edited files costs no more than asking about a clean one.
final class StatCache: Sendable {
    /// Everything the ID of a file's blob depends on, short of the content itself.
    struct Signature: Hashable, Sendable {
        let size: Int64
        let modificationSeconds: Int64
        let modificationNanoseconds: Int64
        let changeSeconds: Int64
        let changeNanoseconds: Int64
        let inode: UInt64
        /// How the content is converted before it is hashed.
        let conversion: WorkingTreeFilter.Conversion
        /// The staged blob, which decides whether CRLF line endings are kept.
        let indexed: ObjectID?

        init(_ status: FileSystem.Status, conversion: WorkingTreeFilter.Conversion, indexed: ObjectID?) {
            size = status.size
            modificationSeconds = status.modificationSeconds
            modificationNanoseconds = status.modificationNanoseconds
            changeSeconds = status.changeSeconds
            changeNanoseconds = status.changeNanoseconds
            inode = status.inode
            self.conversion = conversion
            // Only a guess about line endings looks at the staged blob.
            self.indexed = conversion.filter == .lineEndings(guessed: true) ? indexed : nil
        }
    }

    private struct Entry: Sendable {
        let signature: Signature
        let id: ObjectID
    }

    private let entries = Mutex<[String: Entry]>([:])
    private static let capacity = 8192
    /// A file modified this recently may be modified again without its timestamps moving on
    /// (two seconds is the coarsest timestamp of any file system in use), so it is not trusted.
    private static let settlingSeconds: Int64 = 2

    /// The current time in the clock file timestamps are taken from.
    static func now() -> Int64 {
        var time = timespec()
        clock_gettime(CLOCK_REALTIME, &time)
        return Int64(time.tv_sec)
    }

    func id(of path: String, signature: Signature) -> ObjectID? {
        entries.withLock { entries in
            guard let entry = entries[path], entry.signature == signature else { return nil }
            return entry.id
        }
    }

    /// Records that the file at `path` hashed to `id`.
    /// - Parameter readAt: `now()` as of just before the file was read.
    func insert(_ id: ObjectID, for path: String, signature: Signature, readAt: Int64) {
        let settled = readAt - Self.settlingSeconds
        guard signature.modificationSeconds < settled, signature.changeSeconds < settled else { return }
        entries.withLock { entries in
            if entries.count >= Self.capacity { entries.removeAll(keepingCapacity: true) }
            entries[path] = Entry(signature: signature, id: id)
        }
    }

    func removeAll() {
        entries.withLock { $0 = [:] }
    }
}
