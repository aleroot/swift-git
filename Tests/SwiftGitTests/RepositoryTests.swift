import Foundation
import Testing

@testable import SwiftGit

extension Fixture {
    func openIsolated() throws -> Repository {
        try Repository(at: URL(fileURLWithPath: path), environment: .init(homeDirectory: URL(fileURLWithPath: path)))
    }

    /// Fills the repository with a history that exercises deltas, subtrees, modes and symlinks.
    func populate() throws {
        var lines = (1...400).map { "line \($0) of a file that is long enough to be worth storing as a delta" }
        for revision in 1...6 {
            lines[revision * 37] = "changed in revision \(revision)"
            lines.append("appended in revision \(revision)")
            try write("big.txt", lines.joined(separator: "\n") + "\n")
            try write("src/module\(revision)/file.swift", "let revision = \(revision)\n")
            try write("README.md", "# Fixture\n\nRevision \(revision)\n")
            try commit("revision \(revision)")
        }
        try write("bin/tool", "#!/bin/sh\necho tool\n")
        try git("update-index", "--add", "--chmod=+x", "bin/tool")
        try FileManager.default.createSymbolicLink(atPath: path + "/link", withDestinationPath: "README.md")
        try write("empty", "")
        try write("binary.dat", "abc\u{0}def")
        try commit("modes and links")
        try git("tag", "-a", "v1.0", "-m", "first release")
    }
}

/// Reads every object git knows about and checks type, size and hash.
private func verifyAllObjects(_ fixture: Fixture, algorithm: HashAlgorithm = .sha1) throws -> Int {
    let repository = try fixture.openIsolated()
    let listing = try fixture.git("cat-file", "--batch-all-objects", "--batch-check").lines
    for line in listing {
        let fields = line.split(separator: " ")
        let id = try #require(ObjectID(hex: String(fields[0])))
        let object = try repository.object(id)
        #expect(object.type.rawValue == fields[1])
        #expect(object.data.count == Int(fields[2]))
        #expect(ObjectHasher.id(of: object.type, content: object.data, algorithm: algorithm) == id)
    }
    return listing.count
}

