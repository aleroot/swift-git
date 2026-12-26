import Foundation
import SwiftGit
import Testing

/// All writes go to a fresh fixture. Reset and result checks are outside the timed section.
@Suite(.enabled(if: Benchmark.isEnabled))
struct RestoreBenchmarks {
    @Test func restore() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        func git(_ args: String...) {
            Benchmark.run(["-c", "core.hooksPath=/dev/null", "-c", "commit.gpgSign=false"] + args, in: root.path)
        }
        git("init", "-q")
        let name = "5000.txt"
        let file = root.appending(path: name)
        let index = root.appending(path: ".git/index")
        let text = String(repeating: "abcdefghijklmno\n", count: 8192)
        let base = Data(text.utf8)
        let staged = Data(("first\n" + text + "last\n").utf8)
        let work = Data(("before\nfirst\n" + text + "last\nafter\n").utf8)
        for i in 0..<10_000 { try Data([65]).write(to: root.appending(path: "\(i).txt")) }
        try base.write(to: file)
        git("add", "-A")
        git("-c", "user.name=Test", "-c", "user.email=test@example.com", "commit", "-qm", "base")
        try staged.write(to: file)
        git("add", name)
        try work.write(to: file)
        let snapshot = try Data(contentsOf: index)
        let repo = try Repository(at: root, environment: .isolated)
        let edit = try #require(repo.unstagedChanges(forTrackedPaths: [name]).first)
        let change = try #require(repo.changes(.staged).first)
        let workingBlock = try #require(repo.patch(for: edit).restoreBlocks.first)
        let stagedBlock = try #require(repo.patch(for: change).restoreBlocks.first)

        func measure(_ label: String, reset: () throws -> Void, action: () throws -> Void) throws {
            var samples: [Double] = []
            for _ in 0..<17 {
                try reset()
                samples.append(try Benchmark.time(action))
            }
            print(String(format: "restore ms %@ %.3f", label, samples.dropFirst(2).sorted()[7]))
        }
        func resetWork() throws { try work.write(to: file) }
        func resetIndex() throws { try snapshot.write(to: index) }
        try measure("working", reset: resetWork) { try repo.restore(edit, in: .workingTree) }
        #expect(try Data(contentsOf: file) == staged)
        try measure("git working", reset: resetWork) { git("restore", "--worktree", "--", name) }
        #expect(try Data(contentsOf: file) == staged)
        try measure("working block", reset: resetWork) { try repo.restore(workingBlock, in: .workingTree) }
        #expect(try Data(contentsOf: file) == staged + Data("after\n".utf8))
        try measure("index", reset: resetIndex) { try repo.restore(change, in: .index) }
        #expect(try repo.changes(.staged).isEmpty)
        try measure("git index", reset: resetIndex) { git("restore", "--staged", "--", name) }
        #expect(try repo.changes(.staged).isEmpty)
        try measure(
            "racy index",
            reset: {
                try resetIndex()
                try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1)], ofItemAtPath: index.path)
            }
        ) { try repo.restore(change, in: .index) }
        #expect(try repo.changes(.staged).isEmpty)
        try measure("index block (reused blob)", reset: resetIndex) { try repo.restore(stagedBlock, in: .index) }
        let result = try #require(repo.changes(.staged).first?.new?.id)
        #expect(try Data(repo.blob(result)) == base + Data("last\n".utf8))
        let object = root.appending(path: ".git/objects/\(result.hex.prefix(2))/\(result.hex.dropFirst(2))")
        try measure(
            "index block (new blob)",
            reset: {
                try resetIndex()
                try fm.removeItem(at: object)
            }
        ) { try repo.restore(stagedBlock, in: .index) }
        #expect(try Data(repo.blob(result)) == base + Data("last\n".utf8))
    }
}
