// What the library does with data it cannot trust and with a repository that changes under it:
// damaged files must raise a `GitError` or yield a result, never crash or hang, and concurrent
// readers must stay correct while git rewrites the repository.

import Foundation
import Testing
import zlib

@testable import SwiftGit

@Suite(.serialized) struct DamagedRepositoryTests {
    /// A repository with a bit of everything: packs, a commit-graph, loose objects, a conflict.
    private static func fixture(indexVersion: Int) throws -> Fixture {
        let fixture = try Fixture()
        try fixture.populate()
        try fixture.git("repack", "-adq")
        try fixture.git("commit-graph", "write", "--reachable")
        try fixture.git("checkout", "-q", "-b", "other", "HEAD~2")
        try fixture.write("README.md", "# Other\n")
        try fixture.commit("other side")
        try fixture.git("checkout", "-q", "main")
        _ = try? fixture.git("merge", "-q", "other")
        try fixture.write("untracked.txt", "new\n")
        try fixture.write("big.txt", "rewritten\n")
        try fixture.git("update-index", "--index-version", "\(indexVersion)")
        return fixture
    }

    /// Everything a viewer asks of a repository; errors are expected, crashes are not.
    private static func exercise(_ fixture: Fixture, ids: [ObjectID]) {
        guard let repository = try? fixture.openIsolated() else { return }
        _ = try? repository.status()
        _ = try? repository.diff(.workingTree()).unifiedText
        _ = try? repository.diff(.staged)
        _ = try? repository.branches()
        if let commits = try? repository.log(limit: 20) {
            for commit in commits.prefix(4) { _ = try? repository.diff(.commit(commit.id)) }
            if let first = commits.first, let last = commits.last {
                _ = try? repository.aheadBehind(local: first.id, upstream: last.id)
                _ = try? repository.mergeBase(first.id, last.id)
            }
        }
        _ = try? repository.log(limit: 5, path: "src")
        for id in ids {
            _ = try? repository.header(of: id)
            _ = try? repository.object(id)
        }
    }

    private static func damage(_ original: Data, using generator: inout SeededGenerator) -> Data {
        var bytes = [UInt8](original)
        guard !bytes.isEmpty else { return original }
        switch Int.random(in: 0..<5, using: &generator) {
        case 0:
            // A handful of flipped bytes.
            for _ in 0..<Int.random(in: 1...8, using: &generator) {
                bytes[Int.random(in: 0..<bytes.count, using: &generator)] = UInt8.random(in: 0...255, using: &generator)
            }
        case 1:
            bytes.removeLast(Int.random(in: 1...min(bytes.count, 64), using: &generator))
        case 2:
            bytes = Array(bytes.prefix(Int.random(in: 0..<bytes.count, using: &generator)))
        case 3:
            // A run of one value: sizes, counts and offsets that point nowhere sensible.
            let start = Int.random(in: 0..<bytes.count, using: &generator)
            let value: UInt8 = [0x00, 0xFF, 0x7F, 0x80].randomElement(using: &generator) ?? 0
            for index in start..<min(bytes.count, start + Int.random(in: 1...16, using: &generator)) {
                bytes[index] = value
            }
        default:
            let start = Int.random(in: 0..<bytes.count, using: &generator)
            bytes.insert(
                contentsOf: (0..<Int.random(in: 1...32, using: &generator)).map { _ in
                    UInt8.random(in: 0...255, using: &generator)
                }, at: start)
        }
        return Data(bytes)
    }

