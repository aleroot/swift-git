import Foundation
import SwiftGit
import Testing

@Suite struct ConflictResolutionTests {
    @Test(arguments: ["ours", "theirs", "manual"])
    func resolve(choice: String) throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        try f.write("a", "base")
        try f.commit("base")
        try f.git("switch", "-c", "feature")
        try f.write("a", "theirs")
        try f.commit("feature")
        try f.git("switch", "main")
        try f.write("a", "ours")
        try f.commit("main")
        _ = try? f.git("merge", "feature")
        let repo = try f.open()
        let conflict = try #require(try repo.conflict(at: "a"))
        #expect(try f.git("rev-parse", ":1:a") == conflict.base?.id?.hex)
        try f.write("a", "manual")
        #expect(throws: GitError.self) { try repo.resolveConflict(conflict, using: .ours) }
        let current = try #require(try repo.conflict(at: "a"))
        try repo.resolveConflict(current, using: choice == "ours" ? .ours : choice == "theirs" ? .theirs : .workingTree)
        #expect(try f.git("ls-files", "-u").isEmpty)
        #expect(try f.git("show", ":a") == choice)
        #expect(try String(contentsOfFile: f.path + "/a", encoding: .utf8) == choice)
        #expect(repo.state() == .merge)
    }
}
