import SwiftGit
import Testing

@Suite struct CommitWriteTests {
    @Test(arguments: ["sha1", "sha256"])
    func roundTrip(format: String) throws {
        let f = try Fixture(["init", "-q", "-b", "main", "--object-format=\(format)"])
        defer { f.cleanUp() }
        let repo = try Repository(at: f.open().workingDirectory!, environment: .isolated)
        let author = Signature(
            name: "Author", email: "author@example.com", timestamp: 1700000000, timeZoneOffsetMinutes: -90)
        try f.write("dir/a", "a")
        try f.write("dir.txt", "b")
        try repo.stage(repo.changes(.unstaged))
        let first = try repo.createCommit(message: "initial", author: author)
        #expect(try f.git("rev-parse", "HEAD") == first.hex)
        #expect(try f.git("write-tree") == f.git("rev-parse", "HEAD^{tree}"))
        #expect(throws: GitError.self) { try repo.createCommit(message: "empty", author: author) }
        try f.git("pack-refs", "--all")
        try f.write("dir/a", "changed")
        try f.git("add", "dir/a")
        try f.write("dir/a", "unstaged")
        let next = try repo.createCommit(message: "second\n\nbody", author: author)
        #expect(try repo.commit(next).parentIDs == [first])
        #expect(try repo.reflog().map(\.newID) == [next, first])
        #expect(try repo.reflog("refs/heads/main", limit: 1).first?.committer == author)
        #expect(try f.git("show", "HEAD:dir/a") == "changed")
        #expect(try f.git("rev-parse", "HEAD@{1}") == first.hex)
        try f.git("fsck", "--strict")
    }
}

extension CommitWriteTests {
    @Test func detachedAndRejectedSigning() throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        try f.commit("root")
        try f.git("switch", "--detach")
        try f.write("a", "new")
        try f.git("add", "a")
        let repo = try f.open()
        let author = Signature(
            name: "Author", email: "author@example.com", timestamp: 1700000000, timeZoneOffsetMinutes: 0)
        try f.git("config", "commit.gpgsign", "true")
        #expect(throws: GitError.self) { try repo.createCommit(message: "test", author: author) }
        try f.git("config", "commit.gpgsign", "false")
        let id = try repo.createCommit(message: "test", author: author)
        #expect(try repo.head() == .detached(id))
        #expect(try f.git("rev-parse", "HEAD") == id.hex)
    }
}

extension CommitWriteTests {
    @Test func respectsHeadLockDuringSymbolicCommit() throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        try f.commit("base")
        try f.write("a", "new")
        try f.git("add", "a")
        let repo = try f.open()
        let original = try repo.head()
        let log = try repo.reflog()
        let author = Signature(name: "Test", email: "test@example.com", timestamp: 1700000000, timeZoneOffsetMinutes: 0)
        try f.write(".git/HEAD.lock", "busy")
        #expect(throws: GitError.self) { try repo.createCommit(message: "busy", author: author) }
        #expect(try repo.head() == original)
        #expect(try repo.reflog() == log)
        try f.remove(".git/HEAD.lock")
        try repo.createCommit(message: "ready", author: author)
        #expect(try repo.head() != original)
    }
}
