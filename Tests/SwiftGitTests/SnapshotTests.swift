import Foundation
import SwiftGit
import Testing

@Suite struct SnapshotTests {
    @Test func preservesBaselineAndChecksLaterEdits() throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        try f.write("a", "base")
        try f.commit("base")
        try f.write("a", "user staged")
        try f.git("add", "a")
        try f.write("a", "user working")
        try f.write("draft", "private")
        let repo = try f.open()
        let snapshot = try repo.snapshot()
        try f.write("a", "agent")
        try f.git("add", "a")
        try f.remove("draft")
        try f.write("new", "agent file")
        let changes = try repo.changes(since: snapshot)
        #expect(changes.index.map(\.path) == ["a"])
        #expect(changes.workingTree.map(\.path) == ["a", "draft", "new"])
        #expect(try repo.diff(since: snapshot).unifiedText.contains("-user working"))
        try f.write("new", "later")
        #expect(throws: GitError.self) { try repo.restore(snapshot, verifying: changes) }
        try f.write("new", "agent file")
        try repo.restore(snapshot, verifying: changes)
        #expect(try f.git("show", ":a") == "user staged")
        #expect(try String(contentsOfFile: f.path + "/a", encoding: .utf8) == "user working")
        #expect(try String(contentsOfFile: f.path + "/draft", encoding: .utf8) == "private")
        #expect(try repo.changes(since: snapshot).workingTree.isEmpty)
    }
}
