import Foundation
import Testing

@testable import SwiftGit

@Suite struct RestoreTests {
    private func read(_ fixture: Fixture, _ path: String) throws -> Data {
        try Data(contentsOf: URL(fileURLWithPath: fixture.path + "/" + path))
    }

    @Test(arguments: ["sha1", "sha256"])
    func separateBlocksInBothDestinations(format: String) throws {
        let f = try Fixture(["init", "-q", "--object-format=\(format)"])
        defer { f.cleanUp() }
        let name = "Sources/a.swift"
        let base = "one\r\ntwo\r\nthree\r\nfour\r\nfive\r\n"
        let staged = "new\r\none\r\ntwo\r\nfour\r\nlast"
        let working = "new\r\none\r\ninserted\r\ntwo\r\nfour\r\nchanged"
        try f.write(name, base)
        try f.commit("base")
        try f.write(name, staged)
        try f.git("add", name)
        try f.write(name, working)
        let repo = try f.open()
        let entry = try #require(repo.status().entries.first)
        let index = try read(f, ".git/index")
        let unstaged = try #require(entry.unstaged)
        let patch = try repo.patch(for: unstaged)
        #expect(patch.hunks.count == 1)
        try #require(patch.restoreBlocks.count == 2)
        try repo.restore(patch.restoreBlocks[0], in: .workingTree)
        let after = try read(f, name)
        #expect(after == Data("new\r\none\r\ntwo\r\nfour\r\nchanged".utf8))
        #expect(try read(f, ".git/index") == index)
        #expect(throws: GitError.staleChange(path: name)) { try repo.restore(unstaged, in: .workingTree) }
        let stagedChange = try #require(entry.staged)
        let blocks = try repo.patch(for: stagedChange).restoreBlocks
        try #require(blocks.count == 3)
        try repo.restore(blocks[1], in: .index)
        #expect(try f.git("show", ":" + name) == "new\r\none\r\ntwo\r\nthree\r\nfour\r\nlast")
        #expect(try read(f, name) == after)
        #expect(throws: GitError.staleChange(path: name)) { try repo.restore(stagedChange, in: .index) }
        let remaining = try #require(repo.changes(.staged).first)
        try repo.restore(remaining, in: .index)
        #expect(try f.git("write-tree") == f.git("rev-parse", "HEAD^{tree}"))
        #expect(try read(f, name) == after)
        let work = try #require(repo.unstagedChanges(forTrackedPaths: [name]).first)
        try repo.restore(work, in: .workingTree)
        #expect(try read(f, name) == Data(base.utf8))
        #expect(try f.git("status", "--porcelain").isEmpty)
        try f.git("fsck", "--strict")
    }

    @Test(arguments: [2, 3, 4])
    func indexVersionsPreserveNeighboursAndUndoRenames(version: Int) throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let dir = String(repeating: "d", count: 150) + "/"
        for name in ["a", "c", "d", "m", "z"] { try f.write(dir + name, name) }
        try f.commit("base")
        try f.git("mv", dir + "a", dir + "b")
        try f.remove(dir + "d")
        try f.write(dir + "e", "extra")
        try f.write(dir + "m", "modified")
        try f.write(dir + "z", "stays staged")
        try f.git("add", "-A")
        if version == 3 { try f.git("update-index", "--skip-worktree", dir + "c") }
        try f.git("update-index", "--index-version=\(version)")
        let repo = try f.open()
        let changes = try repo.changes(.staged)
        #expect(changes.contains { $0.kind == .renamed })
        for change in changes where change.path != dir + "z" { try repo.restore(change, in: .index) }
        #expect(try f.git("diff", "--cached", "--name-only") == dir + "z")
        #expect(try f.git("show", ":" + dir + "z") == "stays staged")
        #expect(try f.git("show", ":" + dir + "a") == "a")
        #expect(try f.git("show", ":" + dir + "d") == "d")
        #expect(try read(f, dir + "b") == Data("a".utf8))
        #expect(try read(f, dir + "e") == Data("extra".utf8))
        if version == 3 { #expect(try f.git("ls-files", "-v", dir + "c").hasPrefix("S ")) }
        try f.git("fsck", "--strict")
    }

