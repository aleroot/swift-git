// The examples of the README and of the DocC articles, kept compiling and running. Only the
// public API is imported, as an application would.

import Foundation
import SwiftGit
import Testing

@Suite struct DocumentationExamplesTests {
    /// A repository with a `main` branch, a branch tracking it, and uncommitted work.
    private func project() throws -> Fixture {
        let fixture = try Fixture()
        try fixture.write("README.md", "# Project\n")
        try fixture.write("Sources/App/Main.swift", "print(\"one\")\n")
        try fixture.commit("first")
        for revision in 2...4 {
            try fixture.write("Sources/App/Main.swift", "print(\"\(revision)\")\n")
            try fixture.commit("revision \(revision)")
        }
        try fixture.git("checkout", "-q", "-b", "feature")
        try fixture.git("config", "branch.feature.remote", ".")
        try fixture.git("config", "branch.feature.merge", "refs/heads/main")
        try fixture.write("Sources/App/Feature.swift", "let feature = true\n")
        try fixture.commit("feature")
        try fixture.write("README.md", "# Project\n\nNow with a feature.\n")
        try fixture.write("notes.txt", "untracked\n")
        return fixture
    }

    @Test func readme() throws {
        let fixture = try project()
        defer { fixture.cleanUp() }
        let projectURL = URL(fileURLWithPath: fixture.path)

        let repository = try Repository(at: projectURL)  // working tree, a directory inside it, or .git

        // Where am I?
        let head = try repository.head()  // .branch(name:tip:) or .detached
        let branches = try repository.branches(.local)
        let state = repository.state()  // .merge, .rebase, ... or .none
        #expect(head.branchName == "feature" && branches.count == 2 && state == .none)

        // What changed?
        let status = try repository.status()  // one entry per path: staged + unstaged + conflict
        for entry in status.entries { print(entry.path, entry.staged?.kind as Any, entry.unstaged?.kind as Any) }
        let changes = try repository.changes(.workingTree())  // the cheap list: HEAD → working tree
        let patch = try repository.patch(for: changes[0])  // hunks of one file, on demand
        let text = try repository.diff(.staged).unifiedText  // like `git diff --cached`
        #expect(status.entries.map(\.path) == ["README.md", "notes.txt"])
        #expect(patch.additions == 2 && text.isEmpty)

        let diff = try repository.diff(.workingTree())  // everything not committed yet
        #expect(diff.unifiedText.contains("+Now with a feature."))

        // What did this branch do, compared with main?
        let main = try repository.resolve("main")
        if let tip = head.commitID, let base = try repository.mergeBase(main, tip) {
            let counts = try repository.aheadBehind(local: tip, upstream: main)
            let branchChanges = try repository.changes(.workingTree(base: base))
            #expect(counts == (1, 0))
            #expect(branchChanges.map(\.path) == ["README.md", "Sources/App/Feature.swift", "notes.txt"])
        }

        // History
        let commits = try repository.log(limit: 50)
        let fileHistory = try repository.log(path: "Sources/App/Main.swift")
        let shown = try repository.diff(.commit(commits[0].id))  // like `git show`
        let old = try repository.blob(at: "README.md", in: try repository.resolve("HEAD~3"))
        #expect(commits.count == 5 && fileHistory.count == 4 && shown.patches.count == 1)
        #expect(old.map { String(decoding: $0, as: UTF8.self) } == "# Project\n")

        repository.purgeCaches()
        #expect(try repository.status() == status)
    }

    @Test func gettingStarted() async throws {
        let fixture = try project()
        defer { fixture.cleanUp() }
        let projectURL = URL(fileURLWithPath: fixture.path)
        let repository = try Repository(at: projectURL, environment: .isolated)

        let status = try await Task.detached { try repository.status() }.value
        #expect(!status.isClean)

        switch try repository.head() {
        case .branch(let name, let tip): print("on \(name)", tip?.abbreviated() ?? "no commits yet")
        case .detached(let id): print("detached at \(id.abbreviated())")
        }

        let branches = try repository.branches(.local)
        if let branch = branches.first(where: \.isCurrent), let upstream = branch.upstream {
            let counts = try repository.aheadBehind(local: branch.tip, upstream: try repository.resolve(upstream))
            print("\(counts.ahead) ahead, \(counts.behind) behind")
            #expect(counts == (1, 0))
        } else {
            Issue.record("the current branch tracks main")
        }

        for commit in try repository.log(limit: 50) {
            print(commit.id.abbreviated(), commit.author.name, commit.summary)
        }

        var outcome = ""
        do {
            let repository = try Repository(
                at: URL(fileURLWithPath: NSTemporaryDirectory() + "no-repository-\(UUID().uuidString)"))
            _ = try repository.status()
        } catch .notARepository {
            outcome = "pick another folder"
        } catch .bareRepository {
            outcome = "no working tree"
        } catch {
            outcome = error.description
        }
        #expect(outcome == "pick another folder")
    }