@Suite struct ObjectTests {
    @Test func readsLooseObjects() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        try fixture.populate()
        #expect(try verifyAllObjects(fixture) > 30)
    }

    @Test func readsPackedAndDeltifiedObjects() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        try fixture.populate()
        try fixture.git("repack", "-adfq", "--depth=50", "--window=50")
        try fixture.git("prune-packed")
        #expect(
            FileSystem.entries(of: fixture.path + "/.git/objects").allSatisfy { $0.name == "pack" || $0.name == "info" }
        )
        #expect(try verifyAllObjects(fixture) > 30)
    }

    @Test func seesObjectsPackedAfterOpening() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        try fixture.populate()
        let repository = try fixture.openIsolated()
        let head = try #require(try repository.head().commitID)
        #expect(try repository.commit(head).summary == "modes and links")

        // Repack behind the repository's back, then add more history in a second pack.
        try fixture.git("gc", "-q")
        try fixture.write("later.txt", "later\n")
        let later = try #require(ObjectID(hex: try fixture.commit("later")))
        try fixture.git("repack", "-dq")
        #expect(try repository.commit(later).summary == "later")
        #expect(try repository.log(limit: nil).count == 8)
    }

    @Test func readsThroughAlternates() throws {
        let origin = try Fixture()
        defer { origin.cleanUp() }
        try origin.populate()
        try origin.git("gc", "-q")
        let clone = try Fixture(["clone", "-q", "--shared", origin.path, "."])
        defer { clone.cleanUp() }
        try clone.write("own.txt", "stored in the clone\n")
        try clone.commit("own")
        #expect(FileSystem.entries(of: clone.path + "/.git/objects/pack").isEmpty)
        #expect(try verifyAllObjects(clone) > 30)
        #expect(try clone.openIsolated().log().count == 8)
    }

    @Test func readsSHA256Repositories() throws {
        let fixture = try Fixture(["init", "-q", "-b", "main", "--object-format=sha256"])
        defer { fixture.cleanUp() }
        try fixture.populate()
        #expect(try fixture.openIsolated().objectFormat == .sha256)
        #expect(try verifyAllObjects(fixture, algorithm: .sha256) > 30)
        try fixture.git("gc", "-q")
        #expect(try verifyAllObjects(fixture, algorithm: .sha256) > 30)

        try fixture.write("README.md", "changed\n")
        let status = try fixture.openIsolated().status()
        #expect(status.entries.map(\.path) == ["README.md"])
    }

    @Test func parsesCommitsTreesAndTags() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        try fixture.populate()
        let repository = try fixture.openIsolated()

        let commit = try repository.commit(try repository.resolve("HEAD"))
        #expect(commit.author.name == "Ada Lovelace")
        #expect(commit.author.email == "ada@example.com")
        #expect(commit.committer.name == "Grace Hopper")
        #expect(commit.message == "modes and links\n")
        #expect(commit.parentIDs.map(\.hex) == [try fixture.git("rev-parse", "HEAD~1")])
        #expect(String(commit.committer.timestamp) == (try fixture.git("log", "-1", "--format=%ct")))

        let expected = try fixture.git("ls-tree", "HEAD").lines.map { line -> String in
            let fields = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
            return "\(fields[0]) \(fields[2]) \(fields[3])"
        }
        #expect(try repository.tree(commit.treeID).entries.map { "\($0.mode) \($0.id) \($0.name)" } == expected)

        let tag = try repository.tag(try repository.resolve("v1.0"))
        #expect(tag.name == "v1.0")
        #expect(tag.targetID == commit.id)
        #expect(tag.message == "first release\n")

        #expect(try repository.blob(at: "src/module3/file.swift", in: commit.id) == Array("let revision = 3\n".utf8))
        #expect(try repository.blob(at: "src/missing.swift", in: commit.id) == nil)
    }

    @Test func resolvesRevisions() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        try fixture.populate()
        try fixture.git("branch", "feature", "HEAD~3")
        let repository = try fixture.openIsolated()
        let short = String(try fixture.git("rev-parse", "HEAD~2").prefix(9))

        for expression in [
            "HEAD", "@", "main", "HEAD~3", "HEAD^", "HEAD^^", "main~2^", "feature", "refs/heads/feature",
            "v1.0", "v1.0^{commit}", "v1.0^{}", "HEAD^{tree}", "HEAD:README.md", "HEAD~2:src", "v1.0~1", short,
        ] {
            #expect(
                try repository.resolve(expression).hex == (try fixture.git("rev-parse", expression)), "\(expression)")
        }
        #expect(throws: GitError.invalidRevision("nonsense")) { try repository.resolve("nonsense") }
        #expect(throws: GitError.invalidRevision("HEAD~99")) { try repository.resolve("HEAD~99") }
    }
}

@Suite struct ReferenceTests {
    private func expectedBranches(_ fixture: Fixture, _ pattern: String) throws -> [String] {
        try fixture.git("for-each-ref", "--format=%(refname) %(objectname)", pattern).lines.filter {
            !$0.contains("/HEAD ")
        }
    }

    @Test func listsLooseAndPackedBranches() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        try fixture.populate()
        try fixture.git("branch", "feature/one", "HEAD~2")
        try fixture.git("branch", "feature/two", "HEAD~4")
        try fixture.git("update-ref", "refs/remotes/origin/main", "HEAD~1")
        try fixture.git("symbolic-ref", "refs/remotes/origin/HEAD", "refs/remotes/origin/main")
        let repository = try fixture.openIsolated()

        func actual(_ kind: Branch.Kind) throws -> [String] {
            try repository.branches(kind).map { "\($0.referenceName) \($0.tip)" }
        }
        #expect(try actual(.local) == expectedBranches(fixture, "refs/heads"))
        #expect(try actual(.remote) == expectedBranches(fixture, "refs/remotes"))

