import Foundation
import SwiftGit
import Testing

@Suite struct StageTests {
    @Test(arguments: ["sha1", "sha256"])
    func stageReviewedChanges(format: String) throws {
        let f = try Fixture(["init", "-q", "--object-format=\(format)"])
        defer { f.cleanUp() }
        try f.write("a", "one\ntwo\nthree")
        try f.write("b", "delete")
        try f.commit("base")
        try f.git("update-index", "--index-version=4")
        try f.write("a", "first\ntwo\nlast")
        try f.remove("b")
        try f.write("c", "add")
        let repo = try f.open()
        let changes = try repo.changes(.unstaged)
        let change = try #require(changes.first { $0.path == "a" })
        let patch = try repo.patch(for: change)
        let block: ChangeBlock = try #require(patch.blocks.first)
        let legacy: [RestoreBlock] = patch.restoreBlocks
        #expect(legacy == patch.blocks)
        try repo.stage(block)
        #expect(try f.git("show", ":a") == "first\ntwo\nthree")
        #expect(throws: GitError.self) { try repo.stage(block) }
        let remaining = try repo.changes(.unstaged)
        let before = try f.git("write-tree")
        try f.write("a", "late")
        #expect(throws: GitError.self) { try repo.stage(Array(remaining.reversed())) }
        #expect(try f.git("write-tree") == before)
        try repo.stage(repo.changes(.unstaged))
        #expect(try f.git("diff", "--name-only").isEmpty)
        #expect(try f.git("diff", "--cached", "--name-status") == "M\ta\nD\tb\nA\tc")
        #expect(try f.git("show", ":a") == "late")
    }

    @Test func firstAddAndIgnore() throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        try f.write(".gitignore", "tmp/\n*.dat\n")
        try f.write("src/.gitignore", "!ok.dat\n")
        try f.write("src/ok.dat", "bytes")
        let repo = try f.open()
        #expect(try repo.isIgnored("tmp/file"))
        #expect(try !repo.isIgnored("src/ok.dat"))
        #expect(try repo.isIgnored("src/no.dat"))
        try repo.stage(repo.changes(.unstaged))
        #expect(try f.git("show", ":src/ok.dat") == "bytes")
        #expect(try repo.changes(.unstaged).isEmpty)
    }
}
