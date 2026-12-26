import Foundation
import Testing

@testable import SwiftGit

/// A small deterministic generator so failures are reproducible.
struct SeededGenerator: RandomNumberGenerator {
    var state: UInt64

    mutating func next() -> UInt64 {
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        var value = state
        value ^= value >> 33
        value = value &* 0xFF51_AFD7_ED55_8CCD
        value ^= value >> 33
        return value
    }
}

/// Rebuilds the new content from the old content and the hunks.
private func apply(_ hunks: [Hunk], to old: String) -> String {
    // Every line with its terminator, so a missing final newline is preserved.
    var oldLines = old.split(separator: "\n", omittingEmptySubsequences: false).map { $0 + "\n" }
    if oldLines.last == "\n" { oldLines.removeLast() } else { oldLines[oldLines.count - 1].removeLast() }

    var result = ""
    var cursor = 0
    for hunk in hunks {
        let start = hunk.oldCount == 0 ? hunk.oldStart : hunk.oldStart - 1
        result += oldLines[cursor..<start].joined()
        cursor = start
        for line in hunk.lines {
            let text = line.text + (line.isMissingNewline ? "" : "\n")
            if line.kind != .addition {
                precondition(oldLines[cursor] == text, "hunk does not match the old content")
                cursor += 1
            }
            if line.kind != .deletion { result += text }
        }
    }
    return result + oldLines[cursor...].joined()
}

@Suite struct TextDiffTests {
    private func hunks(_ old: String, _ new: String, context: Int = 3) -> [Hunk] {
        TextDiff.hunks(old: Array(old.utf8), new: Array(new.utf8), context: context)
    }

    @Test func producesGitStyleHunks() {
        let old = (1...20).map { "line \($0)\n" }.joined()
        let new = old.replacingOccurrences(of: "line 5\n", with: "line five\n").replacingOccurrences(
            of: "line 18\n", with: "")
        let result = hunks(old, new)
        #expect(result.map(\.header) == ["@@ -2,7 +2,7 @@", "@@ -15,6 +15,5 @@"])
        #expect(
            result[0].lines.map(\.kind) == [
                .context, .context, .context, .deletion, .addition, .context, .context, .context,
            ])
        #expect(result[0].lines[3].oldNumber == 5)
        #expect(result[0].lines[4].newNumber == 5)
        #expect(result[0].lines[4].text == "line five")
    }

    @Test func mergesNearbyChangesIntoOneHunk() {
        let old = (1...20).map { "line \($0)\n" }.joined()
        let near = old.replacingOccurrences(of: "line 5\n", with: "5\n").replacingOccurrences(
            of: "line 12\n", with: "12\n")
        #expect(hunks(old, near).count == 1)
        let far = old.replacingOccurrences(of: "line 5\n", with: "5\n").replacingOccurrences(
            of: "line 13\n", with: "13\n")
        #expect(hunks(old, far).count == 2)
    }

    @Test func handlesEmptySidesAndMissingNewlines() {
        #expect(hunks("", "").isEmpty)
        #expect(hunks("same\n", "same\n").isEmpty)
        #expect(hunks("", "a\nb\n").map(\.header) == ["@@ -0,0 +1,2 @@"])
        #expect(hunks("a\nb\n", "").map(\.header) == ["@@ -1,2 +0,0 @@"])

        let result = hunks("a\nb", "a\nb\n")
        #expect(result.map(\.header) == ["@@ -1,2 +1,2 @@"])
        #expect(result[0].lines.map(\.isMissingNewline) == [false, true, false])
        #expect(result[0].unifiedText == "@@ -1,2 +1,2 @@\n a\n-b\n\\ No newline at end of file\n+b\n")
    }

    @Test func placesAddedBlockAfterSharedLine() {
        // The classic case: the inserted function should own its closing brace.
        let old = "func a() {\n    one()\n}\n"
        let new = "func a() {\n    one()\n}\n\nfunc b() {\n    two()\n}\n"
        let additions = hunks(old, new)[0].lines.filter { $0.kind == .addition }.map(\.text)
        #expect(additions == ["", "func b() {", "    two()", "}"])
    }

    @Test func matchesRepeatedLinesOnEitherSideOfAnAsymmetricEdit() {
        let short = "prefix\nx\nkeep\nx\ny\nsuffix\n"
        let long = "prefix\na\nb\nkeep\nx\nc\nd\ne\nsuffix\n"
        for (old, new) in [(short, long), (long, short)] {
            let result = hunks(old, new, context: 0)
            #expect(result.count == 2)
            #expect(apply(result, to: old) == new)
            #expect(!result.flatMap(\.lines).contains { $0.text == "keep" })
        }
    }

    @Test func randomEditsRoundTrip() {
        var generator = SeededGenerator(state: 42)
        for round in 0..<300 {
            let vocabulary = Int.random(in: 2...40, using: &generator)
            func randomText() -> String {
                let count = Int.random(in: 0...120, using: &generator)
                var text = (0..<count).map { _ in "w\(Int.random(in: 0..<vocabulary, using: &generator))" }.joined(
                    separator: "\n")
                if count > 0, Bool.random(using: &generator) { text += "\n" }
                return text
            }
            let old = randomText()
            var new = randomText()
            if round % 3 == 0 {
                // Mostly-similar inputs: a few edits on top of the old text.
                var lines = old.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
                for _ in 0..<Int.random(in: 0...6, using: &generator) where !lines.isEmpty {
                    let position = Int.random(in: 0..<lines.count, using: &generator)
                    if Bool.random(using: &generator) {
                        lines.remove(at: position)
                    } else {
                        lines.insert("edit", at: position)
                    }
                }
                new = lines.joined(separator: "\n")
            }
            for context in [0, 3] {
                #expect(apply(hunks(old, new, context: context), to: old) == new, "round \(round), context \(context)")
            }
        }
    }

    @Test func survivesLargeUnrelatedInputs() {
        var generator = SeededGenerator(state: 7)
        func text(_ count: Int) -> String {
            (0..<count).map { _ in "token \(Int.random(in: 0..<5000, using: &generator))\n" }.joined()
        }
        let old = text(6000), new = text(6000)
        #expect(apply(hunks(old, new), to: old) == new)
    }
}

@Suite struct ConfigTests {
    @Test func parsesGitConfigSyntax() {
        let config = GitConfig(
            parsing: """
                # comment
                [core]
                \trepositoryformatversion = 0
                \tfilemode = false ; trailing comment
                \tbare
                \tname = "quoted # value"  \n\
                \tlong = first \\
                second
                [remote "origin"]
                \turl = https://example.com/repo.git
                [branch "feature/x"]
                \tremote = origin
                \tmerge = refs/heads/feature/x
                [Extensions]
                \tobjectFormat = sha256
                """)
        #expect(config.string("core", "repositoryformatversion") == "0")
        #expect(config.bool("core", "filemode") == false)
        #expect(config.bool("core", "bare") == true)
        #expect(config.string("core", "name") == "quoted # value")
        #expect(config.string("core", "long") == "first second")
        #expect(config.string("remote", "url", subsection: "origin") == "https://example.com/repo.git")
        #expect(config.string("branch", "merge", subsection: "feature/x") == "refs/heads/feature/x")
        #expect(config.string("extensions", "objectformat") == "sha256")
        #expect(config.subsections(of: "remote") == ["origin"])
    }
}
