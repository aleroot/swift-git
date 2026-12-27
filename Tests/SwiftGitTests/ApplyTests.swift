import Foundation
import SwiftGit
import Testing

/// Applying unified patches, checked against the real `git apply` on identical repositories.
@Suite struct ApplyTests {
    // MARK: Helpers

    /// A base repository with `base` committed, then `mutate` applied to the working tree.
    /// Returns the `git diff` of the working tree (the patch) and the base contents.
    private func makePatch(
        base: [String: String], intentToAdd: [String] = [], _ mutate: (Fixture) throws -> Void
    ) throws -> String {
        let f = try Fixture()
        defer { f.cleanUp() }
        for (path, content) in base { try f.write(path, content) }
        try f.commit("base")
        try mutate(f)
        for path in intentToAdd { try f.git("add", "-N", path) }
        // Fixture.git strips the final newline; git apply needs it back.
        return try f.git("diff") + "\n"
    }

    /// Apply `patch` with the library on one fresh base and with real `git apply` on a sibling,
    /// then require identical working bytes (and executable bits) for every path in `base`.
    @discardableResult
    private func assertMatchesGit(
        base: [String: String], patch: String, working: [String: String] = [:], reverse: Bool = false,
        options: ApplyOptions = ApplyOptions()
    ) throws -> ApplySummary {
        let f = try Fixture()
        defer { f.cleanUp() }
        let g = try Fixture()
        defer { g.cleanUp() }
        for (path, content) in base {
            try f.write(path, content)
            try g.write(path, content)
        }
        try f.commit("base")
        try g.commit("base")
        for (path, content) in working {
            try f.write(path, content)
            try g.write(path, content)
        }
        try g.git(reverse ? ["apply", "-R"] : ["apply"], input: patch)
        let repo = try f.open()
        let summary = try repo.apply(patch, options: options)
        for path in Set(base.keys).union(summary.files.map(\.path)) {
            let fb = FileManager.default.contents(atPath: f.path + "/" + path)
            let gb = FileManager.default.contents(atPath: g.path + "/" + path)
            #expect(fb == gb, "bytes differ for \(path)")
            let fm = FileManager.default.isExecutableFile(atPath: f.path + "/" + path)
            let gm = FileManager.default.isExecutableFile(atPath: g.path + "/" + path)
            #expect(fm == gm, "mode differs for \(path)")
        }
        // apply, like git apply, leaves the index alone and the same visible status.
        try f.git("diff", "--cached", "--quiet")
        #expect(try f.git("status", "--porcelain") == g.git("status", "--porcelain"))
        return summary
    }

    private func read(_ f: Fixture, _ path: String) throws -> String {
        try String(contentsOfFile: f.path + "/" + path, encoding: .utf8)
    }

    private func applyError(_ repo: Repository, _ patch: String, options: ApplyOptions = ApplyOptions()) -> GitError? {
        do throws(GitError) {
            try repo.apply(patch, options: options)
            return nil
        } catch {
            return error
        }
    }

    private func baseFixture(_ base: [String: String]) throws -> Fixture {
        let f = try Fixture()
        for (path, content) in base { try f.write(path, content) }
        try f.commit("base")
        return f
    }

    // MARK: Modification

    @Test func multiFileMultiHunk() throws {
        let a = (1...40).map { "line \($0)" }.joined(separator: "\n") + "\n"
        let b = "alpha\nbeta\ngamma\ndelta\nepsilon\nzeta\neta\ntheta\n"
        let base = ["a.txt": a, "dir/b.txt": b]
        let afterA = a.replacingOccurrences(of: "line 5", with: "LINE FIVE")
            .replacingOccurrences(of: "line 30", with: "LINE THIRTY")
        let afterB = b.replacingOccurrences(of: "gamma", with: "GAMMA")
            .replacingOccurrences(of: "theta", with: "THETA")
        let patch = try makePatch(base: base) { f in
            try f.write("a.txt", afterA)
            try f.write("dir/b.txt", afterB)
        }
        let summary = try assertMatchesGit(base: base, patch: patch)
        #expect(summary.files.map(\.path) == ["a.txt", "dir/b.txt"])
        #expect(summary.files.allSatisfy { $0.action == .modified })
        #expect(summary.files.allSatisfy { $0.hunkOffsets.allSatisfy { $0 == 0 } })
    }

