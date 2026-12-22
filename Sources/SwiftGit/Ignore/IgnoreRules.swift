/// One line of a `.gitignore` file.
struct IgnoreRule: Sendable {
    let pattern: [UInt8]
    /// `!pattern`: re-includes what an earlier rule excluded.
    let isNegated: Bool
    /// `pattern/`: matches directories only.
    let directoryOnly: Bool
    /// Contains a slash: matched against the whole path relative to the file's directory,
    /// instead of against the last path component.
    let isAnchored: Bool
    private let shape: Shape
    /// `core.ignoreCase`, under which git matches patterns regardless of the case of ASCII letters.
    private let foldsCase: Bool

    /// Most rules are plain names or `*.extension`: those are compared without a glob.
    private enum Shape: Sendable {
        case literal
        /// `*` followed by a literal, matched against a name.
        case suffix
        case glob(Glob)
    }

    init?(line: Substring, foldsCase: Bool) {
        var text = Array(line.utf8)
        if text.last == 0x0D { text.removeLast() }
        // Trailing spaces are ignored unless escaped.
        while text.last == 0x20, !(text.count >= 2 && text[text.count - 2] == UInt8(ascii: "\\")) { text.removeLast() }
        guard let first = text.first, first != UInt8(ascii: "#") else { return nil }

        isNegated = first == UInt8(ascii: "!")
        if isNegated { text.removeFirst() }
        directoryOnly = text.last == UInt8(ascii: "/")
        if directoryOnly { text.removeLast() }
        let isAnchored = text.contains(UInt8(ascii: "/"))
        if text.first == UInt8(ascii: "/") { text.removeFirst() }
        guard !text.isEmpty else { return nil }

        pattern = text
        self.isAnchored = isAnchored
        self.foldsCase = foldsCase
        let isSpecial: (UInt8) -> Bool = { "*?[\\".utf8.contains($0) }
        if !text.contains(where: isSpecial) {
            shape = .literal
        } else if !isAnchored, text[0] == UInt8(ascii: "*"), !text.dropFirst().contains(where: isSpecial) {
            shape = .suffix
        } else {
            // Only a pattern with a slash is matched against a path, where `*` stops at slashes.
            shape = .glob(Glob(text, isPathname: isAnchored, foldsCase: foldsCase))
        }
    }

    /// - Parameters:
    ///   - path: path relative to the directory of the file that holds the rule.
    ///   - name: last component of `path`.
    func matches(path: Span<UInt8>, name: Span<UInt8>, isDirectory: Bool) -> Bool {
        if directoryOnly, !isDirectory { return false }
        let subject = isAnchored ? path : name
        switch shape {
        case .literal:
            return pattern.withSpan { ASCII.equal(subject, $0, foldingCase: foldsCase) }
        case .suffix:
            guard subject.count >= pattern.count - 1 else { return false }
            let tail = subject.extracting((subject.count - pattern.count + 1)...)
            return pattern.withSpan { ASCII.equal(tail, $0.extracting(1...), foldingCase: foldsCase) }
        case .glob(let glob):
            return glob.matches(subject)
        }
    }
}

/// The rules of one ignore file, applying to paths below `base`.
struct IgnoreFile: Sendable {
    /// Repository-relative directory with a trailing slash; empty for the root.
    let base: String
    let rules: [IgnoreRule]
    fileprivate let baseLength: Int

    init(base: String, text: String, foldsCase: Bool = false) {
        self.base = base
        baseLength = base.utf8.count
        rules = text.withoutByteOrderMark.split(whereSeparator: \.isNewline).compactMap {
            IgnoreRule(line: $0, foldsCase: foldsCase)
        }
    }

    init?(base: String, path: String, foldsCase: Bool) {
        guard let text = FileSystem.text(of: path) else { return nil }
        self.init(base: base, text: text, foldsCase: foldsCase)
        if rules.isEmpty { return nil }
    }
}

/// Decides whether an untracked path is ignored, given the ignore files that
/// apply to it. Files are ordered from lowest to highest precedence; within a
/// file the last matching rule wins.
struct IgnoreMatcher: Sendable {
    private(set) var files: [IgnoreFile]
    /// `core.ignoreCase`: what the rules of every file added later are compiled with.
    let foldsCase: Bool

    init(files: [IgnoreFile] = [], foldsCase: Bool = false) {
        self.files = files
        self.foldsCase = foldsCase
    }

    /// Returns a matcher that also honours the `.gitignore` of a deeper directory.
    func adding(_ file: IgnoreFile?) -> IgnoreMatcher {
        guard let file else { return self }
        return IgnoreMatcher(files: files + [file], foldsCase: foldsCase)
    }

    /// - Parameter path: repository-relative path, without a trailing slash.
    func isIgnored(_ path: Span<UInt8>, isDirectory: Bool) -> Bool {
        guard !files.isEmpty else { return false }
        let nameStart = path.lastIndex(of: 0x2F).map { $0 + 1 } ?? 0
        let name = path.extracting(nameStart...)
        // A file only speaks for what lies below its own directory.
        for file in files.reversed() where file.baseLength <= nameStart {
            let relative = path.extracting(file.baseLength...)
            for rule in file.rules.reversed() where rule.matches(path: relative, name: name, isDirectory: isDirectory) {
                return !rule.isNegated
            }
        }
        return false
    }

    func isIgnored(_ path: String, isDirectory: Bool) -> Bool {
        path.withSpan { isIgnored($0, isDirectory: isDirectory) }
    }
}
