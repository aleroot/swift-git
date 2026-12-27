import Foundation
import Testing

@testable import SwiftGit

/// Searches compared against the real `git grep` binary: literal and regex queries, case
/// folding, context, the reporting modes, path filters, scopes, truncation and cancellation.
@Suite struct SearchTests {
    // MARK: Helpers

    /// `git grep` exits 1 when nothing matches; that is an empty answer, not a failure.
    private func grep(_ fixture: Fixture, _ arguments: String...) throws -> String {
        do {
            return try fixture.git(arguments)
        } catch is FixtureError {
            return ""
        }
    }

    private func grepLines(_ output: String) -> [String] {
        output.lines.filter { entry in
            let parts = entry.split(separator: ":", maxSplits: 2, omittingEmptySubsequences: false)
            return parts.count == 3 && Int(parts[1]) != nil
        }
    }

    private func rendered(_ results: SearchResults) -> [String] {
        results.matches.map { "\($0.path):\($0.line):\($0.text)" }
    }

    /// A working tree with matches spread over nested directories, plus noise.
    private func searchFixture() throws -> Fixture {
        let fixture = try Fixture()
        try fixture.write("src/a.swift", "let value = 1\n// TODO: fix\nlet other = 2\nTODO again\n")
        try fixture.write("src/b.swift", "no hits here\njust text\n")
        try fixture.write("src/generated/c.swift", "TODO generated\n")
        try fixture.write("docs/readme.md", "TODO document\nmore\nTODO twice\n")
        try fixture.write("top.txt", "TODO top\n")
        try fixture.write(".gitignore", "*.log\n")
        try fixture.commit("base")
        try fixture.write("src/a.swift", "let value = 1\n// TODO: fix\nlet other = 2\nTODO again\nTODO extra\n")
        try fixture.write("untracked.txt", "TODO untracked\n")
        try fixture.write("ignored.log", "TODO ignored\n")
        return fixture
    }

    // MARK: Literal and regex

    @Test func literalMatchesGitGrep() throws {
        let fixture = try searchFixture()
        defer { fixture.cleanUp() }
        let repository = try fixture.open()
        let expected = grepLines(try grep(fixture, "grep", "-n", "TODO"))
        let results = try repository.search("TODO", options: SearchOptions())
        #expect(rendered(results) == expected)
        #expect(!results.limitReached)
        // Path order, then line order.
        #expect(results.files.map(\.path) == results.files.map(\.path).sorted())
    }

    @Test func regexMatchesGitGrep() throws {
        let fixture = try searchFixture()
        defer { fixture.cleanUp() }
        let repository = try fixture.open()
        for pattern in ["TODO.*", "^let [a-z]+", "T[O]DO", "value = [0-9]"] {
            var options = SearchOptions()
            options.isRegex = true
            options.limit = 1000
            let expected = grepLines(try grep(fixture, "grep", "-nE", pattern))
            #expect(rendered(try repository.search(pattern, options: options)) == expected, "\(pattern)")
        }
    }

    @Test func caseInsensitiveMatchesGitGrep() throws {
        let fixture = try searchFixture()
        defer { fixture.cleanUp() }
        try fixture.write("case.txt", "Todo mixed\nTODO upper\ntodo lower\n")
        try fixture.commit("case")
        let repository = try fixture.open()

        var literal = SearchOptions()
        literal.ignoresCase = true
        literal.limit = 1000
        #expect(
            rendered(try repository.search("todo", options: literal))
                == grepLines(try grep(fixture, "grep", "-ni", "todo")))

