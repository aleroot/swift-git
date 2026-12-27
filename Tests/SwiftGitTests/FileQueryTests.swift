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

extension FileQueryTests {
    @Test func summaryAndPreview() throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        try f.write("src/a", "a\nb\nc\n")
        try f.write("src/generated/x", "x")
        try f.commit("base")
        try f.write("src/a", "a\nnew\nmore\nc\n")
        try f.write("src/generated/x", "y")
        try f.write("src2/x", "z")
        let repo = try f.open()
        var options = DiffOptions()
        options.paths = ["src/"]
        options.excluding = ["src/generated"]
        let diff = try repo.diff(.unstaged, options: options)
        let stats = try repo.diffStats(.unstaged, options: options)
        #expect(stats.filesChanged == 1)
        #expect(stats.additions == 2 && stats.deletions == 1)
        #expect(try repo.status(options: options).entries.map(\.path) == ["src/a"])
        #expect(diff.preview(maximumBytes: diff.unifiedText.utf8.count).text == diff.unifiedText)
        #expect(diff.preview(maximumBytes: 1).omittedPaths == ["src/a"])
    }
}