    @Test func offsetSearch() throws {
        let base = ["a.txt": (1...10).map { "l\($0)" }.joined(separator: "\n") + "\n"]
        let patch = try makePatch(base: base) { f in
            try f.write("a.txt", base["a.txt"]!.replacingOccurrences(of: "l6", with: "CHANGED"))
        }
        // Two extra lines at the top shift the hunk's stated position by two.
        let shifted = "pad1\npad2\n" + base["a.txt"]!
        let summary = try assertMatchesGit(base: base, patch: patch, working: ["a.txt": shifted])
        #expect(summary.files.first?.hunkOffsets == [2])
    }

    @Test func multiHunkWithInsertionsKeepsOffsets() throws {
        let base = ["a.txt": (1...20).map { "l\($0)" }.joined(separator: "\n") + "\n"]
        var afterLines = (1...20).map { "l\($0)" }
        afterLines.insert(contentsOf: ["new1", "new2", "new3"], at: 3)
        afterLines[afterLines.firstIndex(of: "l15")!] = "CHANGED"
        let after = afterLines.joined(separator: "\n") + "\n"
        let patch = try makePatch(base: base) { f in try f.write("a.txt", after) }
        // The first hunk adds three lines; the second must still report an exact placement.
        let summary = try assertMatchesGit(base: base, patch: patch)
        #expect(summary.files.first?.hunkOffsets == [0, 0])
    }

    @Test func trailingSignatureIgnored() throws {
        let base = ["a.txt": "one\ntwo\n"]
        let patch = try makePatch(base: base) { f in try f.write("a.txt", "one\nTWO\n") }
        try assertMatchesGit(base: base, patch: patch + "-- \n2.39.0\n")
    }

    @Test func multiplePatchesRejected() throws {
        let p1 = try makePatch(base: ["a.txt": "one\n"]) { f in try f.write("a.txt", "ONE\n") }
        let p2 = try makePatch(base: ["b.txt": "two\n"]) { f in try f.write("b.txt", "TWO\n") }
        let f = try baseFixture(["a.txt": "one\n", "b.txt": "two\n"])
        defer { f.cleanUp() }
        let repo = try f.open()
        guard case .unsupported = applyError(repo, p1 + "\n" + p2) else {
            Issue.record("expected unsupported for a second patch in the input")
            return
        }
        #expect(try read(f, "a.txt") == "one\n")
        #expect(try read(f, "b.txt") == "two\n")
    }

    @Test func crlf() throws {
        let base = ["a.txt": "one\r\ntwo\r\nthree\r\n"]
        let patch = try makePatch(base: base) { f in try f.write("a.txt", "one\r\nTWO\r\nthree\r\n") }
        try assertMatchesGit(base: base, patch: patch)
    }

    @Test func noNewlineAtEOFBothSides() throws {
        let base = ["a.txt": "one\ntwo"]
        let patch = try makePatch(base: base) { f in try f.write("a.txt", "one\nTWO") }
        #expect(patch.contains("\\ No newline at end of file"))
        try assertMatchesGit(base: base, patch: patch)
    }

    @Test func noNewlineAddedAndRemoved() throws {
        // Gaining a final newline.
        let base1 = ["a.txt": "one\ntwo"]
        let patch1 = try makePatch(base: base1) { f in try f.write("a.txt", "one\ntwo\n") }
        try assertMatchesGit(base: base1, patch: patch1)
        // Losing a final newline.
        let base2 = ["a.txt": "one\ntwo\n"]
        let patch2 = try makePatch(base: base2) { f in try f.write("a.txt", "one\ntwo") }
        try assertMatchesGit(base: base2, patch: patch2)
    }

