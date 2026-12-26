import Foundation
import Testing

@testable import SwiftGit

extension Status {
    /// The status in `git status --porcelain=v1` notation, for comparison with git.
    var porcelain: [String] {
        func letter(_ change: FileChange?) -> Character {
            switch change?.kind {
            case nil: " "
            case .added: "A"
            case .deleted: "D"
            case .modified: "M"
            case .renamed: "R"
            case .typeChanged: "T"
            case .untracked: "?"
            case .conflicted: "U"
            }
        }
        return entries.flatMap { entry -> [String] in
            // git names an untracked nested repository as a directory.
            if entry.isUntracked {
                let untracked = "?? \(entry.path)\(entry.unstaged?.new?.mode.kind == .gitlink ? "/" : "")"
                // A file removed from the index and still on disk: git prints the path twice.
                return entry.staged == nil ? [untracked] : ["\(letter(entry.staged))  \(entry.path)", untracked]
            }
            if let conflict = entry.conflict {
                let code =
                    switch conflict {
                    case .bothModified: "UU"
                    case .bothAdded: "AA"
                    case .bothDeleted: "DD"
                    case .addedByUs: "AU"
                    case .addedByThem: "UA"
                    case .deletedByUs: "DU"
                    case .deletedByThem: "UD"
                    }
                return ["\(code) \(entry.path)"]
            }
            let origin = (entry.staged?.oldPath ?? entry.unstaged?.oldPath).map { "\($0) -> " } ?? ""
            return ["\(letter(entry.staged))\(letter(entry.unstaged)) \(origin)\(entry.path)"]
        }.sorted()
    }
}

extension Fixture {
    func porcelain() throws -> [String] {
        // `git status` strips leading whitespace through the helper, so ask for NUL-free raw lines.
        try git("status", "--porcelain=v1", "--untracked-files=all").split(separator: "\n").map(String.init).sorted()
    }

    /// Leaves the working tree with every kind of change `git status` distinguishes.
    func makeChanges() throws {
        try write("README.md", "# Fixture\n\nStaged edit\n")
        try git("add", "README.md")
        try write("README.md", "# Fixture\n\nStaged edit\nUnstaged edit\n")
        try write("src/module1/file.swift", "let revision = 1\nlet extra = true\n")
        try write("staged-new.txt", "new\n")
        try git("add", "staged-new.txt")
        try git("rm", "-q", "src/module2/file.swift")
        try remove("src/module3/file.swift")
        try git("mv", "src/module4/file.swift", "src/module4/renamed.swift")
        try write("untracked.txt", "untracked\n")
        try write("src/new/deep/untracked.swift", "// deep\n")
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path + "/empty")
        try remove("link")
        try write("link", "no longer a link\n")
    }
}

