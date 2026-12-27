import SwiftGit
import Testing

@Suite struct FileQueryTests {
    @Test func pathsAndSearch() throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        try f.write("z", "\nmatch\nmatch")
        try f.write("b", "gone")
        try f.write(".gitignore", "*.log")
        try f.commit("base")
        try f.remove("b")
        try f.write("a/file", "match")
        try f.write("hidden.log", "match")
        let repo = try f.open()
        #expect(try repo.files() == [".gitignore", "b", "z"])
        #expect(try repo.files(.workingTree) == [".gitignore", "a/file", "z"])
        #expect(try repo.files(.untracked) == ["a/file"])
        #expect(try repo.search("match", limit: 1).map(\.line) == [2])
        #expect(try repo.search("match", in: .workingTree).map(\.path) == ["a/file", "z", "z"])
        var count = 0
        try repo.enumerateFiles { _ in
            count += 1; return false
        }
        #expect(count == 1)
    }
}
