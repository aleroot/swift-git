import Foundation
import SwiftGit
import Testing

@Suite struct StashTests {
    @Test func roundTrip() throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        try f.write("a", "base")
        try f.write("b", "delete")
        try f.commit("base")
        try f.write("a", "staged")
        try f.write("c", "add")
        try f.git("add", "a", "c")
        try f.write("a", "working")
        try f.remove("b")
        try f.write("untracked", "mine")
        let repo = try f.open()
        let author = Signature(name: "Test", email: "test@example.com", timestamp: 1700000000, timeZoneOffsetMinutes: 0)
        let before = try f.git("status", "--porcelain")
        let id = try repo.stash(message: "session", author: author)
        #expect(try f.git("status", "--porcelain") == "?? untracked")
        #expect(try f.git("rev-parse", "stash@{0}") == id.hex)
        #expect(try repo.stashes().first?.newID == id)
        try repo.applyStash(id)
        #expect(try f.git("status", "--porcelain") == before)
        #expect(try f.git("show", ":a") == "staged")
        #expect(try String(contentsOfFile: f.path + "/a", encoding: .utf8) == "working")
        #expect(throws: GitError.self) { try repo.applyStash(id) }
        let second = try repo.stash(message: "again", author: author)
        #expect(try repo.stashes().map(\.newID) == [second, id])
        try f.git("stash", "apply", "--index")
        #expect(try f.git("status", "--porcelain") == before)
    }
}
