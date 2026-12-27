import Foundation
import Testing

@testable import SwiftGit

@Suite struct BranchDeletionTests {
    private func makeBranches(_ f: Fixture) throws {
        try f.write("a", "base")
        try f.commit("base")
        try f.git("branch", "topic")
        try f.git("branch", "agent/task")
        try f.git("switch", "-c", "ahead")
        try f.write("a", "ahead")
        try f.commit("ahead")
        try f.git("switch", "main")
    }

    @Test(arguments: ["sha1", "sha256"], [false, true])
    func deletesLooseAndPacked(format: String, packed: Bool) throws {
        let f = try Fixture(["init", "-q", "-b", "main", "--object-format=\(format)"])
        defer { f.cleanUp() }
        try makeBranches(f)
        if packed { try f.git("pack-refs", "--all") }
        let repo = try f.open()
        try repo.deleteBranch("topic")
        try repo.deleteBranch("agent/task")
        #expect(try repo.branches(.local).map(\.name) == ["ahead", "main"])
        #expect(try f.git("branch", "--format=%(refname)") == "refs/heads/ahead\nrefs/heads/main")
        #expect(throws: FixtureError.self) { try f.git("rev-parse", "--verify", "refs/heads/topic") }
        #expect(throws: FixtureError.self) { try f.git("rev-parse", "--verify", "refs/heads/agent/task") }
        #expect(!FileSystem.isFile(f.path + "/.git/refs/heads/topic"))
        #expect(!FileSystem.isFile(f.path + "/.git/refs/heads/topic.lock"))
        #expect(!FileSystem.isFile(f.path + "/.git/packed-refs.lock"))
        #expect(try repo.head().branchName == "main")
        #expect(try f.git("status", "--porcelain").isEmpty)
    }

