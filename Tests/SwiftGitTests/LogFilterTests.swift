import Foundation
import Testing

@testable import SwiftGit

@Suite struct LogFilterTests {
    /// Commits with a controlled committer date and, optionally, a distinct author.
    private func commit(
        _ f: Fixture, _ message: String, at unix: Int, author: (String, String)? = nil, file: String = "a.txt"
    ) throws {
        try f.write(file, "\(message)\n")
        try f.git("add", "-A")
        var environment = ["GIT_AUTHOR_DATE": "\(unix) +0000", "GIT_COMMITTER_DATE": "\(unix) +0000"]
        if let author {
            environment["GIT_AUTHOR_NAME"] = author.0
            environment["GIT_AUTHOR_EMAIL"] = author.1
        }
        try f.git(["commit", "-q", "-m", message], environment: environment)
    }

    private func gitLog(_ f: Fixture, _ arguments: [String]) throws -> [String] {
        try f.git(["log", "--format=%H"] + arguments).lines
    }

    @Test func messageSubstringIsCaseInsensitive() throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let base = 1_700_000_000
        for (offset, message) in [
            (0, "Add login feature"), (100, "Fix BUG in parser"), (200, "Refactor utils"),
            (300, "add more tests"), (400, "Document API"),
        ] {
            try commit(f, message, at: base + offset)
        }
        let repo = try f.openIsolated()
        var filter = LogFilter()
        filter.message = "bug"
        #expect(
            try repo.log(matching: filter).map(\.id.hex) == (try gitLog(f, ["--regexp-ignore-case", "--grep=bug"])))
        filter.message = "ADD"
        #expect(try repo.log(matching: filter).map(\.summary) == ["add more tests", "Add login feature"])
        #expect(
            try repo.log(matching: filter).map(\.id.hex)
                == (try gitLog(f, ["--regexp-ignore-case", "--grep=ADD"])))
        #expect(try repo.log(limit: 1, matching: filter).map(\.summary) == ["add more tests"])
        filter.message = "no such text"
        #expect(try repo.log(matching: filter).isEmpty)
        #expect(try gitLog(f, ["--regexp-ignore-case", "--grep=no such text"]).isEmpty)
    }

    @Test func authorSubstringMatchesNameAndEmail() throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let base = 1_700_000_000
        try commit(f, "one", at: base, author: ("Alice", "alice@example.com"))
        try commit(f, "two", at: base + 100, author: ("Bob", "bob@example.com"))
        try commit(f, "three", at: base + 200, author: ("Alice", "alice@example.com"))
        let repo = try f.openIsolated()
        var filter = LogFilter()
        filter.author = "alice"
        #expect(try repo.log(matching: filter).map(\.summary) == ["three", "one"])
        #expect(
            try repo.log(matching: filter).map(\.id.hex)
                == (try gitLog(f, ["--regexp-ignore-case", "--author=alice"])))
        filter.author = "BOB@example"
        #expect(try repo.log(matching: filter).map(\.summary) == ["two"])
        #expect(
            try repo.log(matching: filter).map(\.id.hex)
                == (try gitLog(f, ["--regexp-ignore-case", "--author=BOB@example"])))
    }

    @Test func sinceAndUntilBoundTheCommitterDate() throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let base = 1_700_000_000
        for offset in [0, 100, 200, 300] { try commit(f, "c\(offset)", at: base + offset) }
        let repo = try f.openIsolated()
        var filter = LogFilter()
        filter.since = Int64(base + 150)
        #expect(try repo.log(matching: filter).map(\.summary) == ["c300", "c200"])
        #expect(
            try repo.log(matching: filter).map(\.id.hex)
                == (try gitLog(f, ["--since=\(base + 150) +0000"])))
        filter = LogFilter()
        filter.until = Int64(base + 150)
        #expect(try repo.log(matching: filter).map(\.summary) == ["c100", "c0"])
        #expect(
            try repo.log(matching: filter).map(\.id.hex)
                == (try gitLog(f, ["--until=\(base + 150) +0000"])))
        filter.since = Int64(base + 50)
        filter.until = Int64(base + 250)
        #expect(try repo.log(matching: filter).map(\.summary) == ["c200", "c100"])
        #expect(
            try repo.log(matching: filter).map(\.id.hex)
                == (try gitLog(f, ["--since=\(base + 50) +0000", "--until=\(base + 250) +0000"])))
        // Bounds equal to a commit date keep that commit: both ends are inclusive.
        filter.since = Int64(base + 100)
        filter.until = Int64(base + 200)
        #expect(try repo.log(matching: filter).map(\.summary) == ["c200", "c100"])
        #expect(
            try repo.log(matching: filter).map(\.id.hex)
                == (try gitLog(f, ["--since=\(base + 100) +0000", "--until=\(base + 200) +0000"])))
    }

    @Test func filterCombinesWithPathAndLimit() throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let base = 1_700_000_000
        try commit(f, "touch a", at: base, file: "a.txt")
        try commit(f, "touch b", at: base + 100, file: "b.txt")
        try commit(f, "touch a again", at: base + 200, file: "a.txt")
        let repo = try f.openIsolated()
        var filter = LogFilter()
        filter.message = "touch"
        #expect(try repo.log(path: "a.txt", matching: filter).map(\.summary) == ["touch a again", "touch a"])
        #expect(
            try repo.log(path: "a.txt", matching: filter).map(\.id.hex)
                == (try gitLog(f, ["--regexp-ignore-case", "--grep=touch", "--", "a.txt"])))
        #expect(try repo.log(limit: 1, path: "a.txt", matching: filter).map(\.summary) == ["touch a again"])
    }

    @Test func emptyFilterMatchesPlainLog() throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let base = 1_700_000_000
        for offset in [0, 100, 200] { try commit(f, "c\(offset)", at: base + offset) }
        let repo = try f.openIsolated()
        #expect(try repo.log(matching: LogFilter()).map(\.id.hex) == repo.log().map(\.id.hex))
    }

    @Test func filteredWalkStopsWhenCancelled() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let base = 1_700_000_000
        for index in 0..<3 { try commit(f, "commit \(index)", at: base + index) }
        let repo = try f.openIsolated()
        var mutable = LogFilter()
        mutable.message = "commit"
        let filter = mutable
        let expected = try repo.log(matching: filter).map(\.id.hex)
        #expect(expected.count == 3)

        // Cancel from inside the task, so the walk is cancelled before it starts and the
        // outcome does not depend on which of two racing tasks runs first.
        let outcome = await Task.detached { () -> Result<[String], GitError> in
            withUnsafeCurrentTask { $0?.cancel() }
            return Result { () throws(GitError) in try repo.log(matching: filter).map(\.id.hex) }
        }.value
        switch outcome {
        case .success: Issue.record("a cancelled walk returned a result")
        case .failure(.cancelled): break
        case .failure(let error): Issue.record("unexpected error: \(error)")
        }
        // A cancelled walk leaves nothing behind: the next call still answers fully.
        #expect(try repo.log(matching: filter).map(\.id.hex) == expected)
    }
}