@Suite struct StatusTests {
    @Test func refreshesOnlyTheTrackedFilesThatWereSaved() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        for path in ["a", "src/b", "src/c", "src/d", "other"] { try fixture.write(path, "old\n") }
        try fixture.commit("base")
        try fixture.git("update-index", "--skip-worktree", "src/d")
        try fixture.write("src/d", "skip\n")
        try fixture.write("src/b", "staged\n")
        try fixture.git("add", "src/b")
        try fixture.write("src/b", "draft\n")
        try fixture.remove("a")
        try fixture.write("other", "unrelated\n")
        try fixture.write("new", "untracked\n")
        try fixture.write("intent", "intent\n")
        try fixture.git("add", "-N", "intent")
        try fixture.git("update-index", "--index-version", "4")
        let repository = try fixture.openIsolated()
        let paths = ["src/b", "src", "src/c", "src/d", "new", "a", "intent", "src/b", "", "../a", "a\0b"]
        let selected = try repository.unstagedChanges(forTrackedPaths: paths)
        #expect(selected.map(\.path) == ["a", "intent", "src/b"])
        let expected = try repository.changes(.unstaged).filter { paths.contains($0.path) && $0.kind != .untracked }
        #expect(selected == expected)
        try fixture.git("add", "src/b")
        #expect(try repository.unstagedChanges(forTrackedPaths: ["src/b"]).isEmpty)
        try fixture.write("src/b", "again\n")
        let saved = try repository.unstagedChanges(forTrackedPaths: ["src/b"])
        #expect(try repository.diff(for: saved).unifiedText.contains("-draft\n+again\n"))
    }

    @Test func targetedRefreshStopsAtReplacedDirectories() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        try fixture.write("src/nested/file", "old\n")
        try fixture.commit("base")
        try fixture.remove("src")
        try fixture.write("replacement/nested/file", "new\n")
        try FileManager.default.createSymbolicLink(atPath: fixture.path + "/src", withDestinationPath: "replacement")
        let changes = try fixture.openIsolated().unstagedChanges(forTrackedPaths: ["src/nested/file"])
        #expect(changes.map(\.kind) == [.deleted])
    }

    @Test func selectedPatchesRespectOrderBudgetAndSubsequentSaves() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        try fixture.write("a", "old\n")
        try fixture.commit("base")
        try fixture.write("a", "first\n")
        try fixture.write("b", "new\n")
        let repository = try fixture.openIsolated()
        let rows = Array(try repository.changes(.unstaged).reversed())
        try fixture.write("a", "second\n")
        let patches = try repository.diff(for: rows).patches
        let fresh = try repository.diff(.unstaged).patches
        #expect(patches == Array(fresh.reversed()))
        #expect(patches == (try rows.map { try repository.patch(for: $0) }))
        #expect(patches.last?.change.new?.id != rows.last?.new?.id)
        var limits = DiffOptions()
        limits.maximumDiffSize = 4
        let limited = try repository.diff(for: rows, options: limits)
        #expect(limited.patches.map(\.omission) == [nil, .diffTooLarge])
        #expect(try repository.diff(for: []).patches.isEmpty)
    }

    @Test func matchesGitStatus() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        try fixture.populate()
        let repository = try fixture.openIsolated()
        #expect(try repository.status().isClean)

        try fixture.makeChanges()
        let status = try repository.status()
        #expect(status.porcelain == (try fixture.porcelain()))
        #expect(status.head.branchName == "main")
        #expect(status.state == .none)
    }

    @Test func detectsContentChangeWithUnchangedSizeAndTime() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        try fixture.write("a.txt", "one\n")
        try fixture.commit("a")
        let repository = try fixture.openIsolated()
        #expect(try repository.status().isClean)

        // Same size, written right after the index: only hashing can tell.
        try fixture.write("a.txt", "two\n")
        #expect(try repository.status().porcelain == [" M a.txt"])
        // Touched but identical content is not a change.
        try fixture.write("a.txt", "one\n")
        #expect(try repository.status().isClean)
    }

    @Test func honoursIgnoreRules() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        try fixture.write(
            ".gitignore",
            """
            # build products
            *.o
            /build/
            logs/**/*.log
            !important.o
            temp?.txt
            docs/*.html
            **/cache
            trailing-space.txt\\ 
            """)
        try fixture.write("src/.gitignore", "generated/\n!keep.o\n/local.cfg\n")
        try fixture.write(".git/info/exclude", "*.secret\n")
        try fixture.commit("ignore rules")

        for file in [
            "main.o", "important.o", "src/a.o", "src/keep.o", "src/local.cfg", "src/sub/local.cfg",
            "src/generated/x.swift",
            "build/out.bin", "src/build/out.bin", "logs/a.log", "logs/x/y/b.log", "logs/x/y/b.txt", "temp1.txt",
            "temp12.txt",
            "docs/index.html", "docs/api/index.html", "a/cache/data", "cache/data", "key.secret", "src/key.secret",
            "plain.txt",
            "nested/.gitignore", "nested/visible.txt",
        ] {
            try fixture.write(file, "content\n")
        }
        try fixture.write("nested/.gitignore", "*.txt\n!visible.txt\n")
        try fixture.write("nested/hidden.txt", "hidden\n")

        let repository = try fixture.openIsolated()
        let untracked = try repository.status().entries.filter(\.isUntracked).map(\.path)
        #expect(
            untracked == (try fixture.git("ls-files", "--others", "--exclude-standard").lines.sorted(by: pathPrecedes)))
        #expect(untracked.contains("important.o"))
        #expect(!untracked.contains("main.o"))

        var options = DiffOptions()
        options.includeUntracked = false
        #expect(try repository.status(options: options).isClean)
    }

    @Test func honoursGlobalExcludesFile() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        try fixture.write(".config/git/ignore", "*.global\n")
        try fixture.write("a.global", "x\n")
        try fixture.write("b.txt", "x\n")
        let paths = try fixture.openIsolated().status().entries.map(\.path)
        #expect(paths == [".config/git/ignore", "b.txt"])
    }

    @Test func reportsConflictsAndMergeState() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        try fixture.write("a.txt", "base\n")
        try fixture.commit("base")
        try fixture.git("checkout", "-q", "-b", "other")
        try fixture.write("a.txt", "theirs\n")
        try fixture.commit("theirs")
        try fixture.git("checkout", "-q", "main")
        try fixture.write("a.txt", "ours\n")
        try fixture.commit("ours")
        #expect(throws: FixtureError.self) { try fixture.git("merge", "-q", "other") }

        let repository = try fixture.openIsolated()
        let status = try repository.status()
        #expect(status.state == .merge)
        #expect(status.entries.map(\.path) == ["a.txt"])
        #expect(status.entries[0].isConflicted)
        #expect(try repository.unstagedChanges(forTrackedPaths: ["a.txt"]) == status.entries.compactMap(\.unstaged))
        let patch = try repository.patch(for: try #require(status.entries[0].unstaged))
        #expect(patch.unifiedText.contains("+<<<<<<< HEAD"))
    }

    @Test func reportsEveryKindOfConflict() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        for name in ["modified", "deleted-by-them", "deleted-by-us", "renamed-twice"] {
            try fixture.write("\(name).txt", "base content of \(name)\nsecond line\nthird line\n")
        }
        try fixture.commit("base")
        try fixture.git("checkout", "-q", "-b", "other")
        try fixture.write("modified.txt", "theirs\n")
        try fixture.write("added.txt", "added by them\n")
        try fixture.remove("deleted-by-them.txt")
        try fixture.write("deleted-by-us.txt", "changed by them\n")
        try fixture.git("mv", "renamed-twice.txt", "their-name.txt")
        try fixture.commit("theirs")
        try fixture.git("checkout", "-q", "main")
        try fixture.write("modified.txt", "ours\n")
        try fixture.write("added.txt", "added by us\n")
        try fixture.write("deleted-by-them.txt", "changed by us\n")
        try fixture.remove("deleted-by-us.txt")
        try fixture.git("mv", "renamed-twice.txt", "our-name.txt")
        try fixture.commit("ours")
        #expect(throws: FixtureError.self) { try fixture.git("merge", "-q", "other") }

        let status = try fixture.openIsolated().status()
        let expected = try fixture.porcelain()
        #expect(status.porcelain == expected)
        #expect(Set(expected.map { String($0.prefix(2)) }) == ["UU", "AA", "UD", "DU", "DD", "AU", "UA"])
        #expect(status.entries.allSatisfy { $0.isConflicted && $0.staged == nil && $0.unstaged?.kind == .conflicted })

        // Resolving a path takes it out of the conflicts.
        try fixture.write("modified.txt", "resolved\n")
        try fixture.git("add", "modified.txt")
        try fixture.git("rm", "-q", "deleted-by-them.txt")
        #expect(try fixture.openIsolated().status().porcelain == (try fixture.porcelain()))
    }

    @Test func reportsSubmoduleChanges() throws {
        let library = try Fixture()
        defer { library.cleanUp() }
        try library.write("f.txt", "one\n")
        try library.commit("one")
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        try fixture.write("x.txt", "x\n")
        let names = ["clean", "commit", "dirty", "untracked", "missing", "emptied", "staged"]
        for name in names {
            try fixture.git("-c", "protocol.file.allow=always", "submodule", "--quiet", "add", library.path, name)
        }
        try fixture.commit("submodules")
        let repository = try fixture.openIsolated()
        #expect(try repository.status().isClean)

        func inSubmodule(_ name: String, _ arguments: String...) throws {
            try Fixture.run(arguments, in: fixture.path + "/" + name)
        }
        try fixture.write("commit/f.txt", "one\ntwo\n")
        try inSubmodule("commit", "commit", "-qam", "two")
        try fixture.write("dirty/f.txt", "edited\n")
        try fixture.write("untracked/new.txt", "new\n")
        try fixture.remove("missing")
        try fixture.remove("emptied")
        try FileManager.default.createDirectory(atPath: fixture.path + "/emptied", withIntermediateDirectories: true)
        try fixture.write("staged/f.txt", "one\nstaged\n")
        try inSubmodule("staged", "commit", "-qam", "staged")
        try fixture.git("add", "staged")
        // Repositories that are not submodules show up as one untracked entry each.
        try Fixture.run(["init", "-q", fixture.path + "/nested"], in: fixture.path)
        try fixture.write("nested/file.txt", "n\n")
        try Fixture.run(["init", "-q", fixture.path + "/deep/empty-nested"], in: fixture.path)
        try fixture.write("deep/plain.txt", "p\n")
        // So does a linked worktree kept inside the main one, where agents like to put them.
        try fixture.git("worktree", "add", "-q", "-b", "agent", ".agents/worktree")
        try fixture.write(".agents/worktree/x.txt", "edited in the worktree\n")

        let status = try repository.status()
        #expect(status.porcelain == (try fixture.porcelain()))
        #expect(status.porcelain.contains(" M untracked"))

        // git's own diff leaves out submodules that merely have untracked files.
        let patches = try repository.diff(.unstaged).patches.filter {
            ["commit", "dirty", "missing"].contains($0.change.path)
        }
        let expected = try fixture.git("diff", "--no-color", "--abbrev=7", "--", "commit", "dirty", "missing") + "\n"
        #expect(patches.map(\.unifiedText).joined() == expected)
        #expect(
            try repository.diff(.staged).unifiedText
                == (try fixture.git("diff", "--cached", "--no-color", "--abbrev=7") + "\n"))
    }

    @Test func followsFileSystemCaseSensitivity() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        try fixture.write("README.md", "readme\n")
        try fixture.write("Sources/App/Main.swift", "main\n")
        try fixture.commit("files")
        // On a case-insensitive volume these are the same files under another spelling.
        try FileManager.default.moveItem(atPath: fixture.path + "/README.md", toPath: fixture.path + "/Readme.md")
        try FileManager.default.moveItem(atPath: fixture.path + "/Sources/App", toPath: fixture.path + "/Sources/app")
        try fixture.write("Sources/app/New.swift", "new\n")
        let status = try fixture.openIsolated().status().porcelain
        #expect(status == (try fixture.porcelain()))
    }

    /// Files, directories and links taking each other's place, and names that are spelled
    /// in more than one way.
    @Test(arguments: [false, true])
    func handlesReplacedAndOddlyNamedEntries(untrackedCache: Bool) throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        for directory in ["becomes-file", "becomes-link", "stays", "gone", "ignored-with-tracked", "target"] {
            for name in ["a.txt", "b.txt"] { try fixture.write("\(directory)/\(name)", "\(directory) \(name)\n") }
        }
        for index in 0..<40 { try fixture.write("many/file\(index).txt", "\(index)\n") }
        try fixture.write("becomes-directory", "a file\n")
        try fixture.write("with space/and \u{e9}t\u{e9}.txt", "accented, precomposed\n")
        try fixture.write("script.sh", "#!/bin/sh\n")
        try FileManager.default.createSymbolicLink(atPath: fixture.path + "/link", withDestinationPath: "stays/a.txt")
        try fixture.write(".gitignore", "ignored-with-tracked/\n*.log\n!keep.log\n")
        try fixture.git("add", "-f", ".")
        try fixture.commit("everything")
        if untrackedCache { try fixture.git("update-index", "--untracked-cache") }

        let manager = FileManager.default
        try manager.removeItem(atPath: fixture.path + "/becomes-file")
        try fixture.write("becomes-file", "now a file\n")
        try manager.removeItem(atPath: fixture.path + "/becomes-link")
        try manager.createSymbolicLink(atPath: fixture.path + "/becomes-link", withDestinationPath: "target")
        try manager.removeItem(atPath: fixture.path + "/becomes-directory")
        try fixture.write("becomes-directory/inside.txt", "now a directory\n")
        try manager.removeItem(atPath: fixture.path + "/gone")
        try manager.removeItem(atPath: fixture.path + "/link")
        try manager.createSymbolicLink(atPath: fixture.path + "/link", withDestinationPath: "stays/b.txt")
        try manager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fixture.path + "/script.sh")
        try fixture.write("ignored-with-tracked/a.txt", "edited inside an ignored directory\n")
        try fixture.write("ignored-with-tracked/new.txt", "ignored, like the directory\n")
        try fixture.write("many/file7.txt", "edited\n")
        try manager.removeItem(atPath: fixture.path + "/many/file9.txt")
        try fixture.write("many/extra.txt", "untracked among many\n")
        try fixture.write("debug.log", "ignored\n")
        try fixture.write("keep.log", "not ignored\n")
        try fixture.write("new directory/deep/file.txt", "untracked, two levels down\n")
        try manager.createDirectory(atPath: fixture.path + "/empty directory", withIntermediateDirectories: true)

        for includeUntracked in [true, false] {
            var options = DiffOptions()
            options.includeUntracked = includeUntracked
            let status = try fixture.openIsolated().status(options: options)
            // NUL-separated, so that git does not quote the names with spaces.
            let expected = try fixture.git(
                "-c", "core.quotePath=false", "status", "--porcelain=v1", "-z",
                "--untracked-files=\(includeUntracked ? "all" : "no")"
            ).split(separator: "\0").map(String.init).sorted()
            #expect(status.porcelain == expected)
        }
        #expect(try fixture.openIsolated().status().porcelain.contains(" D becomes-link/a.txt"))
    }

    /// Random sequences of the things that happen to a working tree, each state compared
    /// with what git makes of it.
    @Test(arguments: [3, 17, 4242])
    func randomWorkingTreesMatchGit(seed: UInt64) throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        var generator = SeededGenerator(state: seed)
        let directories = ["", "src/", "src/core/", "src/core/deep/", "docs/", "tests/unit/", "assets/"]
        var serial = 0
        func content() -> String {
            serial += 1
            return (0..<Int.random(in: 1...30, using: &generator)).map { "line \($0) of text \(serial)\n" }.joined()
        }
        func newPath() -> String {
            serial += 1
            return (directories.randomElement(using: &generator) ?? "") + "file\(serial).txt"
        }
        for _ in 0..<60 { try fixture.write(newPath(), content()) }
        try fixture.commit("base")

        let manager = FileManager.default
        func tracked() throws -> [String] { try fixture.git("ls-files").lines }
        func remove(_ path: String) { try? manager.removeItem(atPath: fixture.path + "/" + path) }

        for round in 0..<25 {
            for _ in 0..<Int.random(in: 1...6, using: &generator) {
                let files = try tracked()
                guard let file = files.randomElement(using: &generator) else { continue }
                let directory = file.lastIndex(of: "/").map { String(file[..<$0]) }
                switch Int.random(in: 0..<16, using: &generator) {
                case 0, 1, 2: try? fixture.write(file, content())
                case 3: remove(file)
                case 4: if let directory, directory != "src" { remove(directory) }
                case 5:
                    // A directory where a file was.
                    remove(file)
                    try? fixture.write(file + "/inside.txt", content())
                case 6:
                    // A file where a directory was.
                    if let directory, directory.contains("/") {
                        remove(directory)
                        try? fixture.write(directory, content())
                    }
                case 7:
                    remove(file)
                    try? manager.createSymbolicLink(
                        atPath: fixture.path + "/" + file, withDestinationPath: "somewhere/else")
                case 8, 9: try? fixture.write(newPath(), content())
                case 10: _ = try? fixture.git("add", "-A", "--", file)
                case 11: _ = try? fixture.git("rm", "-q", "--cached", "--", file)
                case 12: _ = try? fixture.git("mv", "--", file, newPath())
                case 13:
                    let patterns = [
                        "*.txt", "file\(Int.random(in: 1...9, using: &generator))*", "deep/", "/docs", "!file7*.txt",
                        "inside.txt",
                    ]
                    let rules =
                        (0..<2).compactMap { _ in patterns.randomElement(using: &generator) }.joined(separator: "\n")
                        + "\n"
                    try? fixture.write((directories.randomElement(using: &generator) ?? "") + ".gitignore", rules)
                case 14: try? manager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fixture.path + "/" + file)
                default:
                    // Same content, written again: only the timestamps move.
                    if let data = manager.contents(atPath: fixture.path + "/" + file) { try? fixture.write(file, data) }
                }
            }
            if round % 6 == 5 { _ = try? fixture.git("commit", "-q", "-m", "round \(round)") }

            for includeUntracked in [true, false] {
                var options = DiffOptions()
                options.includeUntracked = includeUntracked
                options.detectRenames = false
                // The library first: `git status` refreshes the index and would hide a stale entry.
                let actual = try fixture.openIsolated().status(options: options).porcelain
                let expected = try fixture.git(
                    "-c", "core.quotePath=false", "-c", "status.renames=false",
                    "status", "--porcelain=v1", "-z", "--untracked-files=\(includeUntracked ? "all" : "no")"
                ).split(separator: "\0").map(String.init).sorted()
                #expect(actual == expected, "seed \(seed), round \(round), untracked \(includeUntracked)")
            }
        }
    }

    @Test func readsIndexVersion4AndIntentToAdd() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        try fixture.populate()
        try fixture.git("update-index", "--index-version", "4")
        try fixture.makeChanges()
        try fixture.write("intent.txt", "intent\n")
        try fixture.git("add", "-N", "intent.txt")
        let repository = try fixture.openIsolated()
        // git prints an intent-to-add file as " A".
        #expect(try repository.status().porcelain == (try fixture.porcelain()))
    }

    @Test func honoursSkipWorktreeAndFileModeSettings() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        try fixture.populate()
        try fixture.git("update-index", "--skip-worktree", "README.md")
        try fixture.write("README.md", "edited but flagged\n")
        try fixture.git("update-index", "--assume-unchanged", "big.txt")
        try fixture.remove("big.txt")
        #expect(try fixture.openIsolated().status().porcelain == (try fixture.porcelain()))
        #expect(try fixture.openIsolated().status().isClean)

        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fixture.path + "/empty")
        #expect(try fixture.openIsolated().status().porcelain == [" M empty"])
        try fixture.git("config", "core.filemode", "false")
        #expect(try fixture.openIsolated().status().porcelain == (try fixture.porcelain()))
        #expect(try fixture.openIsolated().status().isClean)
    }

    @Test func bareRepositoriesHaveNoWorkingTree() throws {
        let origin = try Fixture()
        defer { origin.cleanUp() }
        try origin.populate()
        let bare = try Fixture(["clone", "-q", "--bare", origin.path, "."])
        defer { bare.cleanUp() }
        let repository = try bare.openIsolated()
        #expect(repository.workingDirectory == nil)
        #expect(try repository.log().count == 7)
        #expect(throws: GitError.bareRepository) { try repository.status() }
    }
}