    @Test(arguments: [2, 4])
    func survivesDamagedFiles(indexVersion: Int) throws {
        let fixture = try Self.fixture(indexVersion: indexVersion)
        defer { fixture.cleanUp() }
        let ids = try fixture.git("cat-file", "--batch-all-objects", "--batch-check").lines.compactMap {
            ObjectID(hex: String($0.prefix(40)))
        }
        let gitDirectory = fixture.path + "/.git/"
        let packs = try FileManager.default.contentsOfDirectory(atPath: gitDirectory + "objects/pack")
        var targets = ["index", "HEAD", "config", "objects/info/commit-graph", "packed-refs"]
        targets += packs.filter { $0.hasSuffix(".idx") || $0.hasSuffix(".pack") }.map { "objects/pack/" + $0 }
        try fixture.git("pack-refs", "--all")

        var generator = SeededGenerator(state: UInt64(indexVersion) * 977)
        for target in targets {
            let url = URL(fileURLWithPath: gitDirectory + target)
            guard let original = try? Data(contentsOf: url) else { continue }
            let permissions = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions]
            try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path)
            for _ in 0..<60 {
                try Self.damage(original, using: &generator).write(to: url, options: .atomic)
                Self.exercise(fixture, ids: ids)
            }
            try original.write(to: url, options: .atomic)
            if let permissions {
                try FileManager.default.setAttributes([.posixPermissions: permissions], ofItemAtPath: url.path)
            }
        }
        // Restored, the repository reads as before.
        #expect(try fixture.openIsolated().log().map(\.id.hex) == (try fixture.git("rev-list", "HEAD").lines))
    }

    @Test func survivesArbitraryBytes() throws {
        var generator = SeededGenerator(state: 99)
        func bytes(_ count: Int, from alphabet: [UInt8]? = nil) -> [UInt8] {
            (0..<count).map { _ in
                alphabet?.randomElement(using: &generator) ?? UInt8.random(in: 0...255, using: &generator)
            }
        }
        let id = try #require(ObjectID(hex: String(repeating: "ab", count: 20)))
        let treeish = Array("0123456789 abc/\u{0}".utf8)
        let commitish = Array("tree parent author committer gpgsig <> 0123456789abcdef+-\n ".utf8)
        let globish = Array("*?[]!^-\\/:abAB.[:alpha:][:upper:]".utf8)

        for round in 0..<3000 {
            let length = Int.random(in: 0...200, using: &generator)
            _ = try? Tree(id: id, data: bytes(length, from: round % 2 == 0 ? treeish : nil))
            _ = try? Commit(id: id, data: bytes(length, from: round % 2 == 0 ? commitish : nil))
            _ = try? CommitNode(id: id, data: bytes(length, from: commitish))
            _ = CommitNode(headers: bytes(length, from: commitish), isComplete: false)
            _ = try? Tag(id: id, data: bytes(length, from: commitish))
            _ = GitConfig(
                parsing: String(decoding: bytes(length, from: Array("[]\"\\ =#;\n\tabc.".utf8)), as: UTF8.self))

            let delta = bytes(Int.random(in: 0...60, using: &generator))
            let base = bytes(Int.random(in: 0...60, using: &generator))
            _ = delta.withSpan { delta in try? Delta.apply(delta, to: base) }

            let stream = bytes(Int.random(in: 0...80, using: &generator))
            stream.withUnsafeBytes { stream in
                _ = try? Inflater.inflate(stream, size: Int.random(in: 0...300, using: &generator))
            }

            let pattern = bytes(Int.random(in: 0...24, using: &generator), from: globish)
            let text = bytes(Int.random(in: 0...40, using: &generator), from: globish)
            for isPathname in [false, true] {
                for foldsCase in [false, true] {
                    let glob = Glob(pattern, isPathname: isPathname, foldsCase: foldsCase)
                    _ = text.withSpan { glob.matches($0) }
                }
            }
            _ = IgnoreRule(line: Substring(String(decoding: pattern, as: UTF8.self)), foldsCase: false)
            _ = TextDiff.hunks(
                old: bytes(length, from: Array("ab\n".utf8)), new: bytes(length, from: Array("ab\n".utf8)),
                context: round % 4)
        }
    }

    /// Trees nested deeper than any thread's stack could follow raise an error.
    @Test func refusesBottomlessTrees() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        // Written as loose objects directly: one git process per level would take minutes.
        func store(_ type: ObjectType, _ content: [UInt8]) throws -> ObjectID {
            let id = ObjectHasher.id(of: type, content: content, algorithm: .sha1)
            let object = Array("\(type.rawValue) \(content.count)".utf8) + [0] + content
            var compressed = [UInt8](repeating: 0, count: Int(compressBound(uLong(object.count))))
            var length = uLongf(compressed.count)
            #expect(compress2(&compressed, &length, object, uLong(object.count), 1) == Z_OK)
            let hex = id.hex
            let directory = fixture.path + "/.git/objects/" + hex.prefix(2)
            try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
            try Data(compressed.prefix(Int(length))).write(to: URL(fileURLWithPath: directory + "/" + hex.dropFirst(2)))
            return id
        }
        let empty = try store(.tree, [])
        var deep = try store(.tree, Array("100644 file".utf8) + [0] + (try store(.blob, Array("content\n".utf8))).bytes)
        for _ in 0..<6000 {
            deep = try store(.tree, Array("40000 d".utf8) + [0] + deep.bytes)
        }
        let repository = try fixture.openIsolated()
        #expect(try repository.object(deep).type == .tree)
        #expect(throws: GitError.self) { try repository.changes(.between(empty, deep)) }
    }
}

