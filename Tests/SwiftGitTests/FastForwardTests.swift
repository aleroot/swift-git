import Foundation
import Testing

@testable import SwiftGit

@Suite struct FastForwardTests {
    private func makeBranches(_ f: Fixture) throws {
        try f.write("a", "base")
        try f.write("other", "same")
        try f.write("removed", "main only")
        try f.commit("base")
        try f.git("switch", "-c", "feature/ui")
        try f.write("a", "feature")
        try f.remove("removed")
        try f.write("new/bin/tool", "script")
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: f.path + "/new/bin/tool")
        try f.commit("feature")
        try f.git("switch", "main")
    }

    @Test(arguments: ["sha1", "sha256"])
    func fastForwardMatchesGit(format: String) throws {
        let f = try Fixture(["init", "-q", "-b", "main", "--object-format=\(format)"])
        defer { f.cleanUp() }
        try makeBranches(f)
        try f.git("pack-refs", "--all")
        try f.git("update-index", "--index-version=4")
        let oracle = try Fixture(["init", "-q", "-b", "main", "--object-format=\(format)"])
        defer { oracle.cleanUp() }
        try makeBranches(oracle)
        try oracle.git("merge", "--ff-only", "feature/ui")

        let repo = try Repository(at: URL(fileURLWithPath: f.path), environment: .isolated)
        let feature = try #require(repo.branches(.local).first { $0.name == "feature/ui" })
        let headLogBefore = try FileSystem.contents(of: f.path + "/.git/logs/HEAD")
        try repo.mergeFastForward(feature)
        #expect(try repo.head() == .branch(name: "main", tip: feature.tip))
        #expect(try f.git("symbolic-ref", "HEAD") == "refs/heads/main")
        #expect(try f.git("rev-parse", "HEAD") == feature.tip.hex)
        #expect(try f.git("rev-parse", "feature/ui") == feature.tip.hex)
        #expect(try f.git("status", "--porcelain") == oracle.git("status", "--porcelain"))
        #expect(try f.git("status", "--porcelain").isEmpty)
        #expect(try repo.status().isClean)
        #expect(try f.git("ls-files", "--stage") == oracle.git("ls-files", "--stage"))
        #expect(try f.git("rev-parse", "HEAD^{tree}") == oracle.git("rev-parse", "HEAD^{tree}"))
        #expect(try f.git("write-tree") == f.git("rev-parse", "HEAD^{tree}"))
        // The index keeps its version 4 layout through the rewrite.
        let bytes = try FileSystem.contents(of: f.path + "/.git/index")
        let indexBytes = try #require(bytes)
        #expect(Array(indexBytes[4..<8]) == [0, 0, 0, 4])
        #expect(FileSystem.text(of: f.path + "/a") == "feature")
        #expect(!FileSystem.isFile(f.path + "/removed"))
        #expect(FileSystem.text(of: f.path + "/new/bin/tool") == "script")
        #expect(
            try FileManager.default.attributesOfItem(atPath: f.path + "/new/bin/tool")[.posixPermissions] as? Int
                == FileManager.default.attributesOfItem(atPath: oracle.path + "/new/bin/tool")[.posixPermissions]
                as? Int)
        #expect(!FileSystem.isFile(f.path + "/.git/index.lock"))
        #expect(!FileSystem.isFile(f.path + "/.git/HEAD.lock"))
        #expect(!FileSystem.isFile(f.path + "/.git/refs/heads/main.lock"))
        // No identity configured: the fast-forward appends no reflog entry.
        #expect(try FileSystem.contents(of: f.path + "/.git/logs/HEAD") == headLogBefore)
    }

    @Test func preservesUnrelatedChanges() throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        try makeBranches(f)
        try f.write("other", "staged")
        try f.git("add", "other")
        try f.write("other", "working")
        try f.write("untracked", "mine")
        let repo = try f.openIsolated()
        let before = try f.git("status", "--porcelain")
        let tip = try repo.resolve("feature/ui")
        try repo.mergeFastForward(to: "feature/ui")
        #expect(try f.git("status", "--porcelain") == before)
        #expect(try f.git("show", ":other") == "staged")
        #expect(FileSystem.text(of: f.path + "/other") == "working")
        #expect(FileSystem.text(of: f.path + "/untracked") == "mine")
        #expect(try f.git("rev-parse", "HEAD") == tip.hex)
        #expect(try f.git("rev-parse", "main") == tip.hex)
    }

    @Test func refusesNonDescendant() throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        try makeBranches(f)
        try f.write("diverged", "main only")
        try f.commit("diverged")
        let repo = try f.openIsolated()
        let before = try FileSystem.contents(of: f.path + "/.git/index")
        let tip = try repo.resolve("main")
        #expect(throws: GitError.self) { try repo.mergeFastForward(to: "feature/ui") }
        #expect(try repo.head() == .branch(name: "main", tip: tip))
        #expect(try FileSystem.contents(of: f.path + "/.git/index") == before)
        #expect(FileSystem.text(of: f.path + "/a") == "base")
        #expect(FileSystem.text(of: f.path + "/removed") == "main only")
        #expect(try f.git("status", "--porcelain").isEmpty)
        // A target that is an ancestor of the current tip is not a fast-forward either.
        try repo.switchBranch(to: "feature/ui")
        #expect(throws: GitError.self) { try repo.mergeFastForward(to: "main") }
    }

    @Test func alreadyUpToDateIsNoOp() throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        try f.git("config", "user.name", "Test")
        try f.git("config", "user.email", "test@example.com")
        try makeBranches(f)
        try f.git("branch", "same", "main")
        let repo = try f.openIsolated()
        let tip = try repo.resolve("main")
        let before = try FileSystem.contents(of: f.path + "/.git/index")
        let headBefore = try repo.reflog()
        let branchBefore = try repo.reflog("refs/heads/main")
        try repo.mergeFastForward(to: "same")
        try repo.mergeFastForward(to: "main")
        #expect(try repo.head() == .branch(name: "main", tip: tip))
        #expect(try FileSystem.contents(of: f.path + "/.git/index") == before)
        #expect(try repo.reflog() == headBefore)
        #expect(try repo.reflog("refs/heads/main") == branchBefore)
        #expect(!FileSystem.isFile(f.path + "/.git/HEAD.lock"))
        #expect(!FileSystem.isFile(f.path + "/.git/index.lock"))
    }

    @Test func refusesDetachedUnbornAndRemote() throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        try makeBranches(f)
        try f.git("update-ref", "refs/remotes/origin/main", "HEAD")
        let repo = try f.openIsolated()
        let remote = try #require(repo.branches(.remote).first)
        #expect(throws: GitError.self) { try repo.mergeFastForward(remote) }
        try f.git("switch", "--detach")
        #expect(throws: GitError.self) { try repo.mergeFastForward(to: "feature/ui") }
        try f.git("switch", "--orphan", "fresh")
        #expect(throws: GitError.self) { try repo.mergeFastForward(to: "feature/ui") }
        #expect(try repo.head() == .branch(name: "fresh", tip: nil))
    }

    @Test func staleOrMissingSelection() throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        try makeBranches(f)
        let repo = try f.openIsolated()
        let feature = try #require(repo.branches(.local).first { $0.name == "feature/ui" })
        try f.git("branch", "-f", "feature/ui", "main")
        #expect(throws: GitError.staleChange(path: "refs/heads/feature/ui")) {
            try repo.mergeFastForward(feature)
        }
        #expect(throws: GitError.referenceNotFound("refs/heads/nope")) { try repo.mergeFastForward(to: "nope") }
        #expect(throws: GitError.self) { try repo.mergeFastForward(to: "../HEAD") }
        #expect(try repo.head().branchName == "main")
        #expect(FileSystem.text(of: f.path + "/a") == "base")
    }

    @Test(arguments: ["staged", "modified", "untracked", "deleted", "locked", "merge"])
    func rollsBackOnConflict(reason: String) throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        try makeBranches(f)
        switch reason {
        case "staged":
            try f.write("a", "staged")
            try f.git("add", "a")
            try f.write("a", "base")
        case "modified": try f.write("removed", "mine")
        case "untracked": try f.write("new/bin/tool", "mine")
        case "deleted": try f.remove("a")
        case "locked": try f.write(".git/index.lock", "busy")
        default: try f.write(".git/MERGE_HEAD", try f.git("rev-parse", "HEAD"))
        }
        let repo = try f.openIsolated()
        let tip = try repo.resolve("main")
        let before = try FileSystem.contents(of: f.path + "/.git/index")
        let expected: GitError
        switch reason {
        case "staged", "deleted": expected = .staleChange(path: "a")
        case "modified": expected = .staleChange(path: "removed")
        case "untracked": expected = .staleChange(path: "new/bin/tool")
        case "locked": expected = .io(path: try Repository.physical(f.path + "/.git") + "/index.lock", code: EEXIST)
        default: expected = .unsupported("operation in progress")
        }
        #expect(throws: expected) { try repo.mergeFastForward(to: "feature/ui") }
        #expect(try repo.head() == .branch(name: "main", tip: tip))
        #expect(try f.git("rev-parse", "main") == tip.hex)
        #expect(try FileSystem.contents(of: f.path + "/.git/index") == before)
        #expect(FileSystem.text(of: f.path + "/a") == (reason == "deleted" ? nil : "base"))
        #expect(FileSystem.text(of: f.path + "/removed") == (reason == "modified" ? "mine" : "main only"))
        #expect(FileSystem.text(of: f.path + "/new/bin/tool") == (reason == "untracked" ? "mine" : nil))
        #expect(FileSystem.text(of: f.path + "/.git/index.lock") == (reason == "locked" ? "busy" : nil))
        #expect(!FileSystem.isFile(f.path + "/.git/HEAD.lock"))
        #expect(!FileSystem.isFile(f.path + "/.git/refs/heads/main.lock"))
    }

    @Test func writesBranchAndHeadReflogs() throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        try f.git("config", "user.name", "Test")
        try f.git("config", "user.email", "test@example.com")
        try makeBranches(f)
        let repo = try f.openIsolated()
        let old = try repo.resolve("main")
        let tip = try repo.resolve("feature/ui")
        try repo.mergeFastForward(to: "feature/ui")
        let branchLog = try repo.reflog("refs/heads/main")
        #expect(branchLog.first?.message == "merge feature/ui: Fast-forward")
        #expect(branchLog.first?.oldID == old)
        #expect(branchLog.first?.newID == tip)
        let headLog = try repo.reflog()
        #expect(headLog.first?.message == "merge feature/ui: Fast-forward")
        #expect(headLog.first?.oldID == old)
        #expect(headLog.first?.newID == tip)
        #expect(
            try f.git("log", "-g", "--format=%gs", "refs/heads/main").lines.first == "merge feature/ui: Fast-forward")
    }

    @Test func refusesCurrentBranchCheckedOutElsewhere() throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        try makeBranches(f)
        let linked = f.path + "-linked"
        try f.git("worktree", "add", "--force", linked, "main")
        defer { try? FileManager.default.removeItem(atPath: linked) }
        let repo = try f.openIsolated()
        #expect(throws: GitError.unsupported("branch in use by another worktree")) {
            try repo.mergeFastForward(to: "feature/ui")
        }
        #expect(try repo.head().branchName == "main")
        #expect(FileSystem.text(of: f.path + "/a") == "base")
    }

    @Test func fastForwardInLinkedWorktree() throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        try f.git("config", "user.name", "Test")
        try f.git("config", "user.email", "test@example.com")
        try makeBranches(f)
        let linked = f.path + "-linked"
        try f.git("worktree", "add", "-b", "wt", linked, "main")
        defer { try? FileManager.default.removeItem(atPath: linked) }
        let repo = try Repository(at: URL(fileURLWithPath: linked), environment: .isolated)
        let tip = try repo.resolve("feature/ui")
        try repo.mergeFastForward(to: "feature/ui")
        #expect(try repo.head() == .branch(name: "wt", tip: tip))
        #expect(try Fixture.run(["status", "--porcelain"], in: linked).isEmpty)
        #expect(try Fixture.run(["rev-parse", "HEAD"], in: linked) == tip.hex)
        // The branch log is shared; the HEAD log belongs to the linked worktree.
        #expect(try repo.reflog("refs/heads/wt").first?.message == "merge feature/ui: Fast-forward")
        let gitDir = try Fixture.run(["rev-parse", "--absolute-git-dir"], in: linked)
        #expect(FileSystem.text(of: gitDir + "/logs/HEAD")?.contains("merge feature/ui: Fast-forward") == true)
        #expect(try f.git("rev-parse", "main") != tip.hex)
        #expect(try f.git("rev-parse", "wt") == tip.hex)
    }
}