        try fixture.git("pack-refs", "--all")
        try fixture.git("branch", "-f", "feature/one", "HEAD~1")
        #expect(try actual(.local) == expectedBranches(fixture, "refs/heads"))
        #expect(try repository.branches().first { $0.isCurrent }?.name == "main")
        #expect(try repository.references(withPrefix: "refs/tags/").map(\.name) == ["refs/tags/v1.0"])
    }

    @Test func reportsHeadStates() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let repository = try fixture.openIsolated()
        #expect(try repository.head() == .branch(name: "main", tip: nil))
        #expect(try repository.log().isEmpty)
        #expect(try repository.status().isClean)

        try fixture.populate()
        let tip = try #require(ObjectID(hex: try fixture.git("rev-parse", "HEAD")))
        #expect(try repository.head() == .branch(name: "main", tip: tip))

        try fixture.git("checkout", "-q", "--detach", "HEAD~1")
        let detached = try #require(ObjectID(hex: try fixture.git("rev-parse", "HEAD")))
        #expect(try repository.head() == .detached(detached))
    }

    @Test func readsUpstreamAndRemotes() throws {
        let origin = try Fixture()
        defer { origin.cleanUp() }
        try origin.populate()
        let clone = try Fixture(["clone", "-q", origin.path, "."])
        defer { clone.cleanUp() }
        try clone.write("local.txt", "local\n")
        try clone.commit("local work")
        try clone.git("update-ref", "refs/remotes/origin/main", "HEAD~3")

        let repository = try clone.openIsolated()
        #expect(repository.remotes() == [Remote(name: "origin", url: origin.path)])
        let main = try #require(try repository.branches(.local).first)
        #expect(main.upstream == "refs/remotes/origin/main")
        #expect(try repository.resolve("@{upstream}").hex == (try clone.git("rev-parse", "@{upstream}")))

        let upstream = try repository.resolve("origin/main")
        let counts = try repository.aheadBehind(local: main.tip, upstream: upstream)
        #expect(counts.ahead == 3)
        #expect(counts.behind == 0)
    }

    @Test func opensLinkedWorktrees() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        try fixture.populate()
        let linked = fixture.path + "-linked"
        defer { try? FileManager.default.removeItem(atPath: linked) }
        try fixture.git("worktree", "add", "-q", "-b", "agent", linked, "HEAD~2")
        try "agent edit\n".write(toFile: linked + "/README.md", atomically: true, encoding: .utf8)

        let repository = try Repository(at: URL(fileURLWithPath: linked + "/src"), environment: .isolated)
        #expect(repository.workingDirectory?.path == linked)
        #expect(repository.commonDirectory.path == fixture.path + "/.git")
        #expect(try repository.head().branchName == "agent")
        #expect(try repository.head().commitID?.hex == (try fixture.git("rev-parse", "HEAD~2")))
        #expect(try repository.status().entries.map(\.path) == ["README.md"])
        #expect(try repository.branches(.local).map(\.name) == ["agent", "main"])
        #expect(repository.worktrees().map(\.path.path) == [fixture.path, linked])
        #expect(repository.worktrees().map(\.isCurrent) == [false, true])

        // The main working tree is unaffected by the linked one.
        #expect(try fixture.openIsolated().status().isClean)
    }

    @Test func rejectsNonRepositories() throws {
        let directory = NSTemporaryDirectory() + "swiftgit-none-" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: directory) }
        #expect(throws: GitError.notARepository(path: directory)) {
            try Repository(at: URL(fileURLWithPath: directory), environment: .isolated)
        }
    }
}

@Suite struct HistoryTests {
    /// main: A-B-C---M-F   side: B-D-E (merged at M)
    private func branchy() throws -> Fixture {
        let fixture = try Fixture()
        for name in ["a", "b"] {
            try fixture.write("\(name).txt", "\(name)\n")
            try fixture.commit(name)
        }
        try fixture.git("checkout", "-q", "-b", "side")
        for name in ["d", "e"] {
            try fixture.write("\(name).txt", "\(name)\n")
            try fixture.commit(name)
        }
        try fixture.git("checkout", "-q", "main")
        try fixture.write("c.txt", "c\n")
        try fixture.commit("c")
        try fixture.git("branch", "before-merge")
        try fixture.git("merge", "-q", "--no-ff", "-m", "merge side", "side")
        try fixture.write("a.txt", "a again\n")
        try fixture.commit("f")
        return fixture
    }

