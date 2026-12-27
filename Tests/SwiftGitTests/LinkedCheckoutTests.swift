import Foundation
import SwiftGit
import Testing

@Suite struct LinkedCheckoutTests {
    @Test func linkedCheckout() throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        try f.write("dir/a", "content")
        try f.write(".gitignore", "*.log")
        try f.commit("base")
        let repo = try f.open()
        let path = URL(fileURLWithPath: f.path + "-link")
        defer { try? FileManager.default.removeItem(at: path) }
        let branch = try repo.createBranch("agent")
        let linked = try repo.createWorktree(at: path, branch: branch)
        #expect(try f.git("-C", path.path, "status", "--porcelain").isEmpty)
        #expect(try f.git("-C", path.path, "branch", "--show-current") == "agent")
        #expect(throws: GitError.self) { try repo.switchBranch(to: branch) }
        #expect(repo.worktrees().first { !$0.isMain }?.branchName == branch.name)
        try f.git("worktree", "lock", path.path)
        #expect(repo.worktrees().first { !$0.isMain }?.isLocked == true)
        #expect(throws: GitError.self) { try repo.removeWorktree(linked) }
        try f.git("worktree", "unlock", path.path)
        try Data("edit".utf8).write(to: path.appending(path: "dir/a"))
        #expect(throws: GitError.self) { try repo.removeWorktree(linked) }
        try Data("content".utf8).write(to: path.appending(path: "dir/a"))
        let extra = path.appending(path: "keep.log")
        try Data([1]).write(to: extra)
        #expect(throws: GitError.self) { try repo.removeWorktree(linked) }
        try FileManager.default.removeItem(at: extra)
        try repo.removeWorktree(linked)
        #expect(!FileManager.default.fileExists(atPath: path.path))
        let detached = try repo.createWorktree(at: path, detachedAt: branch.tip)
        #expect(try Repository(at: path).head() == .detached(branch.tip))
        try repo.removeWorktree(detached)
        #expect(repo.worktrees().count == 1)
    }
}