        var regex = SearchOptions()
        regex.isRegex = true
        regex.ignoresCase = true
        regex.limit = 1000
        #expect(
            rendered(try repository.search("t[o]do", options: regex))
                == grepLines(try grep(fixture, "grep", "-niE", "t[o]do")))
    }

    // MARK: Reporting modes

    @Test func filesWithMatchesAndCount() throws {
        let fixture = try searchFixture()
        defer { fixture.cleanUp() }
        let repository = try fixture.open()

        var files = SearchOptions()
        files.mode = .filesWithMatches
        files.limit = 1000
        let listed = try repository.search("TODO", options: files)
        #expect(try listed.files.map(\.path) == grep(fixture, "grep", "-l", "TODO").lines)
        #expect(listed.files.allSatisfy { $0.matches.isEmpty })

        var count = SearchOptions()
        count.mode = .count
        count.limit = 1000
        let counted = try repository.search("TODO", options: count)
        let expectedCounts = try grep(fixture, "grep", "-c", "TODO").lines.map { entry -> String in
            let parts = entry.split(separator: ":", maxSplits: 1)
            return "\(parts[0]):\(parts[1])"
        }
        #expect(counted.files.map { "\($0.path):\($0.count)" } == expectedCounts)
        #expect(counted.files.allSatisfy { $0.matches.isEmpty })
        #expect(listed.files.allSatisfy { $0.count == 1 })
    }

    // MARK: Context

    @Test func contextLines() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let content = "l1\nl2\nmatch here\nl4\nl5\nanother match\nl7\n"
        try fixture.write("f.txt", content)
        try fixture.write("start.txt", "match first\nsecond\n")
        try fixture.commit("base")
        let repository = try fixture.open()
        let lines = content.lines

        var options = SearchOptions()
        options.contextLines = 1
        let results = try repository.search("match", options: options)
        let main = try #require(results.files.first { $0.path == "f.txt" })
        #expect(main.matches.map(\.line) == [3, 6])
        #expect(main.matches[0].before == ["l2"] && main.matches[0].after == ["l4"])
        #expect(main.matches[1].before == ["l5"] && main.matches[1].after == ["l7"])
        // Clamped at the start of the file.
        let start = try #require(results.files.first { $0.path == "start.txt" })
        #expect(start.matches[0].before == [] && start.matches[0].after == ["second"])

        options.contextLines = 2
        let wider = try repository.search("match", options: options)
        let wide = try #require(wider.files.first { $0.path == "f.txt" })
        #expect(wide.matches[0].before == ["l1", "l2"] && wide.matches[0].after == ["l4", "l5"])
        // Clamped at the end of the file.
        #expect(wide.matches[1].before == ["l4", "l5"] && wide.matches[1].after == ["l7"])
        #expect(lines.count == 7)

        // git grep -C agrees on which lines match.
        let matching = try grep(fixture, "grep", "-n", "-C", "1", "match").lines.filter {
            $0.split(separator: ":", maxSplits: 2, omittingEmptySubsequences: false).count == 3
                && Int($0.split(separator: ":")[1]) != nil
        }
        #expect(matching.contains("f.txt:3:match here") && matching.contains("f.txt:6:another match"))
    }

    // MARK: Filters and scope

    @Test func pathFilters() throws {
        let fixture = try searchFixture()
        defer { fixture.cleanUp() }
        let repository = try fixture.open()

        var options = SearchOptions()
        options.paths = ["src/"]
        options.excluding = ["src/generated"]
        options.limit = 1000
        let expected = grepLines(try grep(fixture, "grep", "-n", "TODO", "--", "src/", ":!src/generated"))
        #expect(rendered(try repository.search("TODO", options: options)) == expected)

        var single = SearchOptions()
        single.paths = ["docs/readme.md"]
        #expect(try repository.search("TODO", options: single).files.map(\.path) == ["docs/readme.md"])
    }

    @Test func scopes() throws {
        let fixture = try searchFixture()
        defer { fixture.cleanUp() }
        let repository = try fixture.open()

        var tracked = SearchOptions()
        tracked.limit = 1000
        #expect(
            rendered(try repository.search("TODO", options: tracked))
                == grepLines(try grep(fixture, "grep", "-n", "TODO")))

        var workingTree = SearchOptions()
        workingTree.scope = .workingTree
        workingTree.limit = 1000
        #expect(
            rendered(try repository.search("TODO", options: workingTree))
                == grepLines(try grep(fixture, "grep", "-n", "--untracked", "TODO")))

        // Untracked-only is the working-tree answer minus the tracked answer.
        var untracked = SearchOptions()
        untracked.scope = .untracked
        untracked.limit = 1000
        let untrackedResults = try repository.search("TODO", options: untracked)
        #expect(untrackedResults.files.map(\.path) == ["untracked.txt"])
        #expect(rendered(untrackedResults) == ["untracked.txt:1:TODO untracked"])
    }

    // MARK: Limits

    @Test func limitTruncatesInPathOrder() throws {
        let fixture = try searchFixture()
        defer { fixture.cleanUp() }
        let repository = try fixture.open()
        let full = grepLines(try grep(fixture, "grep", "-n", "TODO"))

        var options = SearchOptions()
        options.limit = 3
        let results = try repository.search("TODO", options: options)
        #expect(rendered(results) == Array(full.prefix(3)))
        #expect(results.limitReached)
        #expect(results.matches.count == 3)

        var generous = SearchOptions()
        generous.limit = 1000
        #expect(try repository.search("TODO", options: generous).limitReached == false)

        // In count mode the limit caps files, not lines.
        var count = SearchOptions()
        count.mode = .count
        count.limit = 2
        let counted = try repository.search("TODO", options: count)
        #expect(counted.files.count == 2 && counted.limitReached)
    }

    @Test func truncatedSearchIsDeterministicAcrossRuns() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        // Many files with several matches each, so the limit lands mid-file and workers
        // race to satisfy it; the answer must still be the same path-ordered prefix.
        for index in 0..<120 {
            let body = (1...12).map { "line \($0) needle in file \(index)" }
            try fixture.write(String(format: "d%03d/f.txt", index), body.joined(separator: "\n") + "\n")
        }
        try fixture.commit("base")
        let repository = try fixture.open()
        let full = grepLines(try grep(fixture, "grep", "-n", "needle"))
        var options = SearchOptions()
        options.limit = 37
        let expected = Array(full.prefix(37))
        for _ in 0..<25 {
            let results = try repository.search("needle", options: options)
            #expect(rendered(results) == expected)
            #expect(results.limitReached)
        }
    }

    // MARK: Skipped files

    @Test func skipsBinarySymlinkAndOversized() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        try fixture.write("text.txt", "needle here\n")
        try fixture.write("binary.dat", Data("needle\u{0}hidden\n".utf8))
        try fixture.write("big.txt", String(repeating: "needle line\n", count: 200))
        try fixture.commit("base")
        try FileManager.default.createSymbolicLink(atPath: fixture.path + "/link.txt", withDestinationPath: "text.txt")
        try fixture.git("add", "link.txt")
        try fixture.commit("link")
        let repository = try fixture.open()

        // Binary content is skipped even though it contains the needle. The limit must be
        // high enough that every file is evaluated, not truncated away before the skips.
        var options = SearchOptions()
        options.limit = 1000
        let all = try repository.search("needle", options: options)
        #expect(!all.files.contains { $0.path == "binary.dat" })
        #expect(!all.files.contains { $0.path == "link.txt" })

        var small = SearchOptions()
        small.maximumFileSize = 20
        let limited = try repository.search("needle", options: small)
        #expect(!limited.files.contains { $0.path == "big.txt" })
        #expect(limited.files.contains { $0.path == "text.txt" })
    }

    @Test func crlfKeepsCarriageReturn() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        try fixture.write("crlf.txt", Data("alpha\r\nneedle beta\r\ngamma\r\n".utf8))
        try fixture.commit("base")
        let repository = try fixture.open()
        // Swift reads "\r\n" as one Character, so compare against the git bytes directly
        // rather than through line splitting, which would keep the pair together.
        let raw = try grep(fixture, "grep", "-n", "needle")
        #expect(raw.utf8.elementsEqual("crlf.txt:2:needle beta\r\n".utf8))
        let results = try repository.search("needle", options: SearchOptions())
        #expect(results.matches.map { "\($0.path):\($0.line):\($0.text)" } == ["crlf.txt:2:needle beta\r"])
        #expect(results.matches[0].text == "needle beta\r")
    }

    // MARK: Errors and edge cases

    @Test func invalidRegexThrows() throws {
        let fixture = try searchFixture()
        defer { fixture.cleanUp() }
        let repository = try fixture.open()
        var options = SearchOptions()
        options.isRegex = true
        #expect(throws: GitError.self) { try repository.search("[", options: options) }
        do {
            _ = try repository.search("[", options: options)
            Issue.record("expected an error")
        } catch {
            guard case .unsupported = error else {
                Issue.record("expected .unsupported, got \(error)")
                return
            }
        }
    }

    @Test func emptyQueryAndBareRepository() throws {
        let fixture = try searchFixture()
        defer { fixture.cleanUp() }
        let repository = try fixture.open()
        #expect(try repository.search("", options: SearchOptions()).files.isEmpty)
        #expect(try repository.search("TODO", options: SearchOptions()).files.isEmpty == false)

        let bare = try Fixture(["init", "-q", "--bare", "-b", "main"])
        defer { bare.cleanUp() }
        let bareRepository = try bare.open()
        #expect(throws: GitError.bareRepository) { try bareRepository.search("x", options: SearchOptions()) }
        // An empty query short-circuits before the working-tree check, as the legacy API does.
        #expect(try bareRepository.search("", options: SearchOptions()).files.isEmpty)
    }

    // MARK: Cancellation

    @Test func cancellationStopsPromptlyAndLeavesNoPartialResult() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        for directory in 0..<40 {
            for file in 0..<60 {
                let body = (1...40).map { "line \($0) needle in module \(directory) file \(file)" }
                try fixture.write("m\(directory)/f\(file).txt", body.joined(separator: "\n") + "\n")
            }
        }
        try fixture.commit("base")
        let repository = try fixture.openIsolated()
        var options = SearchOptions()
        options.limit = 100_000
        let expected = try repository.search("needle", options: options)
        #expect(expected.matches.count == 40 * 60 * 40)

        var cancelled = 0
        let searchOptions = options
        for attempt in 0..<8 {
            let task = Task.detached { () -> Result<SearchResults, GitError> in
                Result { () throws(GitError) in try repository.search("needle", options: searchOptions) }
            }
            if attempt > 0 { try? await Task.sleep(for: .microseconds(200 * attempt)) }
            task.cancel()
            switch await task.value {
            case .success(let results): #expect(results == expected)
            case .failure(.cancelled): cancelled += 1
            case .failure(let error): Issue.record("unexpected error \(error)")
            }
        }
        #expect(cancelled > 0)
        // A cancelled search leaves the next call correct.
        #expect(try repository.search("needle", options: options) == expected)
    }

    @Test func literalSearchStaysWithinLinesInEveryMode() throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        try f.write("file", "first\nsecond\ncafé café\ncafé")
        try f.commit("base")
        let repository = try f.open()
        var options = SearchOptions()
        for mode in [SearchOptions.Mode.filesWithMatches, .count, .content] {
            options.mode = mode
            #expect(try repository.search("first\nsecond", options: options).files.isEmpty)
            let result = try repository.search("café", options: options)
            #expect(result.files.first?.count == (mode == .filesWithMatches ? 1 : 2))
        }
    }
}