    @Test func logMatchesRevList() throws {
        let fixture = try branchy()
        defer { fixture.cleanUp() }
        let repository = try fixture.openIsolated()
        #expect(try repository.log().map(\.id.hex) == (try fixture.git("rev-list", "HEAD").lines))
        #expect(try repository.log(limit: 3).map(\.summary) == ["f", "merge side", "c"])
        #expect(try repository.log(from: try repository.resolve("side")).map(\.summary) == ["e", "d", "b", "a"])
        #expect(
            try repository.log(path: "a.txt").map(\.id.hex)
                == (try fixture.git("rev-list", "HEAD", "--", "a.txt").lines))
        #expect(try repository.log(path: "d.txt").map(\.summary).contains("d"))
    }

    @Test func mergeBaseAndAheadBehindMatchGit() throws {
        let fixture = try branchy()
        defer { fixture.cleanUp() }
        let repository = try fixture.openIsolated()
        for (first, second) in [
            ("before-merge", "side"), ("main", "side"), ("side", "before-merge"), ("main", "main~1"),
            ("side~1", "before-merge"),
        ] {
            let a = try repository.resolve(first), b = try repository.resolve(second)
            #expect(
                try repository.mergeBase(a, b)?.hex == (try fixture.git("merge-base", first, second)),
                "\(first) \(second)")
            let expected = try fixture.git("rev-list", "--left-right", "--count", "\(first)...\(second)").split(
                separator: "\t")
            let counts = try repository.aheadBehind(local: a, upstream: b)
            #expect(["\(counts.ahead)", "\(counts.behind)"] == expected.map(String.init), "\(first) \(second)")
        }
    }

    @Test func countsAheadBehindDespiteClockSkew() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let tree = try fixture.git(["mktree"], input: "")
        func commit(_ name: String, at time: Int, parents: [String]) throws -> String {
            let date = "\(1_700_000_000 + time) +0000"
            return try fixture.git(
                ["commit-tree", tree, "-m", name] + parents.flatMap { ["-p", $0] },
                environment: ["GIT_AUTHOR_DATE": date, "GIT_COMMITTER_DATE": date]
            )
        }
        // `shared` is dated after its descendants, so a walk by date meets it
        // on the first side long before the second side gets there.
        let shared = try commit("shared", at: 100, parents: [])
        let middle = try commit("middle", at: 10, parents: [shared])
        let base = try commit("base", at: 180, parents: [middle])
        let second = try commit("second", at: 190, parents: [base])
        let first = try commit("first", at: 200, parents: [base, shared])

        let repository = try fixture.openIsolated()
        let a = try #require(ObjectID(hex: first)), b = try #require(ObjectID(hex: second))
        let counts = try repository.aheadBehind(local: a, upstream: b)
        let expected = try fixture.git("rev-list", "--left-right", "--count", "\(first)...\(second)").split(
            separator: "\t")
        #expect(["\(counts.ahead)", "\(counts.behind)"] == expected.map(String.init))
        #expect(counts == (1, 1))
        #expect(try repository.mergeBase(a, b)?.hex == (try fixture.git("merge-base", first, second)))
        let reversed = try repository.aheadBehind(local: b, upstream: a)
        #expect(reversed == (1, 1))
    }

    /// Everything a walk asks of history, as lines that can be compared.
    private func summary(of repository: Repository, revisions: [String]) throws -> [String] {
        var lines = try repository.log().map(\.id.hex)
        for (position, first) in revisions.enumerated() {
            for second in revisions[(position + 1)...] {
                let a = try repository.resolve(first), b = try repository.resolve(second)
                let counts = try repository.aheadBehind(local: a, upstream: b)
                lines.append(
                    "\(first) \(second) \(counts.ahead) \(counts.behind) \(try repository.mergeBase(a, b)?.hex ?? "none")"
                )
            }
        }
        lines += try repository.log(path: "a.txt").map { "a.txt " + $0.id.hex }
        return lines
    }

    @Test func readsCommitGraphFilesAndChains() throws {
        let fixture = try branchy()
        defer { fixture.cleanUp() }
        // A merge of three branches: its extra parents live in the graph's edge list.
        for name in ["x", "y"] {
            try fixture.git("checkout", "-q", "-b", name, "main~1")
            try fixture.write("\(name).txt", "\(name)\n")
            try fixture.commit(name)
        }
        try fixture.git("checkout", "-q", "main")
        try fixture.git("merge", "-q", "--no-ff", "-m", "octopus", "x", "y")
        let revisions = ["main", "side", "x", "y", "before-merge", "main~2"]
        let expected = try summary(of: try fixture.openIsolated(), revisions: revisions)
        #expect(expected.first == (try fixture.git("rev-parse", "HEAD")))

        try fixture.git("commit-graph", "write", "--reachable")
        #expect(FileManager.default.fileExists(atPath: fixture.path + "/.git/objects/info/commit-graph"))
        let graph = try #require(CommitGraphFile(objectDirectory: fixture.path + "/.git/objects", hashLength: 20))
        let octopus = try #require(ObjectID(hex: try fixture.git("rev-parse", "HEAD")))
        #expect(
            graph.node(octopus)?.parentIDs.map(\.hex)
                == (try fixture.git("rev-list", "--parents", "-n", "1", "HEAD").split(separator: " ").dropFirst().map(
                    String.init)))
        #expect(try summary(of: try fixture.openIsolated(), revisions: revisions) == expected)

        // Commits made after the graph was written are not in it, and are read as objects.
        try fixture.write("late.txt", "late\n")
        try fixture.commit("after the graph")
        let later = try summary(of: try fixture.openIsolated(), revisions: revisions)
        #expect(later.first == (try fixture.git("rev-parse", "HEAD")))
        #expect(later.count == expected.count + 1)

        // An incremental graph: a chain of files, the new commit in the top one.
        try FileManager.default.removeItem(atPath: fixture.path + "/.git/objects/info/commit-graph")
        try fixture.git("commit-graph", "write", "--reachable", "--split=no-merge")
        try fixture.write("later.txt", "later\n")
        try fixture.commit("second layer")
        try fixture.git("commit-graph", "write", "--reachable", "--split=no-merge")
        let chain = try String(
            contentsOfFile: fixture.path + "/.git/objects/info/commit-graphs/commit-graph-chain", encoding: .utf8)
        #expect(chain.lines.count == 2)
        let chained = try #require(CommitGraphFile(objectDirectory: fixture.path + "/.git/objects", hashLength: 20))
        for line in try fixture.git("rev-list", "--parents", "HEAD").lines {
            let ids = line.split(separator: " ").map(String.init)
            let id = try #require(ObjectID(hex: ids[0]))
            #expect(chained.node(id)?.parentIDs.map(\.hex) == Array(ids.dropFirst()))
        }
        #expect(try fixture.openIsolated().log().map(\.id.hex) == (try fixture.git("rev-list", "HEAD").lines))
    }

    /// A change that was made on a side branch and thrown away by the merge is not part of
    /// the history of the file, and neither is the side of a change made twice.
    @Test func pathHistoryIsSimplifiedLikeGit() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        try fixture.write("file.txt", "one\n")
        try fixture.write("other.txt", "other\n")
        try fixture.commit("base")
        try fixture.git("checkout", "-q", "-b", "discarded")
        try fixture.write("file.txt", "an experiment\n")
        try fixture.commit("experiment on the side")
        try fixture.git("checkout", "-q", "main")
        try fixture.write("other.txt", "other, changed\n")
        try fixture.commit("unrelated")
        try fixture.git("merge", "-q", "--no-ff", "-s", "ours", "-m", "merge, keeping ours", "discarded")

        try fixture.git("checkout", "-q", "-b", "twin")
        try fixture.write("file.txt", "two\n")
        try fixture.commit("change on the twin")
        try fixture.git("checkout", "-q", "main")
        try fixture.write("file.txt", "two\n")
        try fixture.commit("the same change on main")
        try fixture.git("merge", "-q", "--no-ff", "-m", "merge the twin", "twin")
        try fixture.write("dir/nested.txt", "nested\n")
        try fixture.commit("a directory")

        let repository = try fixture.openIsolated()
        for path in ["file.txt", "other.txt", "dir", "dir/nested.txt", "missing.txt"] {
            #expect(
                try repository.log(path: path).map(\.id.hex)
                    == (try fixture.git("log", "--format=%H", "--", path).lines), "\(path)")
        }
        #expect(!(try repository.log(path: "file.txt").map(\.summary).contains("experiment on the side")))
        #expect(try repository.log(limit: 1, path: "file.txt").count == 1)
    }

    @Test func stopsAtShallowBoundary() throws {
        let origin = try branchy()
        defer { origin.cleanUp() }
        let clone = try Fixture(["clone", "-q", "--depth", "2", "file://" + origin.path, "."])
        defer { clone.cleanUp() }
        let repository = try clone.openIsolated()
        #expect(try repository.log().map(\.id.hex) == (try clone.git("rev-list", "HEAD").lines))
    }
}
