// Situations outside the ordinary: repositories that come from elsewhere, files that may not be read, very large results and git working alongside.

import CryptoKit
import Foundation
import Synchronization
import Testing

@testable import SwiftGit

@Suite struct EdgeCaseTests {
    // MARK: Index paths

    /// Renames the index entry `placeholder` to `path`, of the same length, and signs the file again.
    private func rename(_ placeholder: String, to path: String, inIndexOf fixture: Fixture) throws {
        try #require(placeholder.utf8.count == path.utf8.count)
        let url = URL(fileURLWithPath: fixture.path + "/.git/index")
        var data = try Data(contentsOf: url).dropLast(20)
        let range = try #require(data.range(of: Data(placeholder.utf8)))
        data.replaceSubrange(range, with: Data(path.utf8))
        data.append(contentsOf: Insecure.SHA1.hash(data: data))
        try Data(data).write(to: url)
    }

    @Test(arguments: ["../secret", "aa/../../x", "aaaaaa/../", "./aaaaaaa", "aaaaaaa/.", "aaaaaaa/.."], [2, 4])
    func rejectsIndexPathsThatLeaveTheWorkingTree(path: String, version: Int) throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let placeholder = String(repeating: "q", count: path.utf8.count)
        try fixture.write(placeholder, "content\n")
        try fixture.git("add", "-A")
        try fixture.git("update-index", "--index-version", "\(version)")
        try rename(placeholder, to: path, inIndexOf: fixture)

