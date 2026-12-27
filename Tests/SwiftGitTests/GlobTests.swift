// Glob matching and ignore rules, checked three ways: against cases that state the documented
// semantics, against `git status` on randomly generated ignore files, and (when a checkout of
// git's sources is at hand) against git's own wildmatch test table.

import Foundation
import Testing

@testable import SwiftGit

private func matches(_ pattern: String, _ text: String, isPathname: Bool = true, foldsCase: Bool = false) -> Bool {
    text.withSpan(Glob(Array(pattern.utf8), isPathname: isPathname, foldsCase: foldsCase).matches)
}

@Suite struct GlobTests {
    @Test(arguments: [
        ("*.o", "main.o", true), ("*.o", "main.c", false), ("*", "a/b", false), ("*", "", true),
        ("a?c", "abc", true), ("a?c", "a/c", false), ("a?c", "ac", false),
        ("[abc].txt", "b.txt", true), ("[!abc].txt", "b.txt", false), ("[^abc].txt", "d.txt", true),
        ("[a-c]x", "bx", true), ("[a-c]x", "dx", false), ("[c-a]x", "bx", false), ("[a-c-e]", "-", true),
        ("[a-c-e]", "d", false),
        ("[]a]", "]", true), ("[!]a]", "]", false), ("[a/]", "/", false), ("[\\]]", "]", true),
        ("[[:digit:]]*", "9lives", true), ("[[:alpha:]]", "9", false), ("[[:nosuch:]]", "a", false),
        ("[[:digit]a]", "[a]", true),
        ("\\*", "*", true), ("\\*", "a", false), ("a\\", "a\\", false), ("a\\", "a", false),
        ("**/foo", "foo", true), ("**/foo", "a/b/foo", true), ("**/foo", "a/b/foobar", false),
        ("**/foo", "xfoo", false),
        ("a/**", "a/b/c", true), ("a/**", "a", false), ("**", "a/b", true),
        ("a/**/b", "a/b", true), ("a/**/b", "a/x/y/b", true), ("a/**/b", "a/x/y/c", false), ("a/**/b", "a/xb", false),
        ("doc/*.md", "doc/a.md", true), ("doc/*.md", "doc/sub/a.md", false),
        ("a**b", "axxb", true), ("a**b", "a/b", false), ("a/***/b", "a/x/b", true),
        ("[", "[", false), ("*[", "ab[", false), ("a[b", "a[b", false),
        ("*a*a*a*a*a*a*a*a*b", String(repeating: "a", count: 200), false),
    ])
    func matchesPaths(pattern: String, text: String, expected: Bool) {
        #expect(matches(pattern, text) == expected)
    }

    @Test func starsCrossSlashesOutsidePathMode() {
        #expect(matches("*X*i", "ab/cXd/efXg/hi", isPathname: false))
        #expect(!matches("*X*i", "ab/cXd/efXg/hi", isPathname: true))
        #expect(matches("foo/*", "foo/bba/arr", isPathname: false))
        #expect(matches("a?c", "a/c", isPathname: false))
    }

    @Test func foldsCaseTheWayGitDoes() {
        #expect(matches("readme", "README", foldsCase: true))
        #expect(matches("READ*", "readme", foldsCase: true))
        #expect(!matches("readme", "README", foldsCase: false))
        #expect(matches("[A-Z]x", "ax", foldsCase: true))
        #expect(matches("[[:upper:]]", "a", foldsCase: true))
        #expect(matches("[[:lower:]]", "A", foldsCase: true))
        // The text is lowercased, a single member of a set and an escaped byte are not.
        #expect(!matches("[A]", "a", foldsCase: true))
        #expect(!matches("\\A", "a", foldsCase: true))
    }

    /// The matcher advances every alternative at once: a pattern that makes a backtracking
    /// matcher take exponential time takes a moment.
    @Test func pathologicalPatternsStayFast() {
        let pattern = String(repeating: "*a", count: 40) + "b"
        let text = String(repeating: "a", count: 4000)
        #expect(!matches(pattern, text))
        #expect(matches(pattern, text + "b"))

        // Sanitizers instrument every byte access. Keep the same adversarial input
        // in debug builds and enforce the latency budget on optimized code in CI.
        #if !DEBUG
            let elapsed = ContinuousClock().measure {
                for _ in 0..<20 { #expect(!matches(pattern, text)) }
            }
            #expect(elapsed < .seconds(2))
        #endif
    }

    /// Git's own table, `t/t3070-wildmatch.sh`: 190 pattern and text pairs in four modes.
    /// It is read from a checkout of git's sources named by `SWIFTGIT_GIT_SOURCE` and is not
    /// part of this package.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["SWIFTGIT_GIT_SOURCE"] != nil))
    func matchesGitsOwnTable() throws {
        let source = try #require(ProcessInfo.processInfo.environment["SWIFTGIT_GIT_SOURCE"])
        let table = try String(contentsOfFile: source + "/t/t3070-wildmatch.sh", encoding: .utf8)
        let rows = Self.matchCalls(in: table)
        #expect(rows.count >= 150)

        var checked = 0
        for words in rows {
            // `match` takes four expectations, a text and a pattern; the ten-word form adds four
            // expectations for other commands, which are not about the matcher.
            let expectations = words[0..<4], text = words[words.count - 2], pattern = words[words.count - 1]
            let modes: [(isPathname: Bool, foldsCase: Bool)] = [
                (true, false), (true, true), (false, false), (false, true),
            ]
            for (mode, expected) in zip(modes, expectations) where expected == "0" || expected == "1" {
                let actual = matches(pattern, text, isPathname: mode.isPathname, foldsCase: mode.foldsCase)
                #expect(
                    actual == (expected == "1"),
                    "pattern \(pattern), text \(text), path mode \(mode.isPathname), folding \(mode.foldsCase)")
                checked += 1
            }
        }
        #expect(checked >= 600)
    }

