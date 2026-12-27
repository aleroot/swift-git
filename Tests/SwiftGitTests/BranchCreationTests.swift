import SwiftGit
import Testing

@Suite struct BranchCreationTests {
    @Test func createAndSwitch() throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        try f.commit("base")
        let repo = try f.open()
        let branch = try repo.createBranch("agent/task")
        #expect(try repo.head().branchName == "main")
        #expect(try f.git("rev-parse", branch.name) == branch.tip.hex)
        try repo.switchBranch(to: branch)
        try f.git("pack-refs", "--all")
        for invalid in ["main", "agent", "agent/task", "main/nested", "../HEAD", "bad.lock", "HEAD", "-foo"] {
            #expect(throws: GitError.self) { try repo.createBranch(invalid) }
        }
        #expect(try repo.head().branchName == branch.name)
    }
}
