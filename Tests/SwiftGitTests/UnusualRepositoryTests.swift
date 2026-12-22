import Foundation
import Testing

@testable import SwiftGit

/// Repositories in unusual states, each built here in its smallest form and compared with git.
/// The script named is the one of git's own test suite that covers the same behaviour; nothing
/// of it is copied.
@Suite struct UnusualRepositoryTests {
    /// t5302: pack indexes of version 1, which git still reads.
    @Test func readsVersion1PackIndexes() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        try fixture.populate()
        try fixture.git("-c", "pack.indexVersion=1", "repack", "-a", "-d", "-q")
        let index = try #require(
            try FileManager.default.contentsOfDirectory(atPath: fixture.path + "/.git/objects/pack").first {
                $0.hasSuffix(".idx")
            })
        let header = try #require(FileManager.default.contents(atPath: fixture.path + "/.git/objects/pack/" + index))
        #expect(header.prefix(4) != Data([0xFF, 0x74, 0x4F, 0x63]), "git wrote a version 2 index")

        let repository = try fixture.openIsolated()
        for line in try fixture.git("cat-file", "--batch-all-objects", "--batch-check=%(objectname)").lines {
            let id = try #require(ObjectID(hex: line))
            let object = try repository.object(id)
            #expect(ObjectHasher.id(of: object.type, content: object.data, algorithm: .sha1) == id)
        }
        #expect(try repository.log().map(\.id.hex) == (try fixture.git("rev-list", "HEAD").lines))
    }

    /// t6431: of two common ancestors, the one that descends from the other is the merge base,
    /// even when every commit has the same date.
    @Test func mergeBaseIsTheBestCommonAncestorWhenDatesTie() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let date = ["GIT_AUTHOR_DATE": "1112354055 +0200", "GIT_COMMITTER_DATE": "1112354055 +0200"]
        func commit(_ name: String) throws {
            try fixture.write(name, name)
            try fixture.git(["add", name])
            try fixture.git(["commit", "-q", "-m", name], environment: date)
        }
        // The shape of t6431's history: A; B and C on A; D on B; E on C; F merges E into B;
        // G merges D into C; main merges F into G.
        try commit("A")
        try fixture.git("checkout", "-q", "-b", "side")
        try commit("B")
        try commit("D")
        try fixture.git("checkout", "-q", "main")
        try commit("C")
        try fixture.git("checkout", "-q", "-b", "e")
        try commit("E")
        try fixture.git("checkout", "-q", "-b", "f", "side~1")
        try fixture.git(["merge", "-q", "--no-edit", "e"], environment: date)
        try fixture.git("checkout", "-q", "main")
        try fixture.git(["merge", "-q", "--no-edit", "side"], environment: date)
        try fixture.git(["merge", "-q", "--no-edit", "f"], environment: date)

        let repository = try fixture.openIsolated()
        let head = try repository.resolve("main"), side = try repository.resolve("side")
        let bases = try fixture.git("merge-base", "--all", head.hex, side.hex).lines
        #expect(bases == [side.hex])
        #expect(try repository.mergeBase(head, side) == side)
    }

    /// t1006: braces in a name are part of it; only `@{` starts a suffix.
    @Test func resolvesNamesWithBraces() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        try fixture.populate()
        try fixture.git("tag", "foo{bar", "HEAD~2")
        let repository = try fixture.openIsolated()
        for expression in ["foo{bar", "foo{bar^{}", "foo{bar~1", "foo{bar^{tree}"] {
            #expect(try repository.resolve(expression).hex == (try fixture.git("rev-parse", expression)))
        }
    }

    /// t3000, t2400, t7400: a `.git` file that leads nowhere is an error, not a reason to open
    /// the repository around it; and a directory holding one is no nested repository.
    @Test func refusesBrokenGitFiles() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        try fixture.populate()
        try fixture.write("garbage/.git", "not a gitdir line\n")
        try fixture.write("garbage/file", "x\n")
        try fixture.write("dangling/.git", "gitdir: ../nowhere\n")
        try fixture.write("dangling/file", "x\n")

        for name in ["garbage", "dangling"] {
            #expect(throws: GitError.self) {
                try Repository(at: URL(fileURLWithPath: fixture.path + "/" + name), environment: .isolated)
            }
        }
        // From the enclosing repository they are plain directories.
        let status = try fixture.openIsolated().status().porcelain
        #expect(status == (try fixture.porcelain()))
        #expect(status.contains("?? garbage/file"))
    }

    /// t1510: `core.worktree` puts the working tree somewhere else than the git directory's parent.
    @Test func honoursCoreWorktree() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        try fixture.populate()
        let elsewhere = fixture.path + "-worktree"
        defer { try? FileManager.default.removeItem(atPath: elsewhere) }
        try FileManager.default.createDirectory(atPath: elsewhere, withIntermediateDirectories: true)
        try fixture.git("config", "core.worktree", elsewhere)
        try fixture.git("--work-tree", elsewhere, "checkout", "-q", "-f", "HEAD", "--", ".")
        try "changed\n".write(toFile: elsewhere + "/README.md", atomically: true, encoding: .utf8)

        let repository = try Repository(at: URL(fileURLWithPath: fixture.path + "/.git"), environment: .isolated)
        #expect(
            repository.workingDirectory?.resolvingSymlinksInPath().path
                == URL(fileURLWithPath: elsewhere).resolvingSymlinksInPath().path)
        #expect(try repository.status().porcelain == [" M README.md"])

        try fixture.git("config", "core.worktree", fixture.path + "-missing")
        #expect(throws: GitError.self) {
            try Repository(at: URL(fileURLWithPath: fixture.path + "/.git"), environment: .isolated)
        }
    }

    /// t3200: an empty branch file is broken. Resolving it fails, and status shows the branch
    /// as having no commits yet, as `git status` does.
    @Test func treatsBrokenBranchesLikeGit() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        try fixture.write("file", "x\n")
        try fixture.git("add", "file")
        try fixture.write(".git/refs/heads/main", "")

        let repository = try fixture.openIsolated()
        #expect(throws: GitError.self) { try repository.resolve("main") }
        #expect(try repository.head() == .branch(name: "main", tip: nil))
        #expect(try repository.status().porcelain == (try fixture.porcelain()))
        #expect(try repository.branches().isEmpty)
    }

    /// t0027: the `ident` attribute: `$Id: ... $` keywords are collapsed before comparing.
    @Test func collapsesIdentKeywords() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        try fixture.write(".gitattributes", "*.txt ident\n")
        let cases = [
            "$Id$", "$Id: abc $", "$Id: abc", "x $Id: a\nb$ y", "$Id:$", "x$Id: a $y $Id: b $", "$Id abc$",
            "$Id: a $Id: b $", "$Id: $Id$ x$",
        ]
        for (number, text) in cases.enumerated() { try fixture.write("\(number).txt", text + "\n") }
        try fixture.commit("keywords")
        // Expanded keywords on disk, as a checkout with `ident` would leave them.
        for (number, text) in cases.enumerated() {
            try fixture.write("\(number).txt", text.replacingOccurrences(of: "$Id$", with: "$Id: 1234 $") + "\n")
        }
        try fixture.write("changed.txt", "$Id: 0 $\nmore\n")

        // git's status calls any file whose size changed modified, a documented difference;
        // its diff compares content, as the library does.
        let repository = try fixture.openIsolated()
        let modified = try repository.status().entries.filter { $0.unstaged?.kind == .modified }.map(\.path)
        #expect(modified == (try fixture.git("diff", "--name-only").lines))
        #expect(modified == ["8.txt"])
        for (number, text) in cases.enumerated() {
            let bytes = Array((text + "\n").utf8)
            let stored = try fixture.git(["hash-object", "--path=\(number).txt", "--stdin"], input: text + "\n")
            let collapsed = WorkingTreeFilter.collapsingKeywords(bytes)
            #expect(ObjectHasher.id(of: .blob, content: collapsed, algorithm: .sha1).hex == stored, "\(text)")
        }
    }

    /// t2102: with `core.symlinks` off, a symlink is checked out as a file holding its target.
    @Test func readsSymlinksCheckedOutAsFiles() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        try fixture.populate()
        try fixture.git("config", "core.symlinks", "false")
        try fixture.remove("link")
        try fixture.write("link", "README.md")
        try fixture.git("update-index", "--refresh")

        let repository = try fixture.openIsolated()
        #expect(try repository.status().porcelain == (try fixture.porcelain()))
        try fixture.write("link", "big.txt")
        #expect(try repository.status().porcelain == (try fixture.porcelain()))
        let patch = try #require(try repository.diff(.unstaged).patches.first)
        #expect(patch.change.new?.mode == .symlink)
        #expect(patch.unifiedText.contains("+big.txt"))
    }

    /// t6438, t6041: `submodule.<name>.ignore` from `.gitmodules` or the configuration.
    @Test(arguments: ["all", "dirty", "untracked", "none"])
    func honoursSubmoduleIgnoreSettings(_ setting: String) throws {
        let module = try Fixture()
        defer { module.cleanUp() }
        try module.write("lib.swift", "let a = 1\n")
        try module.commit("one")
        try module.write("lib.swift", "let a = 2\n")
        try module.commit("two")

        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        try fixture.git("-c", "protocol.file.allow=always", "submodule", "add", "-q", module.path, "lib")
        try fixture.commit("submodule")
        try fixture.git("config", "-f", ".gitmodules", "submodule.lib.ignore", setting)
        try fixture.commit("ignore \(setting)")
        // A new commit checked out, an untracked file and an edit inside the submodule.
        try Fixture.run(["checkout", "-q", "HEAD~1"], in: fixture.path + "/lib")
        try fixture.write("lib/untracked", "x\n")

        let repository = try fixture.openIsolated()
        #expect(try repository.status().porcelain == (try fixture.porcelain()), "ignore = \(setting)")
        var options = DiffOptions()
        options.includeUntracked = false
        #expect(
            try repository.diff(.unstaged, options: options).numstat == (try fixture.git("diff", "--numstat").lines),
            "ignore = \(setting)")
        #expect(
            try repository.diff(.commit(try repository.resolve("HEAD~1"))).numstat
                == (try fixture.git("show", "--numstat", "--format=", "HEAD~1").lines),
            "ignore = \(setting)")
    }

    /// t5311: the first commit of a shallow clone is diffed as a root commit.
    @Test func diffsShallowBoundaryAsRootCommit() throws {
        let origin = try Fixture()
        defer { origin.cleanUp() }
        try origin.populate()
        let clone = try Fixture(["init", "-q"])
        defer { clone.cleanUp() }
        try clone.git("fetch", "-q", "--depth=2", "file://" + origin.path, "main:main")
        let boundary = try clone.git("rev-list", "main").lines.last ?? ""

        let repository = try clone.openIsolated()
        let changes = try repository.changes(.commit(try #require(ObjectID(hex: boundary))))
        #expect(
            changes.map(\.path).sorted()
                == (try clone.git("show", "--name-only", "--format=", boundary).lines.sorted()))
    }

    /// t1512: `index` lines name blobs by prefixes no other object shares.
    @Test func abbreviatesBlobIDsUniquely() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        try fixture.write("file", "one\n")
        try fixture.commit("one")
        try fixture.write("file", "two\n")
        let blob = try fixture.git("hash-object", "-w", "file")
        // A loose object whose name shares the blob's first nine digits: only the name matters
        // to abbreviation, so its content need not be valid.
        let twin = String(blob.prefix(9)) + String(repeating: blob.dropFirst(9).first == "0" ? "1" : "0", count: 31)
        try fixture.write(".git/objects/\(twin.prefix(2))/\(twin.dropFirst(2))", "")

        let repository = try fixture.openIsolated()
        let text = try repository.diff(.unstaged).unifiedText
        #expect(text.contains("..\(blob.prefix(10)) "), "\(text)")
        #expect(text.contains("..\(blob.prefix(10)) 100644") || text.contains("..\(blob.prefix(10))\n"))
    }

    /// t7519: a split index is reported as unsupported, not as a damaged one.
    @Test func reportsSplitIndexAsUnsupported() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        try fixture.populate()
        try fixture.git("update-index", "--split-index")
        try fixture.write("README.md", "changed\n")
        try fixture.git("add", "README.md")
        do {
            _ = try fixture.openIsolated().status()
        } catch let error as GitError {
            #expect(error == .unsupported("split index"))
        }
    }

    /// t7061, t3001: a byte order mark before the first rule, and a relative `core.excludesFile`,
    /// which git takes from where it runs: the working tree's root.
    @Test func readsIgnoreFilesLikeGit() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        try fixture.write(".gitignore", "\u{FEFF}ignored\r\n*.tmp\r\n")
        try fixture.write("excludes", "*.log\n")
        try fixture.git("config", "core.excludesFile", "excludes")
        for name in ["ignored/file", "a.tmp", "b.log", "kept.txt"] { try fixture.write(name, "x\n") }

        let status = try fixture.openIsolated().status().porcelain
        #expect(status == (try fixture.porcelain()))
        #expect(status.contains("?? kept.txt") && !status.contains("?? b.log") && !status.contains("?? ignored/file"))
    }

    /// t2201, t4041, t4060: a file whose place was taken by a repository with a commit checked
    /// out has become a submodule.
    @Test func fileReplacedByRepositoryIsATypeChange() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        try fixture.write("module", "a file for now\n")
        try fixture.write("other", "a file for now\n")
        try fixture.commit("files")
        for name in ["module", "other"] { try fixture.remove(name) }
        let nested = try Fixture()
        defer { nested.cleanUp() }
        try nested.write("inside", "x\n")
        try nested.commit("nested")
        try FileManager.default.copyItem(atPath: nested.path, toPath: fixture.path + "/module")
        // A repository without a commit is not a submodule: that leaves a deletion and untracked files.
        try Fixture.run(["init", "-q", "other"], in: fixture.path)
        try fixture.write("other/inside", "x\n")

        let repository = try fixture.openIsolated()
        #expect(try repository.status().porcelain == (try fixture.porcelain()))
        var options = DiffOptions()
        options.includeUntracked = false
        #expect(
            try repository.diff(.unstaged, options: options).numstat == (try fixture.git("diff", "--numstat").lines))
    }

    /// t4030: a binary file that became a symlink: the file is binary, the link's target is text.
    @Test func typeChangeKeepsTheTextSide() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        try fixture.write("file", "binary\u{0}content\n")
        try fixture.commit("binary")
        try fixture.remove("file")
        try FileManager.default.createSymbolicLink(atPath: fixture.path + "/file", withDestinationPath: "target")
        try fixture.commit("symlink")

        let repository = try fixture.openIsolated()
        let diff = try repository.diff(.commit(try repository.resolve("HEAD")))
        #expect(diff.unifiedText == (try fixture.git("show", "--format=", "HEAD")) + "\n")
        #expect(diff.patches.map(\.isBinary) == [true])
    }

    /// t2402: a `.git` directory whose `HEAD` git cannot use is no repository: git looks further
    /// up, and so does the library.
    @Test func skipsGitDirectoriesWithUnusableHead() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        try fixture.populate()
        try fixture.write("broken/.git/HEAD", "ref: .broken\n")
        try FileManager.default.createDirectory(
            atPath: fixture.path + "/broken/.git/objects", withIntermediateDirectories: true)

        let repository = try Repository(at: URL(fileURLWithPath: fixture.path + "/broken"), environment: .isolated)
        let root = try fixture.git("rev-parse", "--show-toplevel")
        #expect(
            repository.workingDirectory?.resolvingSymlinksInPath().path
                == URL(fileURLWithPath: root).resolvingSymlinksInPath().path)
    }

    /// t3001: a `.gitignore` left out of the working tree by skip-worktree still applies.
    @Test func readsSkipWorktreeIgnoreFilesFromTheIndex() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        try fixture.write(".gitignore", "*.1\n")
        try fixture.write("sub/.gitignore", "*.2\n")
        try fixture.commit("rules")
        try fixture.git("update-index", "--skip-worktree", ".gitignore", "sub/.gitignore")
        try fixture.remove(".gitignore")
        try fixture.remove("sub/.gitignore")
        for name in ["a.1", "a.2", "sub/b.1", "sub/b.2", "sub/b.3"] { try fixture.write(name, "x\n") }

        let status = try fixture.openIsolated().status().porcelain
        #expect(status == (try fixture.porcelain()))
        #expect(status == ["?? a.2", "?? sub/b.3"])
    }

    /// t3050: a directory with a `.git` of its own whose files this repository tracks is an
    /// ordinary directory to git, with modified and untracked files in it.
    @Test func directoryWithTrackedFilesIsNoNestedRepository() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        try fixture.write("sub/tracked", "a\n")
        try fixture.commit("tracked")
        try Fixture.run(["init", "-q"], in: fixture.path + "/sub")
        try fixture.write("sub/tracked", "b\n")
        try fixture.write("sub/new", "c\n")

        let status = try fixture.openIsolated().status().porcelain
        #expect(status == (try fixture.porcelain()))
        #expect(status == [" M sub/tracked", "?? sub/new"])
    }

    /// t7400: a file where a submodule was is a change of type.
    @Test func submoduleReplacedByFileIsATypeChange() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        try fixture.populate()
        let commit = try fixture.git("rev-parse", "HEAD")
        try fixture.git("update-index", "--add", "--cacheinfo", "160000,\(commit),module")
        try fixture.git("commit", "-q", "-m", "submodule")
        try fixture.write("module", "now a file\n")

        let repository = try fixture.openIsolated()
        #expect(try repository.status().porcelain == (try fixture.porcelain()))
        #expect(try repository.status().entries.first { $0.path == "module" }?.unstaged?.kind == .typeChanged)
    }

    /// t5303: a packed object whose data is damaged is read from a loose copy, as git does.
    @Test func readsAroundADamagedPackedObject() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let content = (1...200).map { "line \($0) of a blob that will be damaged in its pack" }.joined(separator: "\n")
        try fixture.write("victim", content)
        try fixture.commit("victim")
        let id = try fixture.git("rev-parse", "HEAD:victim")
        let loose = fixture.path + "/.git/objects/\(id.prefix(2))/\(id.dropFirst(2))"
        let copy = try Data(contentsOf: URL(fileURLWithPath: loose))
        try fixture.git("repack", "-a", "-d", "-q")

        // Damage the middle of the blob's compressed data, then put the loose copy back.
        let pack = try #require(
            try FileManager.default.contentsOfDirectory(atPath: fixture.path + "/.git/objects/pack").first {
                $0.hasSuffix(".pack")
            })
        let entry = try #require(
            try fixture.git("verify-pack", "-v", fixture.path + "/.git/objects/pack/" + pack).lines.first {
                $0.hasPrefix(id)
            })
        let fields = entry.split(separator: " ", omittingEmptySubsequences: true)
        let offset = try #require(Int(fields[4])), size = try #require(Int(fields[3]))
        let packPath = fixture.path + "/.git/objects/pack/" + pack
        var bytes = try Data(contentsOf: URL(fileURLWithPath: packPath))
        bytes[offset + size / 2] ^= 0xFF
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: packPath)
        try bytes.write(to: URL(fileURLWithPath: packPath))
        #expect(throws: GitError.self) { _ = try fixture.openIsolated().blob(try #require(ObjectID(hex: id))) }

        try FileManager.default.createDirectory(
            atPath: (loose as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try copy.write(to: URL(fileURLWithPath: loose))
        #expect(try fixture.openIsolated().blob(try #require(ObjectID(hex: id))) == Array(content.utf8))
        #expect(try fixture.git("cat-file", "blob", id) == content)
    }

    /// t5303: a delta whose base is damaged in the pack is rebuilt from a loose copy of the base.
    @Test func rebuildsDeltasFromACopyOfADamagedBase() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        var lines = (1...300).map { "line \($0) of a file stored as a delta against another version" }
        try fixture.write("file", lines.joined(separator: "\n"))
        try fixture.commit("one")
        lines[150] = "changed"
        try fixture.write("file", lines.joined(separator: "\n"))
        try fixture.commit("two")
        let loose = try fixture.git("rev-list", "--objects", "--all").lines.compactMap { line -> (String, Data)? in
            let id = String(line.prefix(40))
            let path = fixture.path + "/.git/objects/\(id.prefix(2))/\(id.dropFirst(2))"
            return (try? Data(contentsOf: URL(fileURLWithPath: path))).map { (id, $0) }
        }
        try fixture.git("repack", "-a", "-d", "-q", "-f")
        let packPath = try #require(
            try FileManager.default.contentsOfDirectory(atPath: fixture.path + "/.git/objects/pack").first {
                $0.hasSuffix(".pack")
            }.map { fixture.path + "/.git/objects/pack/" + $0 })
        // A delta and its base: `<id> blob <size> <packed size> <offset> <depth> <base id>`.
        let delta = try #require(
            try fixture.git("verify-pack", "-v", packPath).lines.map { $0.split(separator: " ") }.first {
                $0.count == 7 && $0[1] == "blob"
            })
        let baseID = String(delta[6])
        let base = try #require(
            try fixture.git("verify-pack", "-v", packPath).lines.map { $0.split(separator: " ") }.first {
                $0.first.map(String.init) == baseID
            })
        let offset = try #require(Int(base[4])), size = try #require(Int(base[3]))
        var bytes = try Data(contentsOf: URL(fileURLWithPath: packPath))
        bytes[offset + size - 2] ^= 0xFF
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: packPath)
        try bytes.write(to: URL(fileURLWithPath: packPath))
        let deltaID = try #require(ObjectID(hex: String(delta[0])))
        #expect(throws: GitError.self) { _ = try fixture.openIsolated().blob(deltaID) }

        let copy = try #require(loose.first { $0.0 == baseID })
        let location = fixture.path + "/.git/objects/\(baseID.prefix(2))/\(baseID.dropFirst(2))"
        try FileManager.default.createDirectory(
            atPath: (location as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try copy.1.write(to: URL(fileURLWithPath: location))
        let blob = try fixture.openIsolated().blob(deltaID)
        #expect(String(decoding: blob, as: UTF8.self) == (try fixture.git("cat-file", "blob", deltaID.hex)))
    }

    /// t7406, t3200: under `core.ignoreCase`, names that differ only in case.
    @Test func matchesGitOnNamesThatDifferInCase() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        guard try fixture.git("config", "core.ignorecase") == "true" else { return }
        // `a` exists only in the index: on this volume it cannot sit next to `A`.
        try fixture.write("A/x", "x\n")
        try fixture.write("B", "file\n")
        try fixture.git("add", "-A")
        let target = try fixture.git(["hash-object", "-w", "--stdin"], input: "target")
        try fixture.git("update-index", "--add", "--cacheinfo", "120000,\(target),a")
        try fixture.git("commit", "-q", "-m", "names")
        try fixture.remove("B")
        let nested = try Fixture()
        defer { nested.cleanUp() }
        try nested.write("inside", "x\n")
        try nested.commit("nested")
        try FileManager.default.copyItem(atPath: nested.path, toPath: fixture.path + "/b")

        #expect(try fixture.openIsolated().status().porcelain == (try fixture.porcelain()))
    }
}