    @Test func viewingChanges() throws {
        let fixture = try project()
        defer { fixture.cleanUp() }
        let repository = try Repository(at: URL(fileURLWithPath: fixture.path), environment: .isolated)

        var lines: [String] = []
        let status = try repository.status()
        for entry in status.entries {
            if let conflict = entry.conflict {
                lines.append("conflict (\(conflict)): \(entry.path)")
            } else if entry.isUntracked {
                lines.append("untracked: \(entry.path)")
            } else {
                lines.append(
                    "\(entry.staged?.kind.rawValue ?? "-") \(entry.unstaged?.kind.rawValue ?? "-") \(entry.path)")
            }
        }
        #expect(lines == ["- modified README.md", "untracked: notes.txt"])

        let changes = try repository.changes(.workingTree())
        let patch = try repository.patch(for: changes[0])
        for hunk in patch.hunks {
            print(hunk.header)
            for line in hunk.lines { print(line.oldNumber ?? 0, line.newNumber ?? 0, line.kind, line.text) }
        }
        #expect(patch.hunks.map(\.header) == ["@@ -1 +1,3 @@"])
    }

    /// The agent workflows of docs/USAGE.md: search options, patch apply, worktree
    /// integration, batch restore, amend and log filters.
    @Test func agentWorkflows() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let original = "func parse() {}\n// TODO: fix\n"
        try fixture.write("Sources/Parser.swift", original)
        try fixture.write("Sources/Generated/Out.swift", "// TODO: generated\n")
        try fixture.commit("base")
        let repository = try Repository(at: URL(fileURLWithPath: fixture.path), environment: .isolated)
        let signature = Signature(
            name: "Agent", email: "agent@example.com", timestamp: 1_700_000_000, timeZoneOffsetMinutes: 0)

        // Discover files with the agent's grep.
        var search = SearchOptions()
        search.isRegex = true
        search.ignoresCase = true
        search.paths = ["Sources"]
        search.excluding = ["Sources/Generated"]
        search.contextLines = 2
        search.limit = 50
        let hits = try repository.search("func\\s+parse", options: search)
        #expect(hits.matches.map(\.path) == ["Sources/Parser.swift"])
        search.mode = .filesWithMatches
        let names = try repository.search("TODO", options: search).files.map(\.path)
        #expect(names == ["Sources/Parser.swift"])

        // Apply a reviewed patch: check writes nothing, apply lands it, reverse undoes it.
        let edited = "func parse() { try run() }\n// TODO: fix\n"
        try fixture.write("Sources/Parser.swift", edited)
        let patch = try repository.diff(.unstaged).unifiedText
        try fixture.write("Sources/Parser.swift", original)
        var check = ApplyOptions()
        check.check = true
        try repository.apply(patch, options: check)
        #expect(try String(contentsOfFile: fixture.path + "/Sources/Parser.swift", encoding: .utf8) == original)
        try repository.apply(patch)
        #expect(try String(contentsOfFile: fixture.path + "/Sources/Parser.swift", encoding: .utf8) == edited)
        var undo = ApplyOptions()
        undo.reverse = true
        try repository.apply(patch, options: undo)
        #expect(try String(contentsOfFile: fixture.path + "/Sources/Parser.swift", encoding: .utf8) == original)

        // Isolate a parallel task, then integrate it without a Git process.
        let branch = try repository.createBranch("agent/fix-parser")
        let tree = try repository.createWorktree(
            at: URL(fileURLWithPath: fixture.path + "-tree"), branch: branch)
        defer { try? FileManager.default.removeItem(atPath: fixture.path + "-tree") }
        let isolated = try Repository(at: tree.path, environment: .isolated)
        try edited.write(toFile: tree.path.path + "/Sources/Parser.swift", atomically: true, encoding: .utf8)
        let change = try #require(isolated.changes(.unstaged).first { $0.path == "Sources/Parser.swift" })
        try isolated.stage(change)
        let id = try isolated.createCommit(message: "Fix parser", author: signature)
        try repository.mergeFastForward(to: "agent/fix-parser")
        #expect(try repository.head().commitID == id)
        try repository.removeWorktree(tree)
        try repository.deleteBranch("agent/fix-parser")

        // Undo a set of changes: discard the working edit, then unstage the rest.
        try fixture.write("Sources/Parser.swift", "staged edit\n")
        try fixture.git("add", "Sources/Parser.swift")
        try fixture.write("Sources/Parser.swift", "staged edit\nworking edit\n")
        try repository.restore(
            repository.changes(.unstaged).filter { $0.kind != .untracked }, in: .workingTree)
        #expect(try String(contentsOfFile: fixture.path + "/Sources/Parser.swift", encoding: .utf8) == "staged edit\n")
        try repository.restore(repository.changes(.staged), in: .index)
        // Unstaging keeps the working file: it is now an unstaged edit against HEAD again.
        #expect(try repository.changes(.staged).isEmpty)
        #expect(try repository.changes(.unstaged).map(\.path) == ["Sources/Parser.swift"])

        // Amend the last commit and search history.
        try fixture.write("Sources/Parser.swift", "amended\n")
        try fixture.git("add", "-A")
        let fixed = try repository.createCommit(
            message: "Fix parser (reviewed)", author: signature, amend: true)
        #expect(try repository.commit(fixed).parentIDs.count == 1)
        #expect(try repository.commit(fixed).summary == "Fix parser (reviewed)")
        #expect(
            try repository.blob(at: "Sources/Parser.swift", in: fixed).map { String(decoding: $0, as: UTF8.self) }
                == "amended\n")
        var filter = LogFilter()
        filter.message = "parser"
        filter.since = 1_700_000_000
        let recent = try repository.log(limit: 20, matching: filter)
        #expect(recent.map(\.id) == [fixed])
    }
}