        let repository = try fixture.openIsolated()
        let expected = GitError.corrupted("index entry path leaves the working tree")
        #expect(throws: expected) { try repository.status() }
        #expect(throws: expected) { try repository.diff(.workingTree()) }
    }

    @Test func acceptsIndexPathsWithDots() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        for path in ["...", "..a", ".a/..b/c..", "a./b", "a../b.", ".hidden", "x..y/z", ".../..."] where path != "..." {
            try fixture.write(path, "content\n")
        }
        try fixture.git("add", "-A")
        #expect(try fixture.openIsolated().status().porcelain == (try fixture.porcelain()))
    }

    // MARK: Files that may not be read

    /// Runs `body` while the file at `relativePath` has no permissions.
    private func withUnreadable(_ relativePath: String, in fixture: Fixture, _ body: () throws -> Void) throws {
        let path = fixture.path + "/" + relativePath
        try #require(chmod(path, 0) == 0)
        defer { chmod(path, 0o644) }
        try body()
    }

    @Test(.enabled(if: getuid() != 0)) func reportsUnreadableFilesAndGoesOn() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        try fixture.git("config", "core.fileMode", "false")
        try fixture.write("locked.txt", "old\n")
        try fixture.write("open.txt", "old\n")
        try fixture.write("replaced.txt", "old\n")
        try fixture.commit("first")
        try fixture.write("locked.txt", "changed content\n")
        try fixture.write("open.txt", "changed content\n")
        try fixture.write("secret.txt", "untracked\n")
        try fixture.write("visible.txt", "untracked\n")
        // Gone from the index but still on disk: compared with the commit, it needs its ID.
        try fixture.git("rm", "-q", "--cached", "replaced.txt")

        for locked in ["locked.txt", "secret.txt", "replaced.txt"] {
            let repository = try fixture.openIsolated()
            try withUnreadable(locked, in: fixture) {
                #expect(try repository.status().porcelain == (try fixture.porcelain()))
                let diff = try repository.diff(.workingTree())
                let patch = try #require(diff.patches.first { $0.change.path == locked })
                #expect(patch.omission == .unreadable)
                #expect(patch.hunks.isEmpty)
                #expect(try repository.patch(for: patch.change).omission == .unreadable)
                let readable = diff.patches.filter { $0.change.path != locked && $0.change.path != "replaced.txt" }
                #expect(readable.count == (locked == "replaced.txt" ? 4 : 3))
                #expect(readable.allSatisfy { $0.omission == nil && !$0.hunks.isEmpty } as Bool)
                #expect(diff.unifiedText.contains("+changed content"))
            }
        }
    }

    @Test(.enabled(if: getuid() != 0)) func detectsRenamesNextToUnreadableFiles() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let text = (1...50).map { "line \($0)\n" }.joined()
        try fixture.write("old.txt", text)
        try fixture.commit("first")
        try fixture.remove("old.txt")
        try fixture.write("new.txt", text + "more\n")
        try fixture.write("locked.txt", text + "less\n")
        try fixture.git("add", "-N", "new.txt", "locked.txt")
        try withUnreadable("locked.txt", in: fixture) {
            let changes = try fixture.openIsolated().changes(.unstaged)
            #expect(changes.map(\.path) == ["locked.txt", "new.txt"])
            #expect(changes.last?.oldPath == "old.txt")
        }
    }

    @Test(.enabled(if: getuid() != 0)) func doesNotAnswerWithAnOldPackedReference() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        try fixture.commit("first")
        try fixture.git("pack-refs", "--all")
        try fixture.commit("second")
        try withUnreadable(".git/refs/heads/main", in: fixture) {
            #expect(throws: GitError.self) { try fixture.openIsolated().resolve("main") }
            let branches = try fixture.openIsolated().branches(), listed = try fixture.git("for-each-ref")
            #expect(branches.isEmpty)
            #expect(listed.isEmpty)
        }
        #expect(throws: GitError.self) { try fixture.openIsolated().resolve(String(repeating: "x", count: 300)) }
    }

    // MARK: Large results

    @Test func limitsTheSizeOfADiff() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        try fixture.commit("first")
        for index in 0..<60 {
            try fixture.write(String(format: "file%02d.txt", index), String(repeating: "123456789\n", count: 100))
        }
        let repository = try fixture.openIsolated()
        #expect(try repository.diff(.unstaged).patches.allSatisfy { $0.omission == nil } as Bool)

        for (limit, kept) in [(20_000, 20), (19_999, 19), (0, 0), (1 << 20, 60)] {
            var options = DiffOptions()
            options.maximumDiffSize = limit
            let diff = try repository.diff(.unstaged, options: options)
            #expect(diff.patches.count == 60)
            #expect(diff.patches.map { $0.omission == nil } == (0..<60).map { $0 < kept })
            #expect(diff.additions == kept * 100)
            // The same files are left out in the same way every time.
            #expect(try repository.diff(.unstaged, options: options) == diff)
            if let omitted = diff.patches.first(where: { $0.omission == .diffTooLarge }) {
                #expect(try repository.patch(for: omitted.change, options: options).additions == 100)
            }
        }
        var options = DiffOptions()
        options.maximumFileSize = 10
        #expect(try repository.diff(.unstaged, options: options).patches.first?.omission == .fileTooLarge)
    }

    @Test func boundsShortLinesBeforeMatching() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        try fixture.write("a", "a\nb\nc")
        try fixture.commit("three lines")
        try fixture.write("a", "a\nb\n")
        try fixture.write("b", "1\n2\n")
        try fixture.write("c", "1\n2")
        try fixture.write("d", String(repeating: "\n", count: 100_000))
        let repository = try fixture.openIsolated()
        var options = DiffOptions()
        options.maximumFileLines = 2
        let patches = try repository.diff(.unstaged, options: options).patches
        #expect(patches.map(\.omission) == [.fileTooLarge, nil, nil, .fileTooLarge])
        #expect(patches.map(\.additions) == [0, 2, 2, 0])
        options.maximumFileLines = .max
        options.maximumDiffSize = 14
        let limited = try repository.diff(.unstaged, options: options)
        #expect(limited.patches.map(\.omission) == [nil, nil, nil, .diffTooLarge])
        options.maximumDiffSize = -1
        #expect(try repository.diff(.unstaged, options: options).patches.allSatisfy { $0.omission == .diffTooLarge })
        options.maximumFileLines = 1
        let single = try repository.patch(for: patches[2].change, options: options)
        #expect(single.omission == .fileTooLarge)
    }

    // MARK: Worktrees

    @Test func findsWorktreesWithRelativePaths() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        try fixture.commit("first")
        try fixture.git("worktree", "add", "-q", "-b", "side", "trees/side")
        // What `git worktree add --relative-paths` writes, which older versions of git lack.
        try fixture.write(".git/worktrees/side/gitdir", "../../../trees/side/.git\n")
        try fixture.write("trees/side/.git", "gitdir: ../../.git/worktrees/side\n")

        let linked = try Repository(at: URL(fileURLWithPath: fixture.path + "/trees/side"), environment: .isolated)
        let worktrees = linked.worktrees()
        #expect(worktrees.map(\.isCurrent) == [false, true])
        #expect(worktrees.last?.path.path == linked.workingDirectory?.path)
    }

    // MARK: Configuration

    @Test func followsIncludedConfiguration() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        try fixture.commit("first")
        try fixture.git("checkout", "-q", "-b", "topic/one")
        let root = String(cString: try #require(realpath(fixture.path, nil)))
        let name = URL(fileURLWithPath: root).lastPathComponent
        let conditions = [
            "gitdir:\(root)/", "gitdir:\(root)/.git", "gitdir:\(root)", "gitdir:\(name)/", "gitdir:\(name)",
            "gitdir:\(fixture.path)/", "gitdir:./", "gitdir:./.git", "gitdir:~/", "gitdir:~/.git", "gitdir:/nowhere/",
            "gitdir:\(root.uppercased())/", "gitdir/i:\(root.uppercased())/", "gitdir:**/.git", "gitdir:*/.git",
            "onbranch:topic/one", "onbranch:topic/", "onbranch:topic", "onbranch:*", "onbranch:**", "onbranch:main",
            "unknown:x", "nonsense",
        ]
        let original = try String(contentsOfFile: fixture.path + "/.git/config", encoding: .utf8)
        var met = 0
        for condition in conditions {
            try fixture.write(".git/extra", "[test]\n\tvalue = included\n\tlast = included\n")
            try fixture.write(
                ".git/config",
                original
                    + "[test]\n\tvalue = before\n[includeIf \"\(condition)\"]\n\tpath = extra\n[test]\n\tlast = after\n"
            )
            let configuration = try fixture.openIsolated().configuration()
            for key in ["value", "last"] {
                // As from a shell, git learns from PWD how the directory was spelled.
                let expected = try fixture.git(["config", "test.\(key)"], environment: ["PWD": fixture.path])
                #expect(configuration.string("test", key) == expected, "\(condition) \(key)")
            }
            if configuration.string("test", "value") == "included" { met += 1 }
        }
        #expect(met > 8 && met < conditions.count - 5)
    }

    @Test func appliesSettingsFromIncludedFiles() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        try fixture.commit("first")
        try fixture.write(".git/nested/one", "[include]\n\tpath = two\n\tpath = missing\n")
        try fixture.write(".git/nested/two", "[core]\n\texcludesFile = \(fixture.path)/.git/ignored\n")
        try fixture.write(".git/ignored", "*.log\n")
        try fixture.git("config", "include.path", "nested/one")
        try fixture.write("build.log", "x\n")
        try fixture.write("kept.txt", "x\n")
        let status = try fixture.openIsolated().status()
        #expect(status.entries.map(\.path) == ["kept.txt"])
        #expect(status.porcelain == (try fixture.porcelain()))

        // Files that include each other end somewhere.
        try fixture.write(".git/nested/two", "[include]\n\tpath = one\n")
        #expect(try fixture.openIsolated().status().entries.count == 2)
    }

    @Test func readsConfigurationWithByteOrderMark() {
        #expect(GitConfig(parsing: "\u{FEFF}[core]\n\tbare = true\n").bool("core", "bare") == true)
    }

    @Test func refusesUnknownExtensions() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        try fixture.commit("first")
        try fixture.git("config", "extensions.surprise", "true")
        _ = try fixture.openIsolated()
        try fixture.git("config", "--unset", "extensions.surprise")
        try fixture.git("config", "core.repositoryFormatVersion", "1")
        // The user's own file does not describe the repository.
        try fixture.write(".gitconfig", "[extensions]\n\tsurprise = true\n")
        _ = try fixture.openIsolated()
        try fixture.git("config", "extensions.surprise", "true")
        #expect(throws: GitError.unsupported("repository extension 'surprise'")) { try fixture.openIsolated() }
        #expect(throws: FixtureError.self) { try fixture.git("status") }
    }

    // MARK: git at work

    @Test func readsObjectsInParallelAfterARepack() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        for round in 0..<12 {
            for index in 0..<48 { try fixture.write("file\(index).txt", "round \(round) of \(index)\n") }
            try fixture.commit("round \(round)")
            let repository = try fixture.openIsolated()
            let changes = try repository.changes(.commit(try repository.resolve("HEAD")))
            try fixture.git("repack", "-adq")
            let failures = Mutex<[String]>([])
            DispatchQueue.concurrentPerform(iterations: changes.count) { index in
                do { _ = try repository.patch(for: changes[index]) } catch {
                    failures.withLock { $0.append("\(error)") }
                }
            }
            #expect(failures.withLock { $0 } == [])
        }
    }
}
