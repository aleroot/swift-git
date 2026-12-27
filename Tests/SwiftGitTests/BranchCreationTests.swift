import SwiftGit
import Testing

@Suite struct BranchCreationTests {
    @Test func createAndSwitch() throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        try f.commit("base")
        try f.git("config", "user.name", "Test")
        try f.git("config", "user.email", "test@example.com")
        let repo = try f.open()
        let branch = try repo.createBranch("agent/task")
        #expect(try repo.head().branchName == "main")
        #expect(try f.git("rev-parse", branch.name) == branch.tip.hex)
        try repo.switchBranch(to: branch)
        #expect(try repo.reflog().first?.message == "checkout: moving from main to agent/task")
        #expect(try repo.reflog(branch.referenceName).first?.newID == branch.tip)
        try f.git("pack-refs", "--all")
        for invalid in ["main", "agent", "agent/task", "main/nested", "../HEAD", "bad.lock", "HEAD", "-foo"] {
            #expect(throws: GitError.self) { try repo.createBranch(invalid) }
        }
        #expect(try repo.head().branchName == branch.name)
    }
}

extension BranchCreationTests {
    @Test func leavesUnbornHeadAlone() throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        try f.commit("base")
        let repository = try f.open()
        let tip = try repository.resolve("main")
        try f.git("switch", "--orphan", "pending")
        #expect(throws: GitError.self) { try repository.createBranch("pending", from: tip) }
        #expect(try repository.head() == .branch(name: "pending", tip: nil))
    }
}
