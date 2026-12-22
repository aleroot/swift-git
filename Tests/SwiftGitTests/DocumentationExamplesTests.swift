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
}
