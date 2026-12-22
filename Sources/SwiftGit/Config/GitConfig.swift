/// Parsed git configuration (`config` files). Later files merged in win.
struct GitConfig: Sendable {
    private var values: [String: String] = [:]
    private var subsectionsBySection: [String: [String]] = [:]

    init() {}

    /// - Parameter include: gives the configuration an `include.path` (without condition) or
    ///   `includeIf.<condition>.path` stands for, which takes effect at that point of the file.
    init(parsing text: String, include: (_ condition: String?, _ path: String) -> GitConfig? = { _, _ in nil }) {
        let characters = Array(text)
        // Some editors start a file with a byte order mark.
        var index = characters.first == "\u{FEFF}" ? 1 : 0
        var section = ""
        var subsection: String?

        func skipLine() {
            while index < characters.count, !characters[index].isNewline { index += 1 }
        }

        while index < characters.count {
            let character = characters[index]
            if character.isWhitespace {
                index += 1
            } else if character == "#" || character == ";" {
                skipLine()
            } else if character == "[" {
                index += 1
                (section, subsection) = Self.parseSectionHeader(characters, &index)
                if let subsection, subsectionsBySection[section]?.contains(subsection) != true {
                    subsectionsBySection[section, default: []].append(subsection)
                }
            } else {
                var name = ""
                while index < characters.count,
                    characters[index].isLetter || characters[index].isNumber || characters[index] == "-"
                {
                    name.append(characters[index])
                    index += 1
                }
                guard !name.isEmpty else {
                    skipLine()
                    continue
                }
                while index < characters.count, characters[index] == " " || characters[index] == "\t" { index += 1 }
                if index < characters.count, characters[index] == "=" {
                    index += 1
                    let value = Self.parseValue(characters, &index)
                    values[Self.key(section, subsection, name)] = value
                    let isInclude = section == "include" && subsection == nil
                    if isInclude || (section == "includeif" && subsection != nil), name.lowercased() == "path",
                        let included = include(subsection, value)
                    {
                        merge(included)
                    }
                } else {
                    // A bare key means "true".
                    values[Self.key(section, subsection, name)] = "true"
                    skipLine()
                }
            }
        }
    }

    mutating func merge(_ other: GitConfig) {
        values.merge(other.values) { _, new in new }
        for (section, names) in other.subsectionsBySection {
            for name in names where subsectionsBySection[section]?.contains(name) != true {
                subsectionsBySection[section, default: []].append(name)
            }
        }
    }

    func string(_ section: String, _ name: String, subsection: String? = nil) -> String? {
        values[Self.key(section.lowercased(), subsection, name)]
    }

    func bool(_ section: String, _ name: String, subsection: String? = nil) -> Bool? {
        switch string(section, name, subsection: subsection)?.lowercased() {
        case "true", "yes", "on", "1": true
        case "false", "no", "off", "0", "": false
        default: nil
        }
    }

    /// Names of the variables set directly in a section, in lower case.
    func names(in section: String) -> [String] {
        let prefix = Self.key(section.lowercased(), nil, "")
        return values.keys.filter { $0.hasPrefix(prefix) }.map { String($0.dropFirst(prefix.count)) }
    }

    /// Subsection names of a section, e.g. the remotes for `remote`.
    func subsections(of section: String) -> [String] {
        subsectionsBySection[section.lowercased()] ?? []
    }

    private static func key(_ section: String, _ subsection: String?, _ name: String) -> String {
        "\(section)\u{0}\(subsection ?? "")\u{0}\(name.lowercased())"
    }

    /// Parses `section "subsection"]`, leaving `index` after the closing bracket.
    private static func parseSectionHeader(_ characters: [Character], _ index: inout Int) -> (String, String?) {
        var section = ""
        var subsection: String?
        while index < characters.count, characters[index] != "]", !characters[index].isNewline {
            if characters[index] == "\"" {
                index += 1
                var quoted = ""
                while index < characters.count, characters[index] != "\"" {
                    if characters[index] == "\\", index + 1 < characters.count { index += 1 }
                    quoted.append(characters[index])
                    index += 1
                }
                subsection = quoted
            } else if !characters[index].isWhitespace {
                section.append(characters[index])
            }
            index += 1
        }
        index += 1
        // Legacy `[section.subsection]` spelling.
        if subsection == nil, let dot = section.firstIndex(of: ".") {
            subsection = String(section[section.index(after: dot)...])
            section = String(section[..<dot])
        }
        return (section.lowercased(), subsection)
    }

    /// Parses a value up to the end of its (possibly continued) line.
    private static func parseValue(_ characters: [Character], _ index: inout Int) -> String {
        while index < characters.count, characters[index] == " " || characters[index] == "\t" { index += 1 }
        var value: [Character] = []
        var significant = 0
        var quoted = false
        while index < characters.count {
            let character = characters[index]
            if character.isNewline { break }
            index += 1
            if character == "\\" {
                guard index < characters.count else { break }
                let escaped = characters[index]
                index += 1
                if escaped.isNewline { continue }
                switch escaped {
                case "n": value.append("\n")
                case "t": value.append("\t")
                case "b": value.append("\u{8}")
                default: value.append(escaped)
                }
                significant = value.count
            } else if character == "\"" {
                quoted.toggle()
                significant = value.count
            } else if !quoted, character == "#" || character == ";" {
                while index < characters.count, !characters[index].isNewline { index += 1 }
                break
            } else {
                value.append(character)
                if quoted || !character.isWhitespace { significant = value.count }
            }
        }
        return String(value.prefix(significant))
    }
}