    // MARK: Creation and deletion

    @Test func creationPlain() throws {
        let base = ["keep.txt": "unchanged\n"]
        let patch = try makePatch(base: base, intentToAdd: ["new.txt"]) { f in
            try f.write("new.txt", "fresh\ncontent\n")
        }
        let summary = try assertMatchesGit(base: base, patch: patch)
        #expect(summary.files.map(\.path) == ["new.txt"])
        #expect(summary.files.first?.action == .created)
    }

    @Test func creationExecutable() throws {
        let base = ["keep.txt": "unchanged\n"]
        let patch = try makePatch(base: base, intentToAdd: ["run.sh"]) { f in
            try f.write("run.sh", "#!/bin/sh\necho hi\n")
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: f.path + "/run.sh")
        }
        #expect(patch.contains("new file mode 100755"))
        try assertMatchesGit(base: base, patch: patch)
    }

    @Test func creationInNewDirectory() throws {
        let base = ["keep.txt": "unchanged\n"]
        let patch = try makePatch(base: base, intentToAdd: ["deep/nested/new.txt"]) { f in
            try f.write("deep/nested/new.txt", "hello\n")
        }
        try assertMatchesGit(base: base, patch: patch)
    }

    @Test func deletion() throws {
        let base = ["gone.txt": "bye\nnow\n", "keep.txt": "stay\n"]
        let patch = try makePatch(base: base) { f in try f.remove("gone.txt") }
        let summary = try assertMatchesGit(base: base, patch: patch)
        #expect(summary.files.map(\.path) == ["gone.txt"])
        #expect(summary.files.first?.action == .deleted)
    }

    @Test func emptyFileCreationAndDeletion() throws {
        let base = ["keep.txt": "x\n"]
        let create = try makePatch(base: base, intentToAdd: ["empty.txt"]) { f in try f.write("empty.txt", "") }
        try assertMatchesGit(base: base, patch: create)
        let base2 = ["empty.txt": "", "keep.txt": "x\n"]
        let delete = try makePatch(base: base2) { f in try f.remove("empty.txt") }
        try assertMatchesGit(base: base2, patch: delete)
    }

    // MARK: Reverse

    @Test func reverseRoundTrip() throws {
        let base = ["a.txt": "one\ntwo\nthree\n", "b.txt": "x\ny\n"]
        let after = ["a.txt": "one\nTWO\nthree\n", "b.txt": "x\nY\n"]
        let patch = try makePatch(base: base) { f in
            try f.write("a.txt", after["a.txt"]!)
            try f.write("b.txt", after["b.txt"]!)
        }
        let f = try baseFixture(base)
        defer { f.cleanUp() }
        let repo = try f.open()
        try repo.apply(patch)
        #expect(try read(f, "a.txt") == after["a.txt"])
        try repo.apply(
            patch,
            options: {
                var o = ApplyOptions(); o.reverse = true; return o
            }())
        #expect(try read(f, "a.txt") == base["a.txt"])
        #expect(try read(f, "b.txt") == base["b.txt"])
    }

    @Test func reverseCreationAndDeletion() throws {
        let base = ["keep.txt": "x\n"]
        let create = try makePatch(base: base, intentToAdd: ["new.txt"]) { f in
            try f.write("new.txt", "hello\n")
        }
        // Reversing a creation deletes the file; git applies -R on a tree that has the file.
        let f = try baseFixture(base)
        defer { f.cleanUp() }
        try f.write("new.txt", "hello\n")
        let repo = try f.open()
        var options = ApplyOptions()
        options.reverse = true
        try repo.apply(create, options: options)
        #expect(!FileManager.default.fileExists(atPath: f.path + "/new.txt"))
    }

    // MARK: Check mode

    @Test func checkWritesNothing() throws {
        let base = ["a.txt": "one\ntwo\nthree\n"]
        let patch = try makePatch(base: base) { f in try f.write("a.txt", "one\nTWO\nthree\n") }
        let f = try baseFixture(base)
        defer { f.cleanUp() }
        let before = try f.git("count-objects")
        let repo = try f.open()
        var options = ApplyOptions()
        options.check = true
        let summary = try repo.apply(patch, options: options)
        #expect(summary.files.first?.action == .modified)
        #expect(try read(f, "a.txt") == base["a.txt"])
        #expect(try f.git("count-objects") == before)
        // Real git agrees the patch applies.
        try f.git(["apply", "--check"], input: patch)
    }

    // MARK: Atomicity

    @Test func staleSecondFileLeavesFirstUntouched() throws {
        let base = ["a.txt": "one\ntwo\n", "b.txt": "alpha\nbeta\n"]
        let patch = try makePatch(base: base) { f in
            try f.write("a.txt", "one\nTWO\n")
            try f.write("b.txt", "alpha\nBETA\n")
        }
        let f = try baseFixture(base)
        defer { f.cleanUp() }
        // Tamper with the second file so its preimage no longer matches.
        try f.write("b.txt", "alpha\nSOMETHING ELSE\n")
        let repo = try f.open()
        let err = applyError(repo, patch)
        guard case .staleChange(let path) = err else {
            Issue.record("expected staleChange, got \(String(describing: err))")
            return
        }
        #expect(path == "b.txt")
        #expect(try read(f, "a.txt") == base["a.txt"])
        // Real git also refuses the whole patch.
        #expect(throws: FixtureError.self) { try f.git(["apply", "--check"], input: patch) }
    }

    @Test func staleContextFails() throws {
        let base = ["a.txt": "one\ntwo\nthree\n"]
        let patch = try makePatch(base: base) { f in try f.write("a.txt", "one\nTWO\nthree\n") }
        let f = try baseFixture(base)
        defer { f.cleanUp() }
        try f.write("a.txt", "completely\ndifferent\ncontent\n")
        let repo = try f.open()
        guard case .staleChange = applyError(repo, patch) else {
            Issue.record("expected staleChange")
            return
        }
        #expect(try read(f, "a.txt") == "completely\ndifferent\ncontent\n")
    }

    // MARK: Empty and malformed

    @Test func emptyPatch() throws {
        let f = try baseFixture(["a.txt": "x\n"])
        defer { f.cleanUp() }
        let repo = try f.open()
        let summary = try repo.apply("")
        #expect(summary.files.isEmpty)
        #expect(try read(f, "a.txt") == "x\n")
    }

    @Test func malformedPatch() throws {
        let f = try baseFixture(["a.txt": "x\n"])
        defer { f.cleanUp() }
        let repo = try f.open()
        let truncated = "diff --git a/a.txt b/a.txt\n--- a/a.txt\n+++ b/a.txt\n@@ -1,1 +1,1 @@\n"
        guard case .corrupted = applyError(repo, truncated) else {
            Issue.record("expected corrupted for truncated hunk")
            return
        }
        let badHeader = "diff --git a/a.txt b/a.txt\n--- a/a.txt\n+++ b/a.txt\n@@ garbage @@\n x\n"
        guard case .corrupted = applyError(repo, badHeader) else {
            Issue.record("expected corrupted for bad hunk header")
            return
        }
    }

    // MARK: Rejected features and unsafe paths

    @Test func unsafePathsRejected() throws {
        let f = try baseFixture(["a.txt": "x\n"])
        defer { f.cleanUp() }
        let repo = try f.open()
        let traversal = "diff --git a/../evil b/../evil\n--- a/../evil\n+++ b/../evil\n@@ -1 +1 @@\n-x\n+y\n"
        guard case .unsupported = applyError(repo, traversal) else {
            Issue.record("expected unsupported for traversal")
            return
        }
        let absolute = "diff --git a//etc/passwd b//etc/passwd\n--- /etc/passwd\n+++ /etc/passwd\n@@ -1 +1 @@\n-x\n+y\n"
        guard case .unsupported = applyError(repo, absolute) else {
            Issue.record("expected unsupported for absolute path")
            return
        }
        let gitDir =
            "diff --git a/.git/config b/.git/config\n--- a/.git/config\n+++ b/.git/config\n@@ -1 +1 @@\n-x\n+y\n"
        guard case .unsupported = applyError(repo, gitDir) else {
            Issue.record("expected unsupported for .git path")
            return
        }
    }

    @Test func renameRejected() throws {
        let f = try baseFixture(["a.txt": "content\nhere\n"])
        defer { f.cleanUp() }
        try f.git("mv", "a.txt", "b.txt")
        let patch = try f.git("diff", "--cached", "-M")
        #expect(patch.contains("rename from"))
        let repo = try f.open()
        guard case .unsupported = applyError(repo, patch) else {
            Issue.record("expected unsupported for rename")
            return
        }
    }

    @Test func binaryRejected() throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        try f.write("bin.dat", Data([0x00, 0x01, 0x02, 0xFF, 0x00]))
        try f.commit("base")
        try f.write("bin.dat", Data([0x00, 0x03, 0x04, 0xFF, 0x00]))
        let patch = try f.git("diff")
        let repo = try f.open()
        guard case .unsupported = applyError(repo, patch) else {
            Issue.record("expected unsupported for binary")
            return
        }
    }

    @Test func modeOnlyRejected() throws {
        let f = try baseFixture(["a.txt": "content\n"])
        defer { f.cleanUp() }
        try f.git("update-index", "--chmod=+x", "a.txt")
        let patch = try f.git("diff", "--cached")
        #expect(patch.contains("old mode"))
        let repo = try f.open()
        guard case .unsupported = applyError(repo, patch) else {
            Issue.record("expected unsupported for mode change")
            return
        }
    }

    @Test func oversizeRejected() throws {
        let big = String(repeating: "abcdefghij\n", count: 20)  // 220 bytes
        let base = ["a.txt": big]
        let patch = try makePatch(base: base) { f in
            try f.write("a.txt", big.replacingOccurrences(of: "abcdefghij", with: "ABCDEFGHIJ"))
        }
        let f = try baseFixture(base)
        defer { f.cleanUp() }
        let repo = try f.open()
        var options = ApplyOptions()
        options.maximumFileSize = 50
        guard case .unsupported = applyError(repo, patch, options: options) else {
            Issue.record("expected unsupported for oversize preimage")
            return
        }
        #expect(try read(f, "a.txt") == big)
    }

    @Test func oversizeResultRejected() throws {
        // A creation has no preimage to check: the assembled result must hit the limit.
        let created = try makePatch(base: [:], intentToAdd: ["new.txt"]) { f in
            try f.write("new.txt", String(repeating: "abcdefghij\n", count: 20))
        }
        let f = try baseFixture([:])
        defer { f.cleanUp() }
        let repo = try f.open()
        var options = ApplyOptions()
        options.maximumFileSize = 50
        guard case .unsupported = applyError(repo, created, options: options) else {
            Issue.record("expected unsupported for oversize creation")
            return
        }
        #expect(!FileManager.default.fileExists(atPath: f.path + "/new.txt"))
        // A modification whose preimage fits but whose result does not.
        let grown = try makePatch(base: ["a.txt": "x\n"]) { f in
            try f.write("a.txt", String(repeating: "abcdefghij\n", count: 20))
        }
        let g = try baseFixture(["a.txt": "x\n"])
        defer { g.cleanUp() }
        guard case .unsupported = applyError(try g.open(), grown, options: options) else {
            Issue.record("expected unsupported for oversize result")
            return
        }
        #expect(try read(g, "a.txt") == "x\n")
    }

    @Test func miscountedHunksRejected() throws {
        let f = try baseFixture(["a.txt": "a\nb\nc\n"])
        defer { f.cleanUp() }
        let repo = try f.open()
        let header = "diff --git a/a.txt b/a.txt\n--- a/a.txt\n+++ b/a.txt\n"
        // Content lines after the counts are satisfied are a corrupt patch, as in git.
        let extraDeletion = header + "@@ -3,1 +3,1 @@\n c\n-a\n"
        let extraAddition = header + "@@ -1,1 +1,1 @@\n a\n+X\n"
        // A wrong-sign line drives a remainder negative; the body must match the counts.
        let wrongSign = header + "@@ -1,1 +1,1 @@\n+a\n b\n"
        for patch in [extraDeletion, extraAddition, wrongSign] {
            guard case .corrupted = applyError(repo, patch) else {
                Issue.record("expected corrupted for \(patch)")
                return
            }
        }
        #expect(try read(f, "a.txt") == "a\nb\nc\n")
        // A mail signature after the last hunk is prose, not content: git applies it.
        _ = try assertMatchesGit(
            base: ["a.txt": "a\n"], patch: header + "@@ -1 +1 @@\n-a\n+A\n-- \n2.39\n")
    }

    @Test func plainPathsAreNotRetargeted() throws {
        // A GNU-style patch without a diff --git header: the first component is a real
        // directory, not an a/ prefix to strip.
        let f = try baseFixture(["dir/file": "one\n"])
        defer { f.cleanUp() }
        try f.open().apply("--- dir/file\n+++ dir/file\n@@ -1 +1 @@\n-one\n+two\n")
        #expect(try read(f, "dir/file") == "two\n")
        #expect(!FileManager.default.fileExists(atPath: f.path + "/file"))
        // A bare name is a path too.
        let g = try baseFixture(["file": "one\n"])
        defer { g.cleanUp() }
        try g.open().apply("--- file\n+++ file\n@@ -1 +1 @@\n-one\n+two\n")
        #expect(try read(g, "file") == "two\n")
    }

    // MARK: Cancellation

    @Test func cancelledTaskAppliesNothing() async throws {
        let base = ["a.txt": "one\ntwo\nthree\n"]
        let patch = try makePatch(base: base) { f in try f.write("a.txt", "one\nTWO\nthree\n") }
        let f = try baseFixture(base)
        defer { f.cleanUp() }
        let repo = try f.open()
        let err = await Task.detached { () -> GitError? in
            withUnsafeCurrentTask { $0?.cancel() }
            do throws(GitError) {
                try repo.apply(patch)
                return nil
            } catch {
                return error
            }
        }.value
        #expect(err == .cancelled)
        #expect(try read(f, "a.txt") == base["a.txt"])
    }

    // MARK: Bare repository

    @Test func bareRepositoryRejected() throws {
        let f = try Fixture(["init", "-q", "--bare", "-b", "main"])
        defer { f.cleanUp() }
        let repo = try f.open()
        guard case .bareRepository = applyError(repo, "") else {
            Issue.record("expected bareRepository")
            return
        }
    }

    @Test(arguments: ["a", "b"])
    func literalPrefixDirectory(_ directory: String) throws {
        let path = directory + "/file"
        let f = try baseFixture(["file": "before\n", path: "before\n"])
        defer { f.cleanUp() }
        let repo = try f.open()
        let patch = "--- \(path)\n+++ \(path)\n@@ -1 +1 @@\n-before\n+after\n"
        #expect(try repo.apply(patch).files.first?.path == path)
        #expect(try read(f, "file") == "before\n")
        #expect(try read(f, path) == "after\n")
    }

    @Test func boundedCoordinatesAndOverlap() throws {
        let f = try baseFixture(["f": "x\n"])
        defer { f.cleanUp() }
        let repo = try f.open()
        let header = "--- a/f\n+++ b/f\n"
        for range in ["-\(Int.max),2 +1", "-1 +\(Int.max)", "-1,\(Int.max) +1"] {
            #expect(applyError(repo, header + "@@ \(range) @@\n-x\n-x\n+y\n") != nil)
        }
        let insertion = header + "@@ -2000000000,0 +2000000001 @@\n+extra\n"
        #expect(applyError(repo, insertion) == .staleChange(path: "f"))
        let distant = header + "@@ -2000000000 +2000000000 @@\n-z\n+y\n"
        #expect(applyError(repo, distant) == .staleChange(path: "f"))
        let overlapping = header + "@@ -1 +1 @@\n-x\n+y\n@@ -2 +2 @@\n-y\n+z\n"
        #expect(applyError(repo, overlapping) == .staleChange(path: "f"))
        #expect(try read(f, "f") == "x\n")
    }

    @Test func forwardMatchWinsTie() throws {
        let summary = try assertMatchesGit(
            base: ["f": "start\nA\nB\nC\nx\nA\nB\nC\nend\n"],
            patch: "--- a/f\n+++ b/f\n@@ -4,3 +4,3 @@\n A\n-B\n+NEW\n C\n")
        #expect(summary.files.first?.hunkOffsets == [2])
    }

    @Test func preflightAndApplyRejectInvalidParents() throws {
        let f = try baseFixture(["regular": "x\n"])
        defer { f.cleanUp() }
        try FileManager.default.createSymbolicLink(atPath: f.path + "/link", withDestinationPath: ".")
        let repo = try f.open()
        func create(_ name: String) -> String {
            "--- /dev/null\n+++ \(name)\n@@ -0,0 +1 @@\n+example\n"
        }
        for check in [true, false] {
            var options = ApplyOptions()
            options.check = check
            for patch in [
                create("dir") + create("dir/file"), create("dir/file") + create("dir"),
                create("regular/file"), create("link/file"),
            ] {
                #expect(applyError(repo, patch, options: options) != nil)
            }
        }
        #expect(!FileManager.default.fileExists(atPath: f.path + "/dir"))
        #expect(!FileManager.default.fileExists(atPath: f.path + "/file"))
    }

    @Test func privatePatchContentsStayOutOfObjects() throws {
        let f = try baseFixture(["f": "x\n"])
        defer { f.cleanUp() }
        let repo = try f.open()
        let before = try f.git("count-objects")
        let patch = "--- f\n+++ f\n@@ -1 +1 @@\n-x\n+private\n"
        #expect(applyError(repo, patch + "--- missing\n+++ missing\n@@ -1 +1 @@\n-x\n+y\n") != nil)
        #expect(try read(f, "f") == "x\n")
        #expect(try f.git("count-objects") == before)
        try repo.apply(patch)
        #expect(try read(f, "f") == "private\n")
        #expect(try f.git("count-objects") == before)
    }

    @Test func backwardSearchAndAdjacentHunks() throws {
        let f = try baseFixture(["f": "start\nA\nB\nC\nend\n"])
        defer { f.cleanUp() }
        let patch = "--- a/f\n+++ b/f\n@@ -5 +5 @@\n-A\n+new\n@@ -6 +6 @@\n-B\n+next\n"
        let repo = try f.open()
        #expect(try repo.apply(patch).files.first?.hunkOffsets == [-3, 0])
        #expect(try read(f, "f") == "start\nnew\nnext\nC\nend\n")
    }

    @Test func binaryWorkingFileAndEmbeddedNulAreRefused() throws {
        let f = try baseFixture(["f": "x\n", "bin": "x\n\0\n"])
        defer { f.cleanUp() }
        let repo = try f.open()
        #expect(applyError(repo, "--- f\n+++ f\n@@ -1 +1 @@\n-x\n+y\0\n") != nil)
        #expect(applyError(repo, "--- bin\n+++ bin\n@@ -1 +1 @@\n-x\n+y\n") != nil)
        #expect(try read(f, "f") == "x\n")
        #expect(try read(f, "bin") == "x\n\0\n")
    }
}