    /// The arguments of every `match` call in a shell script, with its quoting undone: single
    /// quotes, double quotes, backslashes and lines continued with a backslash. Calls that do not
    /// have six or ten arguments are left out.
    static func matchCalls(in script: String) -> [[String]] {
        var calls: [[String]] = []
        var characters = script.replacingOccurrences(of: "\\\n", with: " ")[...]
        while !characters.isEmpty {
            let line = characters.prefix { $0 != "\n" }
            characters = characters.dropFirst(line.count + 1)
            guard line.hasPrefix("match ") else { continue }
            let words = Self.words(line.dropFirst(6))
            if words.count == 6 || words.count == 10 { calls.append(words) }
        }
        return calls
    }

    private static func words(_ line: Substring) -> [String] {
        var words: [String] = []
        var word: String?
        var iterator = line.makeIterator()
        while let character = iterator.next() {
            switch character {
            case " ", "\t":
                if let finished = word { words.append(finished) }
                word = nil
            case "'":
                word = word ?? ""
                while let quoted = iterator.next(), quoted != "'" { word?.append(quoted) }
            case "\"":
                word = word ?? ""
                while let quoted = iterator.next(), quoted != "\"" {
                    if quoted == "\\", let escaped = iterator.next() {
                        if !"$`\"\\".contains(escaped) { word?.append(quoted) }
                        word?.append(escaped)
                    } else {
                        word?.append(quoted)
                    }
                }
            case "\\":
                word = (word ?? "") + (iterator.next().map { String($0) } ?? "")
            default:
                word = (word ?? "") + String(character)
            }
        }
        if let finished = word { words.append(finished) }
        return words
    }
}

@Suite struct IgnoreRuleTests {
    private static let directories = ["", "a/", "a/b/", "Dir/", "x/y/z/", "x/foo/", "build/"]
    private static let names = ["foo", "Bar.O", "main.c", "x.txt", "ab", "a-b", ".hidden", "z9"]
    private static let fragments = [
        "*", "**", "?", "[a-c]", "[!a]", "[[:upper:]]", "/", "/", "a", "b", "foo", "Bar", "bar", ".o", ".O", "main",
        "x", "y", "z",
        "Dir", "dir", "build", ".c", ".txt", "-", "\\*", "9",
    ]

    /// Random ignore files, each compared with what `git status` leaves out.
    @Test(arguments: [false, true])
    func untrackedFilesMatchGit(ignoresCase: Bool) throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        try fixture.git("config", "core.ignorecase", ignoresCase ? "true" : "false")
        for directory in Self.directories {
            for name in Self.names { try fixture.write(directory + name, "content\n") }
        }

        var generator = SeededGenerator(state: ignoresCase ? 11 : 5)
        func pattern() -> String {
            var text = Bool.random(using: &generator) && Bool.random(using: &generator) ? "!" : ""
            if Int.random(in: 0..<5, using: &generator) == 0 { text += "/" }
            for _ in 0..<Int.random(in: 1...4, using: &generator) {
                text += Self.fragments[Int.random(in: 0..<Self.fragments.count, using: &generator)]
            }
            if Int.random(in: 0..<4, using: &generator) == 0 { text += "/" }
            return text
        }
        func rules(_ count: ClosedRange<Int>) -> String {
            (0..<Int.random(in: count, using: &generator)).map { _ in pattern() }.joined(separator: "\n") + "\n"
        }

        for round in 0..<120 {
            let root = rules(1...4)
            let nested = round % 3 == 0 ? rules(1...2) : ""
            try fixture.write(".gitignore", root)
            try fixture.write("a/.gitignore", nested)

            let actual = try fixture.open().status().entries.filter(\.isUntracked).map(\.path)
            let expected = try fixture.git("-c", "core.quotePath=false", "status", "--porcelain", "-uall").lines
                .filter { $0.hasPrefix("?? ") }.map { String($0.dropFirst(3)) }
                .sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) }
            #expect(
                actual == expected,
                "round \(round): .gitignore \(root.debugDescription), a/.gitignore \(nested.debugDescription)")
        }
    }
}
