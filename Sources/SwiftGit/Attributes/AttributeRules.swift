import Synchronization

/// What a `.gitattributes` line says about one attribute. A path that no line
/// mentions the attribute for has no value at all ("unspecified").
enum AttributeValue: Sendable, Hashable {
    /// `name`
    case set
    /// `-name`
    case unset
    /// `name=value`
    case value(String)
}

/// One line of a `.gitattributes` file: a pattern and the attributes it assigns.
struct AttributeRule: Sendable {
    let pattern: IgnoreRule
    /// In file order. A `nil` value resets the attribute to unspecified (`!name`).
    let assignments: [(name: String, value: AttributeValue?)]

    init?(line: Substring, foldsCase: Bool) {
        let fields = line.split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "\r" })
        // Macro definitions (`[attr]name ...`) are not supported; only the built-in `binary` is.
        guard let first = fields.first, !first.hasPrefix("#"), !first.hasPrefix("[attr]"),
            let pattern = IgnoreRule(line: first, foldsCase: foldsCase),
            // Unlike ignore rules, attributes can be neither negated nor given to directories.
            !pattern.isNegated, !pattern.directoryOnly
        else { return nil }
        self.pattern = pattern

        var assignments: [(name: String, value: AttributeValue?)] = []
        for field in fields.dropFirst() {
            if field.hasPrefix("-") {
                assignments.append((String(field.dropFirst()), .unset))
            } else if field.hasPrefix("!") {
                assignments.append((String(field.dropFirst()), nil))
            } else if let equals = field.firstIndex(of: "=") {
                assignments.append((String(field[..<equals]), .value(String(field[field.index(after: equals)...]))))
            } else {
                assignments.append((String(field), .set))
                if field == "binary" { assignments += [("diff", .unset), ("merge", .unset), ("text", .unset)] }
            }
        }
        self.assignments = assignments
    }
}

/// The rules of one attributes file, applying to paths below `base`.
struct AttributeFile: Sendable {
    /// Repository-relative directory with a trailing slash; empty for the root.
    let base: String
    let rules: [AttributeRule]

    init?(base: String, path: String, foldsCase: Bool) {
        guard let text = FileSystem.text(of: path) else { return nil }
        self.base = base
        rules = text.withoutByteOrderMark.split(whereSeparator: \.isNewline).compactMap {
            AttributeRule(line: $0, foldsCase: foldsCase)
        }
        if rules.isEmpty { return nil }
    }
}

/// Answers attribute queries for the paths of one working tree.
///
/// Each `.gitattributes` file is read at most once, so an instance reflects the disk as of its
/// first queries: create one per operation. Queries may come from several threads at once.
final class AttributeSource: Sendable {
    private let workingDirectory: String
    /// `core.ignoreCase`: patterns match regardless of the case of ASCII letters.
    private let foldsCase: Bool
    /// Files that apply to every path, lowest precedence first: the user's, then
    /// `info/attributes`. Read when the first path is asked about: most operations ask about none.
    private let userFile: Lazy<AttributeFile?>
    private let repositoryFile: Lazy<AttributeFile?>
    private let directoryFiles = Mutex<[String: AttributeFile?]>([:])

    /// - Parameters:
    ///   - userFile: path of the user-wide attributes file, if any.
    ///   - repositoryFile: path of `$GIT_DIR/info/attributes`.
    init(workingDirectory: String, userFile: String?, repositoryFile: String, foldsCase: Bool) {
        self.workingDirectory = workingDirectory
        self.foldsCase = foldsCase
        self.userFile = Lazy { userFile.flatMap { AttributeFile(base: "", path: $0, foldsCase: foldsCase) } }
        self.repositoryFile = Lazy { AttributeFile(base: "", path: repositoryFile, foldsCase: foldsCase) }
    }

    /// Every attribute that is specified for the file at the repository-relative `path`.
    func attributes(of path: String) -> [String: AttributeValue] {
        path.withSpan(attributes(of:))
    }

    private func attributes(of path: Span<UInt8>) -> [String: AttributeValue] {
        // Lowest precedence first: later files, and later lines within a file, override.
        var result: [String: AttributeValue] = [:]
        Self.apply(userFile.value, to: path, &result)
        Self.apply(file(inDirectory: ""), to: path, &result)
        for index in path.indices where path[index] == 0x2F {
            Self.apply(file(inDirectory: path.extracting(...index).text), to: path, &result)
        }
        Self.apply(repositoryFile.value, to: path, &result)
        return result
    }

    private static func apply(
        _ file: AttributeFile?, to path: Span<UInt8>, _ result: inout [String: AttributeValue]
    ) {
        guard let file else { return }
        let relative = path.extracting(file.base.utf8.count...)
        let name = path.extracting((path.lastIndex(of: 0x2F).map { $0 + 1 } ?? 0)...)
        for rule in file.rules where rule.pattern.matches(path: relative, name: name, isDirectory: false) {
            for assignment in rule.assignments { result[assignment.name] = assignment.value }
        }
    }

    /// - Parameter directory: repository-relative, with a trailing slash; empty for the root.
    private func file(inDirectory directory: String) -> AttributeFile? {
        if let known = directoryFiles.withLock({ $0[directory] }) { return known }
        let file = AttributeFile(
            base: directory, path: FileSystem.join(workingDirectory, directory + ".gitattributes"), foldsCase: foldsCase
        )
        directoryFiles.withLock { $0[directory] = .some(file) }
        return file
    }
}