    @Test func lockAndUnbornBranch() throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        try f.write("added", "work")
        try f.git("add", "added")
        let repo = try f.open()
        let change = try #require(repo.changes(.staged).first)
        let original = try read(f, ".git/index")
        try f.write(".git/index.lock", "other writer")
        #expect(throws: GitError.self) { try repo.restore(change, in: .index) }
        #expect(try read(f, ".git/index") == original)
        #expect(try read(f, ".git/index.lock") == Data("other writer".utf8))
        try f.remove(".git/index.lock")
        try repo.restore(change, in: .index)
        #expect(try f.git("ls-files").isEmpty)
        #expect(try read(f, "added") == Data("work".utf8))
    }

    @Test func deletedExecutableAndStaleDestination() throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        try f.write("tool", "content")
        try f.git("add", "--chmod=+x", "tool")
        try f.remove("tool")
        let repo = try f.open()
        let change = try #require(repo.changes(.unstaged).first)
        try f.write("tool", "saved")
        #expect(throws: GitError.self) { try repo.restore(change, in: .workingTree) }
        #expect(try read(f, "tool") == Data("saved".utf8))
        try f.remove("tool")
        try repo.restore(change, in: .workingTree)
        #expect(try read(f, "tool") == Data("content".utf8))
        #expect(FileManager.default.isExecutableFile(atPath: f.path + "/tool"))
    }

    @Test func refusesSymlinkParentAndChangedIndex() throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        try f.write("dir/a", "base")
        try f.commit("base")
        try f.write("dir/a", "edit")
        let repo = try f.open()
        let change = try #require(repo.changes(.unstaged).first)
        try f.git("add", "dir/a")
        #expect(throws: GitError.self) { try repo.restore(change, in: .workingTree) }
        try f.git("restore", "--staged", "dir/a")
        try FileManager.default.moveItem(atPath: f.path + "/dir", toPath: f.path + "/other")
        try FileManager.default.createSymbolicLink(atPath: f.path + "/dir", withDestinationPath: "other")
        #expect(throws: GitError.self) { try repo.restore(change, in: .workingTree) }
        #expect(try read(f, "other/a") == Data("edit".utf8))
    }

    @Test func indexRejectsFileDirectoryCollisionAndBadChecksum() throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        try f.write("file", "base")
        try f.commit("base")
        try f.remove("file")
        try f.write("file/child", "staged")
        try f.git("add", "-A")
        let repo = try f.open()
        let changes = try repo.changes(.staged)
        let deleted = try #require(changes.first { $0.kind == .deleted })
        let added = try #require(changes.first { $0.kind == .added })
        var index = try read(f, ".git/index")
        #expect(throws: GitError.staleChange(path: "file")) { try repo.restore(deleted, in: .index) }
        #expect(try read(f, ".git/index") == index)
        index[index.count - 1] ^= 1
        try f.write(".git/index", index)
        #expect(throws: GitError.corrupted("index checksum mismatch")) { try repo.restore(added, in: .index) }
        #expect(try read(f, ".git/index") == index)
        #expect(!FileManager.default.fileExists(atPath: f.path + "/.git/index.lock"))
    }

    @Test func rejectsChangedHeadAndCancelledWrite() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        try f.write("a", "base")
        try f.commit("base")
        try f.write("a", "staged")
        try f.git("add", "a")
        let repo = try f.open()
        let change = try #require(repo.changes(.staged).first)
        let index = try read(f, ".git/index")
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try repo.restore(change, in: .index)
        }
        await #expect(throws: GitError.cancelled) { try await task.value }
        #expect(try read(f, ".git/index") == index)
        try f.git("commit", "-qm", "move head")
        #expect(throws: GitError.staleChange(path: "a")) { try repo.restore(change, in: .index) }
        #expect(try f.git("diff", "--cached", "--name-only").isEmpty)
    }

    @Test func binaryWorkingFileAndUntrackedFile() throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let bytes = Data([0, 0xFF, 0xFE, 1])
        try f.write("a", bytes)
        try f.commit("base")
        try f.write("a", Data(repeating: 0xAC, count: 600_000))
        try f.write("b", "untracked")
        let repo = try f.open()
        let changes = try repo.changes(.unstaged)
        let modified = try #require(changes.first { $0.kind == .modified })
        let untracked = try #require(changes.first { $0.kind == .untracked })
        #expect(throws: GitError.self) { try repo.restore(untracked, in: .workingTree) }
        #expect(try read(f, "b") == Data("untracked".utf8))
        try repo.restore(modified, in: .workingTree)
        #expect(try read(f, "a") == bytes)
    }

    @Test func partialUnstageWithEmptySuffixAndIncompressiblePrefix() throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        var state: UInt64 = 123
        let text = String(
            decoding: (0..<180_000).map { _ -> UInt8 in
                state = state &* 6364136223846793005 &+ 1
                return UInt8((state >> 32) % 80) + 32
            }, as: UTF8.self)
        try f.write("a", "old\n\(text)\n")
        try f.commit("base")
        try f.write("a", "new\n\(text)\naddition")
        try f.git("add", "a")
        let repo = try f.open()
        let change = try #require(repo.changes(.staged).first)
        var options = DiffOptions()
        options.contextLines = 0
        let blocks = try repo.patch(for: change, options: options).restoreBlocks
        try #require(blocks.count == 2)
        try repo.restore(blocks[1], in: .index)
        #expect(try f.git("show", ":a") == "new\n\(text)")
        try f.git("fsck", "--strict")
    }

    @Test func blockSpansReadBoundariesAndStaleStreamIsDiscarded() throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let prefix = String(repeating: "a", count: 300_000) + "\n"
        let replacement = String(repeating: "b", count: 600_000)
        try f.write("a", prefix + "original\nkeep\nend")
        try f.commit("base")
        let working = prefix + replacement + "\nkeep\nchanged"
        try f.write("a", working)
        let repo = try f.open()
        let edit = try #require(repo.changes(.unstaged).first)
        let blocks = try repo.patch(for: edit).restoreBlocks
        try #require(blocks.count == 2)
        try f.write("a", working + " later")
        #expect(throws: GitError.staleChange(path: "a")) { try repo.restore(blocks[0], in: .workingTree) }
        #expect(try read(f, "a") == Data((working + " later").utf8))
        try f.write("a", working)
        try repo.restore(blocks[0], in: .workingTree)
        #expect(try read(f, "a") == Data((prefix + "original\nkeep\nchanged").utf8))
        let names = try FileManager.default.contentsOfDirectory(atPath: f.path)
        #expect(!names.contains { $0.hasPrefix(".swiftgit-") })
    }

    @Test func linkedWorktreeUsesItsOwnIndexAndSharedObjects() throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        try f.write("a", "base\nkeep\nend\n")
        try f.commit("base")
        try f.git("worktree", "add", "-q", "-b", "side", "linked")
        try f.write("a", "main staged\n")
        try f.git("add", "a")
        let main = try read(f, ".git/index")
        try f.write("linked/a", "first\nkeep\nlast\n")
        try f.git("-C", "linked", "add", "a")
        let repo = try Repository(at: URL(fileURLWithPath: f.path + "/linked"))
        let staged = try #require(repo.changes(.staged).first)
        let block = try #require(repo.patch(for: staged).restoreBlocks.first)
        try repo.restore(block, in: .index)
        #expect(try f.git("-C", "linked", "show", ":a") == "base\nkeep\nlast")
        let working = try #require(repo.changes(.unstaged).first)
        try repo.restore(working, in: .workingTree)
        #expect(try read(f, "linked/a") == Data("base\nkeep\nlast\n".utf8))
        #expect(try read(f, ".git/index") == main)
        #expect(try read(f, "a") == Data("main staged\n".utf8))
    }

    @Test func checkoutFiltersAndConflictsLeaveFilesAlone() throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        try f.write("a", "base\n")
        try f.commit("base")
        try f.write("a", "edit\n")
        let repo = try f.open()
        let edit = try #require(repo.changes(.unstaged).first)
        try f.write(".gitattributes", "a filter=lfs\n")
        #expect(throws: GitError.self) { try repo.restore(edit, in: .workingTree) }
        try f.remove(".gitattributes")
        let id = try f.git("rev-parse", ":a")
        try f.git(
            ["update-index", "--index-info"],
            input:
                "0 \(String(repeating: "0", count: id.count))\ta\n100644 \(id) 2\ta\n100644 \(id) 3\ta\n")
        let index = try read(f, ".git/index")
        #expect(throws: GitError.self) { try repo.restore(edit, in: .workingTree) }
        #expect(try read(f, "a") == Data("edit\n".utf8))
        #expect(try read(f, ".git/index") == index)
    }

    @Test func workingRestoreRequiresExclusiveLockAndValidIndex() throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        try f.write("a", "base")
        try f.git("add", "a")
        try f.write("a", "keep this edit")
        let repo = try f.open()
        let edit = try #require(repo.changes(.unstaged).first)
        try f.write(".git/index.lock", "other writer")
        #expect(throws: GitError.self) { try repo.restore(edit, in: .workingTree) }
        #expect(try read(f, "a") == Data("keep this edit".utf8))
        #expect(try read(f, ".git/index.lock") == Data("other writer".utf8))
        try f.remove(".git/index.lock")
        var index = try read(f, ".git/index")
        index[index.count - 1] ^= 1
        try f.write(".git/index", index)
        #expect(throws: GitError.corrupted("index checksum mismatch")) {
            try repo.restore(edit, in: .workingTree)
        }
        #expect(try read(f, "a") == Data("keep this edit".utf8))
        #expect(!FileManager.default.fileExists(atPath: f.path + "/.git/index.lock"))
    }

    @Test func displacedWriterNeverPublishesOrDeletesAnotherLock() throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let physical = try #require(realpath(f.path, nil))
        defer { free(physical) }
        let path = String(cString: physical) + "/.git/index"
        func publishAfterReplacement() throws {
            let lock = try AtomicFile(path, lock: true)
            try f.remove(".git/index.lock")
            try f.write(".git/index.lock", "other writer")
            try lock.publish(replacing: nil)
        }
        #expect(throws: GitError.staleChange(path: path)) { try publishAfterReplacement() }
        #expect(!FileManager.default.fileExists(atPath: path))
        #expect(try read(f, ".git/index.lock") == Data("other writer".utf8))
    }

    @Test func missingHeadBlobCannotReplaceStagedContent() throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        try f.write("a", "base")
        try f.commit("base")
        try f.write("a", "staged")
        try f.git("add", "a")
        let repo = try f.open()
        let change = try #require(repo.changes(.staged).first)
        let id = try #require(change.old?.id)
        let index = try read(f, ".git/index")
        try f.remove(".git/objects/\(id.hex.prefix(2))/\(id.hex.dropFirst(2))")
        #expect(throws: GitError.objectNotFound(id.hex)) { try repo.restore(change, in: .index) }
        #expect(try read(f, ".git/index") == index)
    }
}