    @Test func deletesLooseOverPacked() throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        try makeBranches(f)
        try f.git("pack-refs", "--all")
        // A loose ref at a new tip overrides the packed one; both must go.
        try f.git("branch", "-f", "topic", "ahead")
        let repo = try f.open()
        try repo.deleteBranch("topic", force: true)
        #expect(throws: FixtureError.self) { try f.git("rev-parse", "--verify", "refs/heads/topic") }
        #expect(!FileSystem.isFile(f.path + "/.git/refs/heads/topic"))
        #expect(!(FileSystem.text(of: f.path + "/.git/packed-refs") ?? "").contains("refs/heads/topic"))
    }

    @Test func preservesOtherPackedEntries() throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        try makeBranches(f)
        try f.git("tag", "-a", "v1", "-m", "tag")
        try f.git("pack-refs", "--all")
        let before = FileSystem.text(of: f.path + "/.git/packed-refs") ?? ""
        let refsBefore = try f.git("for-each-ref", "--format=%(refname) %(objectname)")
        let repo = try f.open()
        try repo.deleteBranch("agent/task")
        let after = FileSystem.text(of: f.path + "/.git/packed-refs") ?? ""
        #expect(after.split(separator: "\n").first == before.split(separator: "\n").first)
        #expect(!after.contains("refs/heads/agent/task"))
        #expect(after.contains("refs/heads/topic"))
        #expect(after.contains("refs/heads/main"))
        #expect(after.contains("refs/tags/v1"))
        #expect(after.split(separator: "\n").contains { $0.hasPrefix("^") })
        let expected = refsBefore.lines.filter { !$0.hasPrefix("refs/heads/agent/task ") }.joined(separator: "\n")
        #expect(try f.git("for-each-ref", "--format=%(refname) %(objectname)") == expected)
        #expect(try f.git("rev-parse", "v1^{commit}") == f.git("rev-parse", "main"))
    }

    @Test func refusesCurrentBranch() throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        try makeBranches(f)
        let repo = try f.open()
        #expect(throws: GitError.unsupported("cannot delete the current branch")) {
            try repo.deleteBranch("main")
        }
        #expect(throws: GitError.unsupported("cannot delete the current branch")) {
            try repo.deleteBranch("main", force: true)
        }
        #expect(try f.git("rev-parse", "--verify", "refs/heads/main") == f.git("rev-parse", "HEAD"))
    }

    @Test func refusesCheckedOutInWorktree() throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        try makeBranches(f)
        let linked = f.path + "-linked"
        try f.git("worktree", "add", linked, "topic")
        defer { try? FileManager.default.removeItem(atPath: linked) }
        let repo = try f.open()
        #expect(throws: GitError.unsupported("branch in use by another worktree")) {
            try repo.deleteBranch("topic", force: true)
        }
        #expect(try f.git("rev-parse", "--verify", "refs/heads/topic") == f.git("rev-parse", "main"))
    }

    @Test func refusesBranchBeingRebased() throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        try makeBranches(f)
        let linked = f.path + "-linked"
        try f.git("worktree", "add", linked, "topic")
        defer { try? FileManager.default.removeItem(atPath: linked) }
        let gitDir = try Fixture.run(["rev-parse", "--absolute-git-dir"], in: linked)
        try FileManager.default.createDirectory(atPath: gitDir + "/rebase-merge", withIntermediateDirectories: true)
        try "refs/heads/ahead\n".write(toFile: gitDir + "/rebase-merge/head-name", atomically: true, encoding: .utf8)
        let repo = try f.open()
        #expect(throws: GitError.unsupported("branch in use by another worktree")) {
            try repo.deleteBranch("ahead", force: true)
        }
        #expect(try f.git("rev-parse", "--verify", "refs/heads/ahead") != f.git("rev-parse", "main"))
    }

    @Test func forceOverridesUnmergedOnly() throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        try makeBranches(f)
        let repo = try f.open()
        #expect(throws: GitError.unsupported("branch not merged: ahead")) { try repo.deleteBranch("ahead") }
        #expect(try f.git("rev-parse", "--verify", "refs/heads/ahead") != f.git("rev-parse", "main"))
        try repo.deleteBranch("ahead", force: true)
        #expect(throws: FixtureError.self) { try f.git("rev-parse", "--verify", "refs/heads/ahead") }
    }

    @Test func refusesUnbornHeadWithoutForce() throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        try f.commit("base")
        try f.git("switch", "--orphan", "fresh")
        let repo = try f.open()
        #expect(throws: GitError.unsupported("unborn HEAD")) { try repo.deleteBranch("main") }
        #expect(try f.git("rev-parse", "--verify", "refs/heads/main") != "")
        try repo.deleteBranch("main", force: true)
        #expect(throws: FixtureError.self) { try f.git("rev-parse", "--verify", "refs/heads/main") }
    }

    @Test func refusesWhenRefLockIsHeld() throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        try makeBranches(f)
        let repo = try f.open()
        let tip = try f.git("rev-parse", "--verify", "refs/heads/topic")
        // Another writer's lock must stop the deletion and stay in place.
        try "".write(toFile: f.path + "/.git/refs/heads/topic.lock", atomically: true, encoding: .utf8)
        do {
            try repo.deleteBranch("topic", force: true)
            Issue.record("deletion succeeded despite the held lock")
        } catch {
            guard case .io(_, let code) = error, code == EEXIST else {
                Issue.record("unexpected error: \(error)")
                return
            }
        }
        #expect(try f.git("rev-parse", "--verify", "refs/heads/topic") == tip)
        #expect(FileManager.default.fileExists(atPath: f.path + "/.git/refs/heads/topic.lock"))
    }

    @Test func deletesPackedBranchWithSubBranches() throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        try f.commit("base")
        try f.git("config", "core.logAllRefUpdates", "false")
        // A loose sub-branch makes refs/heads/feature a directory; the branch itself lives
        // only in packed-refs. Git commands refuse this D/F mix, so write the packed entry.
        try f.git("branch", "feature/sub")
        let tip = try f.git("rev-parse", "main")
        let packed = f.path + "/.git/packed-refs"
        let header = "# pack-refs with: peeled fully-peeled sorted\n"
        let existing =
            FileManager.default.contents(atPath: packed).map { String(decoding: $0, as: UTF8.self) } ?? header
        try (existing + tip + " refs/heads/feature\n").write(toFile: packed, atomically: true, encoding: .utf8)
        let repo = try f.open()
        try repo.deleteBranch("feature")
        #expect(throws: FixtureError.self) { try f.git("rev-parse", "--verify", "refs/heads/feature") }
        #expect(try f.git("rev-parse", "--verify", "refs/heads/feature/sub") == tip)
        #expect(try f.git("status", "--porcelain").isEmpty)
    }

    @Test func removesReflogWithoutEntry() throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        try f.git("config", "user.name", "Test")
        try f.git("config", "user.email", "test@example.com")
        try makeBranches(f)
        try f.git("switch", "-c", "logged")
        try f.git("switch", "main")
        let log = f.path + "/.git/logs/refs/heads/logged"
        #expect(FileSystem.isFile(log))
        let headLog = try FileSystem.contents(of: f.path + "/.git/logs/HEAD")
        let repo = try f.open()
        try repo.deleteBranch("logged")
        #expect(!FileSystem.isFile(log))
        #expect(try FileSystem.contents(of: f.path + "/.git/logs/HEAD") == headLog)
    }

    @Test func staleTipRefused() throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        try makeBranches(f)
        let repo = try f.open()
        let tip = try repo.resolve("topic")
        try f.git("branch", "-f", "topic", "ahead")
        #expect(throws: GitError.staleChange(path: "refs/heads/topic")) {
            try repo.references.deleteBranch(named: "refs/heads/topic", expecting: tip)
        }
        #expect(try f.git("rev-parse", "topic") == f.git("rev-parse", "ahead"))
        #expect(!FileSystem.isFile(f.path + "/.git/refs/heads/topic.lock"))
        #expect(!FileSystem.isFile(f.path + "/.git/packed-refs.lock"))
    }

    @Test func missingAndInvalidNames() throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        try makeBranches(f)
        let repo = try f.open()
        #expect(throws: GitError.referenceNotFound("refs/heads/nope")) { try repo.deleteBranch("nope") }
        for name in ["../HEAD", "bad.lock", "a b", "x..y", "HEAD", "-x"] {
            #expect(throws: GitError.self) { try repo.deleteBranch(name) }
        }
    }

    @Test func packedOnlyWithoutLooseDirectory() throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        try makeBranches(f)
        try f.git("pack-refs", "--all")
        let agentDir = f.path + "/.git/refs/heads/agent"
        if FileSystem.isDirectory(agentDir) { try FileManager.default.removeItem(atPath: agentDir) }
        #expect(!FileSystem.isDirectory(agentDir))
        let repo = try f.open()
        try repo.deleteBranch("agent/task")
        #expect(throws: FixtureError.self) { try f.git("rev-parse", "--verify", "refs/heads/agent/task") }
        #expect(try repo.branches(.local).map(\.name) == ["ahead", "main", "topic"])
    }

    @Test func deletedNestedNameCanBeReused() throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        try makeBranches(f)
        let repo = try f.open()
        try repo.deleteBranch("agent/task")
        #expect(!FileSystem.isDirectory(f.path + "/.git/refs/heads/agent"))
        let branch = try repo.createBranch("agent")
        #expect(try f.git("rev-parse", "agent") == branch.tip.hex)
    }

    @Test func unreadablePackedRefsPreserveLooseTipAndReflog() throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        try makeBranches(f)
        try f.git("pack-refs", "--all")
        try f.git("branch", "-f", "topic", "ahead")
        let packed = f.path + "/.git/packed-refs"
        let log = f.path + "/.git/logs/refs/heads/topic"
        let before = try FileSystem.contents(of: log)
        let repo = try f.open()
        _ = try repo.branches(.local)  // Prime the listing cache.
        let fm = FileManager.default
        try fm.setAttributes([.posixPermissions: 0], ofItemAtPath: packed)
        defer { try? fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: packed) }
        guard !fm.isReadableFile(atPath: packed) else { return }
        #expect(throws: GitError.self) { try repo.deleteBranch("topic", force: true) }
        #expect(try FileSystem.contents(of: log) == before)
        try fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: packed)
        #expect(try f.git("rev-parse", "topic") == f.git("rev-parse", "ahead"))
    }

    @Test func linkedCheckoutInProgressBlocksDeletion() throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        try makeBranches(f)
        let linked = f.path + "-linked"
        try f.git("worktree", "add", linked, "ahead")
        defer { try? FileManager.default.removeItem(atPath: linked) }
        let git = try Fixture.run(["rev-parse", "--absolute-git-dir"], in: linked)
        let lock = try AtomicFile(git + "/HEAD", lock: true)
        defer { withExtendedLifetime(lock) {} }
        #expect(throws: GitError.self) { try f.open().deleteBranch("topic", force: true) }
        #expect(try f.git("rev-parse", "topic") == f.git("rev-parse", "main"))
    }
}
