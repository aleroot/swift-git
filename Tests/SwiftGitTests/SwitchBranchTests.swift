import Foundation
import Testing

@testable import SwiftGit

@Suite struct SwitchBranchTests {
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
    func roundTrip(format: String) throws {
        let f = try Fixture(["init", "-q", "-b", "main", "--object-format=\(format)"])
        defer { f.cleanUp() }
        try makeBranches(f)
        try f.git("pack-refs", "--all")
        try f.git("update-index", "--index-version=4")
        let repo = try f.open()
        let choices = try repo.branches(.local)
        #expect(choices.map(\.name) == ["feature/ui", "main"])
        let feature = try #require(choices.first)
        try repo.switchBranch(to: feature)
        #expect(try repo.head() == .branch(name: feature.name, tip: feature.tip))
        #expect(try repo.branches(.local).first(where: \.isCurrent)?.name == feature.name)
        #expect(try f.git("symbolic-ref", "HEAD") == feature.referenceName)
        #expect(try f.git("write-tree") == f.git("rev-parse", "HEAD^{tree}"))
        #expect(try f.git("status", "--porcelain").isEmpty)
        #expect(try repo.status().isClean)
        try repo.switchBranch(to: "main")
        #expect(try f.git("status", "--porcelain").isEmpty)
        #expect(FileSystem.text(of: f.path + "/a") == "base")
        #expect(FileSystem.text(of: f.path + "/removed") == "main only")
        #expect(!FileSystem.isFile(f.path + "/new/bin/tool"))
    }

    @Test func preservesUnrelatedChanges() throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        try makeBranches(f)
        try f.git("switch", "--detach")
        try f.write("other", "staged")
        try f.git("add", "other")
        try f.write("other", "working")
        try f.write("untracked", "mine")
        let repo = try f.open()
        let before = try f.git("status", "--porcelain")
        try repo.switchBranch(to: "feature/ui")
        #expect(try f.git("status", "--porcelain") == before)
        #expect(try f.git("show", ":other") == "staged")
        #expect(FileSystem.text(of: f.path + "/other") == "working")
        #expect(FileSystem.text(of: f.path + "/untracked") == "mine")
    }

    @Test(arguments: ["staged", "modified", "untracked", "deleted", "locked", "merge", "symlink"])
    func refusesUnsafeSwitch(reason: String) throws {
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
        case "merge": try f.write(".git/MERGE_HEAD", try f.git("rev-parse", "HEAD"))
        default: try FileManager.default.createSymbolicLink(atPath: f.path + "/new", withDestinationPath: ".git")
        }
        let repo = try f.open()
        let before = try FileSystem.contents(of: f.path + "/.git/index")
        #expect(throws: GitError.self) { try repo.switchBranch(to: "feature/ui") }
        #expect(try repo.head().branchName == "main")
        #expect(try FileSystem.contents(of: f.path + "/.git/index") == before)
        #expect(FileSystem.text(of: f.path + "/a") == (reason == "deleted" ? nil : "base"))
        #expect(FileSystem.text(of: f.path + "/removed") == (reason == "modified" ? "mine" : "main only"))
        #expect(FileSystem.text(of: f.path + "/new/bin/tool") == (reason == "untracked" ? "mine" : nil))
        #expect(FileSystem.text(of: f.path + "/.git/index.lock") == (reason == "locked" ? "busy" : nil))
        #expect(!FileSystem.isFile(f.path + "/.git/HEAD.lock"))
    }

    @Test func rollsBackAfterLateConflict() throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        try makeBranches(f)
        let repo = try f.open()
        let root = try Repository.physical(f.path)
        let checkout = try FileTransaction(root: root, git: root + "/.git")
        defer { checkout.cleanUp() }
        let changes = try repo.differ.changes(
            from: repo.commit(repo.resolve("main")).treeID,
            to: repo.commit(repo.resolve("feature/ui")).treeID)
        for change in changes {
            try checkout.prepare(change, repository: repo, trustMode: true)
        }
        try f.write("removed", "late save")
        #expect(throws: GitError.self) { try checkout.apply() }
        #expect(FileSystem.text(of: f.path + "/a") == "feature")
        try checkout.undo()
        #expect(FileSystem.text(of: f.path + "/a") == "base")
        #expect(FileSystem.text(of: f.path + "/removed") == "late save")
        #expect(!FileSystem.isFile(f.path + "/new/bin/tool"))
    }

    @Test func requiresExactLocalName() throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        try makeBranches(f)
        let repo = try f.open()
        try f.git("tag", "tag-only")
        try f.git("symbolic-ref", "refs/heads/alias", "refs/heads/feature/ui")
        for name in ["Feature/ui", "feature/UI", "alias", "tag-only", "missing"] {
            #expect(throws: GitError.referenceNotFound("refs/heads/" + name)) {
                try repo.switchBranch(to: name)
            }
        }
        let branch = try #require(repo.branches(.local).first { $0.name == "feature/ui" })
        try f.git("branch", "-D", branch.name)
        #expect(throws: GitError.staleChange(path: branch.referenceName)) { try repo.switchBranch(to: branch) }
        #expect(try repo.head().branchName == "main")
    }

    @Test func validatesSelection() throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        try makeBranches(f)
        let repo = try f.open()
        let branch = try #require(repo.branches(.local).first)
        try f.git("branch", "-f", branch.name, "main")
        #expect(throws: GitError.staleChange(path: branch.referenceName)) { try repo.switchBranch(to: branch) }
        try f.git("update-ref", "refs/remotes/origin/main", "HEAD")
        let remote = try #require(repo.branches(.remote).first)
        #expect(throws: GitError.self) { try repo.switchBranch(to: remote) }
        #expect(throws: GitError.self) { try repo.switchBranch(to: "../HEAD") }
        let linked = f.path + "-linked"
        try f.git("worktree", "add", linked, branch.name)
        defer { try? FileManager.default.removeItem(atPath: linked) }
        #expect(throws: GitError.self) { try repo.switchBranch(to: branch.name) }
        #expect(try repo.head().branchName == "main")
    }
}
