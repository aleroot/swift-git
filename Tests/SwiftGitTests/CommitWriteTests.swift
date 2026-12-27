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

extension CommitWriteTests {
    private var author: Signature {
        Signature(name: "Author", email: "author@example.com", timestamp: 1700000000, timeZoneOffsetMinutes: 0)
    }

    @Test func amendRewordsMessageKeepingTreeAndParents() throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        try f.write("a", "a\n")
        try f.git("add", "a")
        let repo = try f.open()
        let first = try repo.createCommit(message: "original", author: author)
        let amended = try repo.createCommit(message: "reworded\n\nbody", author: author, amend: true)
        #expect(amended != first)
        #expect(try repo.commit(amended).treeID == repo.commit(first).treeID)
        #expect(try repo.commit(amended).parentIDs == repo.commit(first).parentIDs)
        #expect(try repo.commit(amended).message == "reworded\n\nbody\n")
        #expect(try f.git("rev-parse", "HEAD") == amended.hex)
        #expect(try f.git("rev-list", "--count", "HEAD") == "1")
        // Matches git commit --amend: same tree, no parents, new message.
        #expect(try f.git("rev-parse", "HEAD^{tree}") == repo.commit(first).treeID.hex)
        #expect(try f.git("log", "-1", "--format=%P").isEmpty)
        #expect(try f.git("log", "-1", "--format=%s") == "reworded")
        #expect(try repo.reflog().first?.message.contains("commit (amend):") == true)
        try f.git("fsck", "--strict")
    }

    @Test func amendFoldsStagedEditsIntoHead() throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        try f.write("a", "base\n")
        try f.git("add", "a")
        let repo = try f.open()
        let first = try repo.createCommit(message: "first", author: author)
        try f.write("a", "changed\n")
        try f.git("add", "a")
        let amended = try repo.createCommit(message: "first", author: author, amend: true)
        #expect(try repo.commit(amended).treeID != repo.commit(first).treeID)
        #expect(try repo.commit(amended).parentIDs == repo.commit(first).parentIDs)
        #expect(try f.git("show", "HEAD:a") == "changed")
        #expect(try f.git("rev-list", "--count", "HEAD") == "1")
        try f.git("fsck", "--strict")
    }

    @Test func amendPreservesMergeParents() throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        try f.write("a", "a\n")
        try f.commit("base")
        try f.git("checkout", "-q", "-b", "side")
        try f.write("b", "b\n")
        try f.commit("side")
        try f.git("checkout", "-q", "main")
        try f.write("c", "c\n")
        try f.commit("main2")
        try f.git("merge", "-q", "--no-ff", "-m", "merge side", "side")
        let repo = try f.open()
        let merge = try repo.resolve("HEAD")
        let parents = try repo.commit(merge).parentIDs
        #expect(parents.count == 2)
        let amended = try repo.createCommit(message: "reworded merge", author: author, amend: true)
        #expect(try repo.commit(amended).parentIDs == parents)
        #expect(try repo.commit(amended).treeID == repo.commit(merge).treeID)
        #expect(try f.git("log", "-1", "--format=%P").split(separator: " ").map(String.init) == parents.map(\.hex))
        try f.git("fsck", "--strict")
    }

    @Test func amendRefusesUnbornHead() throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let repo = try f.open()
        let objects = try f.git("count-objects")
        #expect(throws: GitError.unsupported("amend requires an existing commit")) {
            try repo.createCommit(message: "x", author: author, amend: true)
        }
        #expect(try repo.log().isEmpty)
        // A refused amend writes no object.
        #expect(try f.git("count-objects") == objects)
    }
}
