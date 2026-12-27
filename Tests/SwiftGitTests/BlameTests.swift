import SwiftGit
import Testing

struct BlameTests {
    @Test func mergeRenameAndEditor() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        try fixture.write("old", "first\nsecond\nthird\nfourth\nfifth\n")
        try fixture.commit("base")
        try fixture.git("mv", "old", "file")
        try fixture.write("file", "first\nsecond\nthird\nfourth\nfive\n")
        try fixture.commit("rename and edit")
        try fixture.git("checkout", "-qb", "side")
        try fixture.write("file", "first\nsecond\nthird\nfourth\nfive\nsix")
        try fixture.commit("append")
        try fixture.git("checkout", "-q", "main")
        try fixture.write("file", "one\nsecond\nthird\nfourth\nfive\n")
        try fixture.commit("replace")
        try fixture.git("merge", "--no-edit", "side")
        let repository = try fixture.open()
        let blame = try #require(try repository.blame(path: "file"))
        #expect(blame.hunks[1].originalPath == "old")
        func compare(_ hunks: [BlameHunk], contents: String? = nil) throws {
            let args = ["blame", "--line-porcelain"] + (contents == nil ? [] : ["--contents", "-"]) + ["--", "file"]
            let native = try fixture.git(args, input: contents).split(separator: "\n").compactMap { row -> String? in
                let fields = row.split(separator: " ")
                guard fields.count >= 3, fields[0].count == 40 else { return nil }
                return fields.prefix(3).joined(separator: " ")
            }
            let actual = hunks.flatMap { hunk in
                zip(hunk.originalLines, hunk.lines).map { source, number in
                    [hunk.commitID?.hex ?? String(repeating: "0", count: 40), String(source), String(number)].joined(
                        separator: " ")
                }
            }
            #expect(actual == native)
        }
        try compare(blame.hunks)
        for text in ["local\none\nthird\nfourth\nfive\nsix", "second\nthird\nsix\n", ""] {
            try compare(blame.applying(contents: Array(text.utf8)), contents: text)
        }
    }

    @Test func absentAndLimited() throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let repo = try f.open()
        #expect(try repo.blame(path: "file") == nil)
        try f.write("file", "a\nb")
        try f.commit("two lines")
        var options = DiffOptions()
        options.maximumFileLines = 1
        #expect(throws: GitError.self) { try repo.blame(path: "file", options: options) }
        let blame = try #require(try repo.blame(path: "file"))
        #expect(blame.hunks.map(\.lines) == [1..<3])
        #expect(throws: GitError.self) { try blame.applying(contents: [0]) }
    }
}
