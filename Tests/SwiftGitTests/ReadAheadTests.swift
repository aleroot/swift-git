// Long walks through history decode commits ahead of time, in the order a pack stores them. That is
// a guess about what comes next: whatever the pack and its reverse index look like, the answers have
// to be git's.

import Foundation
import Testing

@testable import SwiftGit

@Suite struct ReadAheadTests {
    /// A packed history of `count` commits, every seventh of them a merge, with many equal dates.
    private static func history(_ count: Int) throws -> Fixture {
        let fixture = try Fixture()
        var stream = ""
        for number in 1...count {
            stream += "commit refs/heads/\(number % 7 == 3 ? "side" : "main")\nmark :\(number)\n"
            stream += "committer Grace <grace@example.com> \(1_600_000_000 + number / 5 * 60) +0100\n"
            // Long enough that a walk decodes only the start of some commits.
            let message = "Commit \(number)\n\n" + String(repeating: "word \(number * 7919) ", count: number % 60)
            stream += "data \(message.utf8.count)\n\(message)\n"
            switch number {
            case 1: break
            case let number where number % 7 == 3: stream += "from :\(number - 2)\n"
            case let number where number % 7 == 4: stream += "from :\(number - 2)\n"
            case let number where number % 7 == 6: stream += "from :\(number - 1)\nmerge :\(number - 3)\n"
            default: stream += "from :\(number - 1)\n"
            }
            let content = "\(number / 9)\n"
            stream +=
                "M 100644 inline \(number % 2 == 0 ? "a/file" : "other")\ndata \(content.utf8.count)\n\(content)\n"
        }
        try fixture.write("stream", stream)
        try fixture.git("-c", "alias.load=!git fast-import --quiet <stream", "load")
        try fixture.git("-c", "pack.writeReverseIndex=true", "repack", "-q", "-a", "-d", "-f")
        return fixture
    }

    private static func pack(_ fixture: Fixture, _ suffix: String) throws -> URL {
        let directory = URL(fileURLWithPath: fixture.path + "/.git/objects/pack")
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        return try #require(files.first { $0.pathExtension == suffix })
    }

    /// Replaces a file of the pack, which git makes read-only.
    private static func replace(_ url: URL, with data: Data) throws {
        try FileManager.default.removeItem(at: url)
        try data.write(to: url)
    }

    private static func compare(_ fixture: Fixture, _ comment: Comment) throws {
        let repository = try fixture.open()
        let head = try #require(try repository.head().commitID)
        let old = try repository.resolve("main~900")
        // Twice: the second walk finds what the first one read ahead.
        for _ in 0..<2 {
            let log = try repository.log().map { "\($0.id.hex) \($0.summary)" }
            #expect(try log == fixture.git("log", "--format=%H %s").lines, comment)
            let touching = try repository.log(path: "a/file").map(\.id.hex)
            #expect(try touching == fixture.git("log", "--format=%H", "--", "a/file").lines, comment)
            let counts = try repository.aheadBehind(local: head, upstream: old)
            #expect(
                try "\(counts.ahead)\t\(counts.behind)"
                    == fixture.git("rev-list", "--left-right", "--count", "main...main~900"), comment)
            #expect(try repository.mergeBase(head, old)?.hex == fixture.git("merge-base", "main", "main~900"), comment)
        }
    }

    @Test func longWalksAnswerLikeGitWhateverTheReverseIndexSays() throws {
        let fixture = try Self.history(3000)
        defer { fixture.cleanUp() }
        try Self.compare(fixture, "as git packed it")

        let url = try Self.pack(fixture, "rev")
        let valid = try Data(contentsOf: url)
        // The header is 12 bytes, then come four per object and two hashes.
        let table = 12..<(valid.count - 40)
        var backwards = valid.prefix(12)
        for start in stride(from: table.upperBound - 4, through: table.lowerBound, by: -4) {
            backwards += valid[start..<(start + 4)]
        }
        try Self.replace(url, with: backwards + valid.suffix(40))
        try Self.compare(fixture, "in the wrong order")

        var wild = valid
        for index in table where index % 3 == 0 { wild[index] = 0xFF }
        try Self.replace(url, with: wild)
        try Self.compare(fixture, "positions that do not exist")

        try Self.replace(url, with: valid.prefix(valid.count / 2))
        try Self.compare(fixture, "cut short")

        try FileManager.default.removeItem(at: url)
        try Self.compare(fixture, "no reverse index")
    }

    @Test func aDamagedCommitThatIsReadAheadIsReportedOrFoundElsewhere() throws {
        let fixture = try Self.history(3000)
        defer { fixture.cleanUp() }
        let index = try Self.pack(fixture, "idx").path
        let victim = try fixture.git("rev-parse", "main~1200")
        let raw = try fixture.git("cat-file", "commit", victim)
        let listing = try fixture.git("-c", "alias.list=!git show-index <'\(index)'", "list").lines
        let entry = try #require(listing.first { $0.contains(victim) })
        let offset = try #require(Int(entry.prefix { $0 != " " }))
        let expected = try fixture.git("log", "--format=%H").lines

        let url = try Self.pack(fixture, "pack")
        var data = try Data(contentsOf: url)
        for position in (offset + 6)..<(offset + 30) { data[position] ^= 0x5A }
        try Self.replace(url, with: data)
        #expect(throws: GitError.self) { try fixture.open().log() }

        // A second, loose copy of the commit.
        try fixture.write("commit", raw + "\n")
        let copy = try Fixture()
        defer { copy.cleanUp() }
        try copy.write("commit", raw)
        var written = try copy.git("hash-object", "-t", "commit", "-w", "--literally", "commit")
        if written != victim {
            try copy.write("commit", raw + "\n")
            written = try copy.git("hash-object", "-t", "commit", "-w", "--literally", "commit")
        }
        try #require(written == victim)
        let name = victim.prefix(2) + "/" + victim.dropFirst(2)
        try fixture.write(
            ".git/objects/\(name)", Data(contentsOf: URL(fileURLWithPath: "\(copy.path)/.git/objects/\(name)")))
        #expect(try fixture.open().log().map(\.id.hex) == expected)
    }

    @Test func walksFromManyThreadsAgree() async throws {
        let fixture = try Self.history(3000)
        defer { fixture.cleanUp() }
        let expected = try fixture.git("log", "--format=%H").lines
        let repository = try fixture.open()
        try await withThrowingTaskGroup(of: [String].self) { group in
            for _ in 0..<8 { group.addTask { try repository.log().map(\.id.hex) } }
            for _ in 0..<4 {
                group.addTask {
                    repository.purgeCaches(); return expected
                }
            }
            for try await log in group { #expect(log == expected) }
        }
    }

    @Test func boundedCacheKeepsRecentValuesWithinItsBudget() {
        let cache = BoundedCache<Int, Int>(limit: 100)
        for key in 0..<1000 {
            cache.insert(key, for: key, cost: 10)
            #expect(cache[key] == key)
            // The four before it: half of the budget is never dropped at once.
            for recent in max(0, key - 4)..<key { #expect(cache[recent] == recent) }
        }
        #expect((0..<1000).count { cache[$0] != nil } <= 10)
        cache.insert(1, for: -1, cost: 26)
        #expect(cache[-1] == nil)
        cache.removeAll()
        #expect(cache[999] == nil)
    }
}