@Suite struct ConcurrencyTests {
    /// Readers on many threads while git commits, repacks and switches branches underneath.
    @Test func readersStayCorrectWhileGitWrites() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        try fixture.populate()
        let repository = try fixture.openIsolated()
        let isDone = Counter()

        try await withThrowingTaskGroup(of: Int.self) { group in
            for reader in 0..<8 {
                group.addTask {
                    var calls = 0
                    while isDone.peek() == 0 {
                        // The repository may be caught halfway through a change; what is
                        // read must still be well formed.
                        switch (reader + calls) % 5 {
                        case 0: _ = try? repository.status()
                        case 1: _ = try? repository.diff(.workingTree()).unifiedText
                        case 2:
                            if let commits = try? repository.log(limit: 30), let first = commits.first,
                                let last = commits.last
                            {
                                _ = try? repository.aheadBehind(local: first.id, upstream: last.id)
                            }
                        case 3: _ = try? repository.log(path: "big.txt")
                        default:
                            if let head = try? repository.head().commitID { _ = try? repository.diff(.commit(head)) }
                        }
                        calls += 1
                        // Leave the writer a turn even on machines with eight or fewer cores.
                        await Task.yield()
                    }
                    return calls
                }
            }
            group.addTask {
                defer { _ = isDone.next() }
                for round in 0..<12 {
                    try fixture.write("src/round\(round).swift", "let round = \(round)\n")
                    try fixture.write("big.txt", String(repeating: "round \(round)\n", count: 300))
                    try fixture.commit("round \(round)")
                    if round % 4 == 1 { try fixture.git("gc", "-q") }
                    if round % 4 == 2 { try fixture.git("commit-graph", "write", "--reachable") }
                    if round % 3 == 0 {
                        try fixture.git("checkout", "-q", "-B", "topic")
                    } else {
                        try fixture.git("checkout", "-q", "-B", "main")
                    }
                    try fixture.write("scratch.txt", "uncommitted \(round)\n")
                }
                return 0
            }
            var calls = 0
            for try await count in group { calls += count }
            #expect(calls > 0)
        }

        // Once git is done, every answer is the settled one again.
        let status = try repository.status()
        #expect(status.porcelain == (try fixture.porcelain()))
        #expect(try repository.log().map(\.id.hex) == (try fixture.git("rev-list", "HEAD").lines))
        #expect(
            try repository.diff(.workingTree()).unifiedText.isEmpty
                == (try fixture.git("status", "--porcelain").isEmpty))
    }
}