@Suite struct DiffTests {
    /// Applies `patch` to a fresh checkout of `HEAD` and returns the resulting tree ID.
    private func treeAfterApplying(_ patch: String, to fixture: Fixture) throws -> String {
        let clone = try Fixture(["clone", "-q", fixture.path, "."])
        defer { clone.cleanUp() }
        try clone.git(["apply", "--index", "--whitespace=nowarn", "-"], input: patch)
        return try clone.git("write-tree")
    }

    @Test func workingTreePatchReproducesWorkingTree() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        try fixture.populate()
        try fixture.makeChanges()
        var big = try String(contentsOfFile: fixture.path + "/big.txt", encoding: .utf8).split(separator: "\n").map(
            String.init)
        big.removeSubrange(100..<110)
        big.insert(contentsOf: ["inserted one", "inserted two"], at: 250)
        big[3] = "rewritten"
        try fixture.write("big.txt", big.joined(separator: "\n"))

        let repository = try fixture.openIsolated()
        let diff = try repository.diff(.workingTree())
        let applied = try treeAfterApplying(diff.unifiedText, to: fixture)

        try fixture.git("add", "-A")
        #expect(applied == (try fixture.git("write-tree")))
    }

    @Test func numbersMatchGitNumstat() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        try fixture.populate()
        try fixture.makeChanges()
        let repository = try fixture.openIsolated()
        var options = DiffOptions()
        options.includeUntracked = false
        options.detectRenames = false

        func numstat(_ diff: Diff) -> [String] {
            diff.patches.map {
                $0.isBinary ? "-\t-\t\($0.change.path)" : "\($0.additions)\t\($0.deletions)\t\($0.change.path)"
            }
        }
        #expect(
            numstat(try repository.diff(.unstaged, options: options))
                == (try fixture.git("diff", "--numstat", "--no-renames").lines))
        #expect(
            numstat(try repository.diff(.staged, options: options))
                == (try fixture.git("diff", "--cached", "--numstat", "--no-renames").lines))
        #expect(
            numstat(try repository.diff(.workingTree(), options: options))
                == (try fixture.git("diff", "HEAD", "--numstat", "--no-renames").lines))

        let old = try repository.resolve("HEAD~5"), new = try repository.resolve("HEAD")
        #expect(
            numstat(try repository.diff(.between(old, new), options: options))
                == (try fixture.git("diff", "HEAD~5", "HEAD", "--numstat", "--no-renames").lines))
        #expect(
            numstat(try repository.diff(.commit(new), options: options))
                == (try fixture.git("show", "--numstat", "--no-renames", "--format=", "HEAD").lines))
        let root = try repository.resolve("HEAD~6")
        #expect(
            numstat(try repository.diff(.commit(root), options: options))
                == (try fixture.git("show", "--numstat", "--no-renames", "--format=", "HEAD~6").lines))
    }

    @Test func simplePatchTextEqualsGit() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        try fixture.populate()
        try fixture.write("README.md", "# Fixture\n\nRevision 6\nOne more line\n")
        try fixture.write("src/module1/file.swift", "let revision = 100")
        try fixture.remove("empty")
        let repository = try fixture.openIsolated()
        let expected = try fixture.git("diff", "--no-color", "--abbrev=7") + "\n"
        #expect(try repository.diff(.unstaged).unifiedText == expected)
    }

    @Test func detectsExactAndSimilarRenames() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        try fixture.populate()
        try FileManager.default.createDirectory(atPath: fixture.path + "/docs", withIntermediateDirectories: true)
        try fixture.git("mv", "README.md", "docs/README.md")
        try fixture.git("mv", "big.txt", "large.txt")
        var large = try String(contentsOfFile: fixture.path + "/large.txt", encoding: .utf8)
        large += "one more line after the rename\n"
        try fixture.write("large.txt", large)
        try fixture.git("add", "-A")

        let repository = try fixture.openIsolated()
        let changes = try repository.changes(.staged)
        let summary = changes.map { "\($0.kind.rawValue) \($0.oldPath ?? "-") \($0.path)" }
        #expect(summary == ["renamed README.md docs/README.md", "renamed big.txt large.txt"])
        #expect(changes[0].similarity == 100)
        #expect((changes[1].similarity ?? 0) > 90)

        let patch = try repository.patch(for: changes[1])
        #expect(patch.unifiedText.hasPrefix("diff --git a/big.txt b/large.txt\nsimilarity index"))
        #expect(patch.additions == 1)
        #expect(patch.deletions == 0)

        var options = DiffOptions()
        options.detectRenames = false
        #expect(try repository.changes(.staged, options: options).map(\.kind) == [.deleted, .deleted, .added, .added])
    }

    @Test func renamesAndSimilarityMatchGit() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        var generator = SeededGenerator(state: 7)
        func lines(_ count: Int, _ tag: String) -> [String] {
            (0..<count).map { "\(tag) line \($0) \(UInt32.random(in: 0...999_999, using: &generator))" }
        }
        var contents: [String: [String]] = [:]
        for index in 0..<40 {
            contents["src/module\(index % 5)/file\(index).swift"] = lines(20 + index * 3, "file\(index)")
        }
        // Names shared by several files cannot be paired by name alone.
        for index in 0..<6 { contents["pkg\(index)/index.js"] = lines(60, "shared") + lines(30, "pkg\(index)") }
        contents["crlf.txt"] = lines(50, "crlf").map { $0 + "\r" }
        contents["tiny.txt"] = ["x"]
        for (path, content) in contents { try fixture.write(path, content.joined(separator: "\n") + "\n") }
        try fixture.write("binary.dat", Data((0..<4000).map { UInt8(truncatingIfNeeded: $0 * 7) }))
        try fixture.write("empty-a", "")
        try fixture.commit("before")

        // Move everything, editing each file a different amount: from untouched to unrecognisable.
        for (number, (path, content)) in contents.sorted(by: { $0.key < $1.key }).enumerated() {
            var content = content
            let edits = content.count * (number % 11) / 10
            for line in content.indices.shuffled(using: &generator).prefix(edits) {
                content[line] = "rewritten \(line) \(number)"
            }
            let name = number % 3 == 0 ? "renamed-\(number).txt" : String(path.split(separator: "/").last ?? "")
            try fixture.remove(path)
            try fixture.write("moved/dir\(number % 4)/\(name)", content.joined(separator: "\n") + "\n")
        }
        var binary = Data((0..<4000).map { UInt8(truncatingIfNeeded: $0 * 7) })
        binary.replaceSubrange(100..<600, with: Data(repeating: 0xFF, count: 500))
        try fixture.remove("binary.dat")
        try fixture.write("moved/binary.dat", binary)
        try fixture.git("mv", "empty-a", "empty-b")
        try fixture.git("add", "-A")

        let repository = try fixture.openIsolated()
        func nameStatus(_ changes: [FileChange]) -> [String] {
            changes.map { change in
                switch change.kind {
                case .renamed:
                    "R\(String(format: "%03d", change.similarity ?? 0))\t\(change.oldPath ?? "")\t\(change.path)"
                case .added: "A\t\(change.path)"
                case .deleted: "D\t\(change.path)"
                default: "?\t\(change.path)"
                }
            }
        }
        let staged = nameStatus(try repository.changes(.staged))
        #expect(staged == (try fixture.git("diff", "--cached", "--name-status", "-M").lines))
        #expect(staged.count { $0.hasPrefix("R") } > 25)
        #expect(staged.contains { $0.hasPrefix("D") })

        for threshold in [20, 80] {
            var options = DiffOptions()
            options.renameSimilarityThreshold = threshold
            let expected = try fixture.git("diff", "--cached", "--name-status", "-M\(threshold)%").lines
            #expect(nameStatus(try repository.changes(.staged, options: options)) == expected, "threshold \(threshold)")
        }
        // Past the limit only identical files and files that kept their name are paired.
        var limited = DiffOptions()
        limited.renameLimit = 3
        let expected = try fixture.git("-c", "diff.renameLimit=3", "diff", "--cached", "--name-status", "-M").lines
        #expect(nameStatus(try repository.changes(.staged, options: limited)) == expected)
    }

    @Test func flagsBinaryFiles() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        try fixture.populate()
        try fixture.write("binary.dat", "abc\u{0}changed")
        let repository = try fixture.openIsolated()
        let patch = try #require(try repository.diff(.unstaged).patches.first)
        #expect(patch.isBinary)
        #expect(patch.hunks.isEmpty)
        #expect(patch.unifiedText.hasSuffix("Binary files a/binary.dat and b/binary.dat differ\n"))
    }

    @Test func diffsAgainstMergeBaseOfAnotherBranch() throws {
        // The "what did this branch change" view of a coding-agent app.
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        try fixture.populate()
        try fixture.git("checkout", "-q", "-b", "agent")
        try fixture.write("agent.txt", "committed by the agent\n")
        try fixture.commit("agent commit")
        try fixture.git("checkout", "-q", "main")
        try fixture.write("main-only.txt", "main moved on\n")
        try fixture.commit("main commit")
        try fixture.git("checkout", "-q", "agent")
        try fixture.write("README.md", "uncommitted edit\n")
        try fixture.write("scratch.txt", "untracked\n")

        let repository = try fixture.openIsolated()
        let base = try #require(
            try repository.mergeBase(try repository.resolve("main"), try repository.resolve("HEAD")))
        let changes = try repository.changes(.workingTree(base: base))
        #expect(
            changes.map { "\($0.kind.rawValue) \($0.path)" } == [
                "modified README.md", "added agent.txt", "untracked scratch.txt",
            ])
    }
}
