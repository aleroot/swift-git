import Darwin

/// Reads configuration files together with the files they include.
struct ConfigLoader: Sendable {
    /// What `~/` stands for; `nil` when nothing outside the repository is to be looked up there.
    let homeDirectory: String?
    /// The git directory of the working tree, which `includeIf` conditions are about.
    let gitDirectory: String

    /// git gives up at this depth, which only files that include each other reach.
    private static let maximumDepth = 10

    /// The configuration in the file at `path`; `nil` when there is none.
    func load(_ path: String, depth: Int = 0) -> GitConfig? {
        guard depth <= Self.maximumDepth, let text = FileSystem.text(of: path) else { return nil }
        let directory = FileSystem.parent(of: path)
        return GitConfig(parsing: text) { condition, target in
            if let condition, !holds(condition, in: directory) { return nil }
            guard let target = expandingHome(target) else { return nil }
            return load(FileSystem.absolute(target, relativeTo: directory), depth: depth + 1)
        }
    }

    /// `path` with a leading `~/` replaced; `nil` when the home directory is not known.
    private func expandingHome(_ path: String) -> String? {
        guard path.hasPrefix("~/") else { return path }
        return homeDirectory.map { FileSystem.join($0, String(path.dropFirst(2))) }
    }

    /// Whether an `includeIf` condition is met. Conditions of a kind not known here are not, as
    /// in git; `hasconfig` is one of them.
    private func holds(_ condition: String, in directory: String) -> Bool {
        guard let colon = condition.firstIndex(of: ":") else { return false }
        let pattern = String(condition[condition.index(after: colon)...])
        switch condition[..<colon] {
        case "gitdir": return isGitDirectory(pattern, in: directory, foldsCase: false)
        case "gitdir/i": return isGitDirectory(pattern, in: directory, foldsCase: true)
        case "onbranch": return isOnBranch(pattern)
        default: return false
        }
    }

    private func isGitDirectory(_ pattern: String, in directory: String, foldsCase: Bool) -> Bool {
        // A pattern may start with a real directory, which is compared by its resolved name.
        var base = "", rest = pattern
        if pattern.hasPrefix("~/") {
            guard let homeDirectory else { return false }
            (base, rest) = (homeDirectory, String(pattern.dropFirst(1)))
        } else if pattern.hasPrefix("./") {
            (base, rest) = (directory, String(pattern.dropFirst(1)))
        } else if !pattern.hasPrefix("/") {
            rest = "**/" + pattern
        }
        if rest.hasSuffix("/") { rest += "**" }
        let resolvedBase = Self.escaped(Self.resolved(base))
        return Self.matches(resolvedBase + rest, Self.resolved(gitDirectory), foldsCase: foldsCase)
            || Self.matches(resolvedBase + rest, gitDirectory, foldsCase: foldsCase)
    }

    private func isOnBranch(_ pattern: String) -> Bool {
        guard let head = FileSystem.text(of: FileSystem.join(gitDirectory, "HEAD"))?.trimmingWhitespace(),
            head.hasPrefix("ref:")
        else { return false }
        let name = head.dropFirst(4).trimmingWhitespace()
        guard name.hasPrefix("refs/heads/") else { return false }
        return Self.matches(
            pattern.hasSuffix("/") ? pattern + "**" : pattern, String(name.dropFirst("refs/heads/".count)),
            foldsCase: false)
    }

    private static func matches(_ pattern: String, _ text: String, foldsCase: Bool) -> Bool {
        let glob = Glob(Array(pattern.utf8), isPathname: true, foldsCase: foldsCase)
        return text.withSpan(glob.matches)
    }

    /// `path` as a pattern that matches only itself.
    private static func escaped(_ path: String) -> String {
        path.reduce(into: "") { result, character in
            if "*?[\\".contains(character) { result.append("\\") }
            result.append(character)
        }
    }

    /// `path` without symbolic links, or unchanged when it does not exist.
    private static func resolved(_ path: String) -> String {
        guard !path.isEmpty, let resolved = realpath(path, nil) else { return path }
        defer { free(resolved) }
        return String(cString: resolved)
    }
}
