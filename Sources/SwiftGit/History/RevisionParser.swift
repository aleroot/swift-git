/// Resolves revision expressions to object IDs: names (`main`, `HEAD`, `v1.0`),
/// full or abbreviated IDs, and the suffixes `~N`, `^N`, `^{type}`, `@{upstream}`
/// and `<revision>:<path>`.
struct RevisionParser {
    let objects: any ObjectStore
    let references: any ReferenceStore
    let algorithm: HashAlgorithm
    /// Maps a full branch name to the full name of its upstream branch.
    let upstream: (String) -> String?

    func resolve(_ expression: String) throws(GitError) -> ObjectID {
        do {
            return try parse(expression)
        } catch GitError.objectNotFound, GitError.referenceNotFound, GitError.unexpectedObjectType {
            throw GitError.invalidRevision(expression)
        }
    }

    private func parse(_ expression: String) throws(GitError) -> ObjectID {
        // `revision:path` names a file or directory inside a tree.
        if let colon = expression.firstIndex(of: ":"), colon != expression.startIndex {
            let tree = try objects.peel(try parse(String(expression[..<colon])), to: .tree)
            let path = String(expression[expression.index(after: colon)...])
            if path.isEmpty { return tree }
            guard let entry = try SnapshotDiffer(objects: objects, algorithm: algorithm).entry(at: path, in: tree)
            else {
                throw GitError.invalidRevision(expression)
            }
            return entry.id
        }

        let characters = Array(expression)
        var index = 0
        var depth = 0
        // The name runs up to the first `^` or `~` outside an `@{...}`; other braces, as in a
        // branch called `foo{bar`, belong to the name.
        while index < characters.count, depth > 0 || (characters[index] != "^" && characters[index] != "~") {
            if characters[index] == "{", index > 0, characters[index - 1] == "@" { depth += 1 }
            if characters[index] == "}", depth > 0 { depth -= 1 }
            index += 1
        }
        var id = try resolveName(String(characters[..<index]), in: expression)

        func number() -> Int? {
            var digits = ""
            while index < characters.count, characters[index].isNumber {
                digits.append(characters[index])
                index += 1
            }
            return Int(digits)
        }

        while index < characters.count {
            let operation = characters[index]
            index += 1
            if operation == "~" {
                for _ in 0..<(number() ?? 1) { id = try parent(of: id, number: 1, in: expression) }
            } else if operation == "^", index < characters.count, characters[index] == "{" {
                guard let close = characters[index...].firstIndex(of: "}") else {
                    throw GitError.invalidRevision(expression)
                }
                let kind = String(characters[(index + 1)..<close])
                index = close + 1
                if kind.isEmpty {
                    while try objects.object(id).type == .tag { id = try objects.tag(id).targetID }
                } else if let type = ObjectType(rawValue: kind) {
                    id = try objects.peel(id, to: type)
                } else {
                    throw GitError.invalidRevision(expression)
                }
            } else if operation == "^" {
                id = try parent(of: id, number: number() ?? 1, in: expression)
            } else {
                throw GitError.invalidRevision(expression)
            }
        }
        return id
    }

    /// `number` 0 is the commit itself, 1 the first parent, and so on.
    private func parent(of id: ObjectID, number: Int, in expression: String) throws(GitError) -> ObjectID {
        // Almost always a commit already: only a tag has to be peeled first.
        var commit = id
        var node: CommitNode
        do throws(GitError) {
            node = try objects.node(id)
        } catch {
            guard case .unexpectedObjectType = error else { throw error }
            commit = try objects.peel(id, to: .commit)
            node = try objects.node(commit)
        }
        if number == 0 { return commit }
        guard number <= node.parentIDs.count else { throw GitError.invalidRevision(expression) }
        return node.parentIDs[number - 1]
    }

    private func resolveName(_ text: String, in expression: String) throws(GitError) -> ObjectID {
        var name = text
        var wantsUpstream = false
        for suffix in ["@{upstream}", "@{u}"] where name.lowercased().hasSuffix(suffix) {
            name.removeLast(suffix.count)
            wantsUpstream = true
        }
        if name.isEmpty || name == "@" { name = "HEAD" }

        if wantsUpstream {
            for candidate in Self.candidates(for: name) {
                guard let branch = try references.resolve(candidate) else { continue }
                guard let tracked = upstream(branch.name), let id = try references.resolve(tracked)?.id else { break }
                return id
            }
            throw GitError.invalidRevision(expression)
        }

        if let id = ObjectID(hex: name), id.byteCount == algorithm.byteCount { return id }
        for candidate in Self.candidates(for: name) {
            if let id = try references.resolve(candidate)?.id { return id }
        }
        if let prefix = ObjectIDPrefix(name) { return try objects.resolve(prefix) }
        throw GitError.invalidRevision(expression)
    }

    /// The reference names git tries for a short name, in order.
    private static func candidates(for name: String) -> [String] {
        // Only `refs/…` and pseudo-references such as `HEAD` or `MERGE_HEAD` are used verbatim.
        let isVerbatim = name.hasPrefix("refs/") || name.allSatisfy { $0.isUppercase || $0 == "_" }
        return (isVerbatim ? [name] : []) + [
            "refs/\(name)", "refs/tags/\(name)", "refs/heads/\(name)", "refs/remotes/\(name)",
            "refs/remotes/\(name)/HEAD",
        ]
    }
}