extension RestoreTests {
    @Test func batchUnstageRenameAdditionDeletionAndEdit() throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        try f.write("keep", "keep\n")
        try f.write("ren", "content\n")
        try f.write("del", "gone\n")
        try f.write("mod", "base\n")
        try f.commit("base")
        try f.git("mv", "ren", "ren2")
        try f.remove("del")
        try f.write("add", "new\n")
        try f.write("mod", "changed\n")
        try f.git("add", "-A")
        let repo = try f.open()
        let changes = try repo.changes(.staged)
        #expect(changes.contains { $0.kind == .renamed })
        #expect(changes.contains { $0.kind == .added })
        #expect(changes.contains { $0.kind == .deleted })
        try repo.restore(changes, in: .index)
        // The index is back to HEAD; every working file is untouched.
        #expect(try f.git("diff", "--cached", "--name-only").isEmpty)
        #expect(try f.git("write-tree") == f.git("rev-parse", "HEAD^{tree}"))
        #expect(try read(f, "ren2") == Data("content\n".utf8))
        #expect(try read(f, "add") == Data("new\n".utf8))
        #expect(try read(f, "mod") == Data("changed\n".utf8))
        #expect(try read(f, "keep") == Data("keep\n".utf8))
        #expect(!FileManager.default.fileExists(atPath: f.path + "/del"))
        try f.git("fsck", "--strict")
    }

    @Test func batchWorkingRestoreMatchesCheckout() throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        for name in ["a", "b", "c"] { try f.write(name, "base \(name)\n") }
        try f.commit("base")
        try f.write("a", "edit a\n")
        try f.write("b", "edit b\n")
        try f.remove("c")
        let repo = try f.open()
        let changes = try repo.changes(.unstaged)
        #expect(changes.count == 3)
        let index = try read(f, ".git/index")
        try repo.restore(changes, in: .workingTree)
        for name in ["a", "b", "c"] { #expect(try read(f, name) == Data("base \(name)\n".utf8)) }
        // A working restore never publishes the index. Check before git status refreshes it.
        #expect(try read(f, ".git/index") == index)
        #expect(try f.git("status", "--porcelain").isEmpty)
        // The same dirty state restored by git itself must leave the same bytes.
        let g = try Fixture()
        defer { g.cleanUp() }
        for name in ["a", "b", "c"] { try g.write(name, "base \(name)\n") }
        try g.commit("base")
        try g.write("a", "edit a\n")
        try g.write("b", "edit b\n")
        try g.remove("c")
        try g.git("checkout", "--", "a", "b", "c")
        for name in ["a", "b", "c"] { #expect(try read(f, name) == read(g, name)) }
        #expect(try f.git("status", "--porcelain") == g.git("status", "--porcelain"))
    }

    @Test func batchIndexIsAtomicWhenOneChangeIsStale() throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        try f.write("a", "base\n")
        try f.write("b", "base\n")
        try f.commit("base")
        try f.write("a", "staged a\n")
        try f.write("b", "staged b\n")
        try f.git("add", "-A")
        let repo = try f.open()
        let changes = try repo.changes(.staged)
        // Re-stage b with different bytes so its reviewed version no longer matches.
        try f.write("b", "different\n")
        try f.git("add", "b")
        let index = try read(f, ".git/index")
        #expect(throws: GitError.staleChange(path: "b")) { try repo.restore(changes, in: .index) }
        #expect(try read(f, ".git/index") == index)
        #expect(try f.git("diff", "--cached", "--name-only").lines.sorted() == ["a", "b"])
    }

    @Test func batchWorkingIsAtomicWhenOneFileIsStale() throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        try f.write("a", "base\n")
        try f.write("b", "base\n")
        try f.commit("base")
        try f.write("a", "edit a\n")
        try f.write("b", "edit b\n")
        let repo = try f.open()
        let changes = try repo.changes(.unstaged)
        // A later save to b makes its reviewed hash stale; a must stay untouched too.
        try f.write("b", "further edit\n")
        #expect(throws: GitError.staleChange(path: "b")) { try repo.restore(changes, in: .workingTree) }
        #expect(try read(f, "a") == Data("edit a\n".utf8))
        #expect(try read(f, "b") == Data("further edit\n".utf8))
        #expect(!FileManager.default.fileExists(atPath: f.path + "/.git/index.lock"))
    }

    @Test func emptyBatchIsANoOpAndDuplicatesAreRejected() throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        try f.write("a", "base\n")
        try f.commit("base")
        try f.write("a", "edit\n")
        try f.git("add", "a")
        let repo = try f.open()
        let index = try read(f, ".git/index")
        try repo.restore([], in: .index)
        try repo.restore([], in: .workingTree)
        #expect(try read(f, ".git/index") == index)
        #expect(!FileManager.default.fileExists(atPath: f.path + "/.git/index.lock"))
        let change = try #require(repo.changes(.staged).first)
        #expect(throws: GitError.unsupported("duplicate path: a")) { try repo.restore([change, change], in: .index) }
        #expect(try read(f, ".git/index") == index)
    }

    @Test func batchWorkingRejectsDuplicatePaths() throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        try f.write("a", "base\n")
        try f.commit("base")
        try f.write("a", "edit\n")
        let repo = try f.open()
        let change = try #require(repo.changes(.unstaged).first)
        #expect(throws: GitError.unsupported("duplicate path: a")) {
            try repo.restore([change, change], in: .workingTree)
        }
        #expect(try read(f, "a") == Data("edit\n".utf8))
        #expect(!FileManager.default.fileExists(atPath: f.path + "/.git/index.lock"))
    }
}
