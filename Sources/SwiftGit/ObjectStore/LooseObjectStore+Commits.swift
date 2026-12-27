import Foundation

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
