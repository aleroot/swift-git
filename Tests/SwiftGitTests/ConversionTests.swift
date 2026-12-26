import CryptoKit
import Foundation
import Testing

@testable import SwiftGit

extension Diff {
    /// The diff in `git diff --numstat` notation.
    var numstat: [String] {
        patches.map { $0.isBinary ? "-\t-\t\($0.change.path)" : "\($0.additions)\t\($0.deletions)\t\($0.change.path)" }
    }
}

extension Fixture {
    /// Status and unstaged line counts of the library, taken *before* git is
    /// asked: `git status` refreshes the index and would hide stale stat data.
    func compareWithGit(_ comment: Comment? = nil, sourceLocation: SourceLocation = #_sourceLocation) throws {
        let repository = try openIsolated()
        var options = DiffOptions()
        options.detectRenames = false
        let status = try repository.status(options: options).porcelain
        options.includeUntracked = false
        let numstat = try repository.diff(.unstaged, options: options).numstat
        let expectedNumstat = try git("diff", "--numstat", "--no-renames").lines
        // git calls a file modified as soon as its size differs from the one in
        // the index, without looking at it, while `git diff` then shows nothing.
        // The library reports what `git diff` and `git add` would see.
        let changed = Set(expectedNumstat.compactMap { $0.split(separator: "\t").last.map(String.init) })
        let expectedStatus = try porcelain().filter {
            !$0.hasPrefix(" M ") || changed.contains(String($0.dropFirst(3)))
        }
        #expect(status == expectedStatus, comment, sourceLocation: sourceLocation)
        #expect(numstat == expectedNumstat, comment, sourceLocation: sourceLocation)
    }
}

/// Working tree files are compared in the form git stores them in.
@Suite struct ConversionTests {
    @Test func identChangesInvalidateCachedBlobIDs() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        try fixture.write("a.txt", "$Id$\n")
        try fixture.commit("keyword")
        try fixture.write("a.txt", "$Id: expanded $\n")
        let repository = try fixture.openIsolated()
        let status = try #require(FileSystem.status(of: fixture.path + "/a.txt"))
        let filter = try #require(repository.contentLoader().workingTree?.filter)
        let signature = StatCache.Signature(status, conversion: filter.conversion(for: "a.txt"), indexed: nil)
        let version = try #require(repository.changes(.unstaged).first?.new?.id)
        repository.statCache.insert(version, for: "a.txt", signature: signature, readAt: StatCache.now() + 5)
        #expect(repository.statCache.id(of: "a.txt", signature: signature) == version)
        try fixture.write(".git/info/attributes", "*.txt ident\n")
        #expect(try repository.changes(.unstaged).isEmpty)
    }

    @Test func autocrlfIgnoresLineEndingsOnly() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        try fixture.git("config", "core.autocrlf", "true")
        try fixture.write("a.txt", "one\ntwo\n")
        try fixture.write("data.bin", "bin\r\n\u{0}ary\r\n")
        try fixture.commit("lf")

        // Same text with Windows line endings: not a change.
        try fixture.write("a.txt", "one\r\ntwo\r\n")
        try fixture.compareWithGit("converted")
        #expect(try fixture.openIsolated().status().isClean)

        try fixture.write("a.txt", "one\r\ntwo\r\nthree\r\n")
        // Binary content is never converted, so removing its CR is a change.
        try fixture.write("data.bin", "bin\n\u{0}ary\r\n")
        try fixture.compareWithGit("edited")
        #expect(try fixture.openIsolated().diff(.unstaged).numstat == ["1\t0\ta.txt", "-\t-\tdata.bin"])
    }

    @Test func autocrlfLeavesFilesCommittedWithCRLFAlone() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        try fixture.write("dos.txt", "one\r\ntwo\r\n")
        try fixture.commit("crlf")
        try fixture.git("config", "core.autocrlf", "input")

        try fixture.write("dos.txt", "one\r\ntwo\r\n")
        try fixture.compareWithGit("touched")
        #expect(try fixture.openIsolated().status().isClean)
        try fixture.write("dos.txt", "one\r\ntwo\r\nthree\r\n")
        try fixture.compareWithGit("edited")
        try fixture.write("dos.txt", "one\ntwo\n")
        try fixture.compareWithGit("converted by hand")
    }

    @Test func honoursTextAndEolAttributes() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        try fixture.write(
            ".gitattributes",
            """
            # comment
            *.txt text
            *.sh eol=lf
            *.bat text eol=crlf
            *.auto text=auto
            *.raw -text
            legacy.* crlf
            /docs/*.md text
            docs/keep.md !text

            """)
        try fixture.write("docs/.gitattributes", "*.rst text\nplain.rst -text\n")
        try fixture.write(".git/info/attributes", "override.txt -text\n")
        let names = [
            "a.txt", "run.sh", "run.bat", "guess.auto", "binary.auto", "data.raw", "legacy.c", "override.txt",
            "docs/a.md", "docs/keep.md", "docs/sub/a.md", "docs/a.rst", "docs/plain.rst", "other.md",
        ]
        for name in names { try fixture.write(name, "one\ntwo\n") }
        try fixture.write("binary.auto", "one\n\u{0}two\n")
        try fixture.commit("lf everywhere")

        for name in names { try fixture.write(name, "one\r\ntwo\r\n") }
        try fixture.write("binary.auto", "one\r\n\u{0}two\r\n")
        try fixture.compareWithGit("converted")

        for name in names { try fixture.write(name, "one\r\ntwo\r\nthree\r\n") }
        try fixture.compareWithGit("edited")
        // A lone CR is content, not a line ending.
        for name in names { try fixture.write(name, "one\rtwo\r\n") }
        try fixture.compareWithGit("lone carriage returns")
    }

    @Test func hashesLargeFilesInPieces() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        try fixture.git("config", "core.autocrlf", "true")
        // Five-byte lines put a CRLF pair across the boundary between two pieces.
        let lines = 120_000
        try fixture.write("big.txt", String(repeating: "abc\n", count: lines))
        try fixture.write("other.txt", String(repeating: "abc\n", count: lines))
        try fixture.commit("big")

        try fixture.write("big.txt", String(repeating: "abc\r\n", count: lines))
        try fixture.write("other.txt", String(repeating: "abc\r\n", count: lines - 1) + "xyz\r\n")
        try fixture.write("untracked.txt", String(repeating: "abc\r\n", count: lines))
        let repository = try fixture.openIsolated()
        #expect(try repository.status().porcelain == [" M other.txt", "?? untracked.txt"])
        try fixture.compareWithGit()

        // Files above the size limit are identified without a line-level diff.
        var options = DiffOptions()
        options.maximumFileSize = 4096
        let patches = try repository.diff(.unstaged, options: options).patches
        #expect(patches.map(\.isBinary) == [true, true])
        #expect(patches.map(\.hunks.count) == [0, 0])
        #expect(patches[0].change.new?.id?.hex == (try fixture.git("hash-object", "other.txt")))
        #expect(patches[1].change.new?.id?.hex == (try fixture.git("hash-object", "untracked.txt")))
        #expect(try repository.diff(.unstaged).numstat == ["1\t1\tother.txt", "\(lines)\t0\tuntracked.txt"])
    }

    @Test func comparesLFSFilesByPointer() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        func pointer(_ content: Data) -> String {
            let digest = SHA256.hash(data: content).map { String(format: "%02x", $0) }.joined()
            return "version https://git-lfs.github.com/spec/v1\noid sha256:\(digest)\nsize \(content.count)\n"
        }
        let original = Data((0..<300_000).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        // Without git-lfs installed git stores the file as written, which is how the pointer gets committed.
        try fixture.write(".gitattributes", "*.bin filter=lfs diff=lfs merge=lfs -text\n")
        try fixture.write("asset.bin", pointer(original))
        try fixture.write("empty.bin", "")
        try fixture.commit("pointer")

        // The checked-out content the pointer stands for is not a change.
        try fixture.write("asset.bin", original)
        let repository = try fixture.openIsolated()
        #expect(try repository.status().isClean)
        try fixture.write("asset.bin", pointer(original))
        #expect(try repository.status().isClean)

        var edited = original
        edited.append(1)
        try fixture.write("asset.bin", edited)
        try fixture.write("empty.bin", "no longer empty")
        #expect(try repository.status().porcelain == [" M asset.bin", " M empty.bin"])
        let patch = try #require(try repository.diff(.unstaged).patches.first)
        #expect(patch.change.new?.id?.hex == (try fixture.git(["hash-object", "--stdin"], input: pointer(edited))))
        #expect(patch.unifiedText.contains("-size 300000\n"))
        #expect(patch.unifiedText.hasSuffix("+size 300001\n"))
    }

    @Test func honoursBinaryAndDiffAttributes() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        try fixture.write(".gitattributes", "*.dat binary\n*.lock -diff\nforced.bin diff\n")
        try fixture.write("table.dat", "plain\ntext\n")
        try fixture.write("deps.lock", "plain\ntext\n")
        try fixture.write("forced.bin", "has\u{0}nul\n")
        try fixture.commit("attributes")
        try fixture.write("table.dat", "plain\ntext\nmore\n")
        try fixture.write("deps.lock", "plain\ntext\nmore\n")
        try fixture.write("forced.bin", "has\u{0}nul\nmore\n")

        let repository = try fixture.openIsolated()
        let diff = try repository.diff(.unstaged)
        #expect(diff.numstat == (try fixture.git("diff", "--numstat").lines))
        #expect(diff.patches.map(\.isBinary) == [true, false, true])
        // Committed changes are shown by the same rules.
        try fixture.commit("more")
        let committed = try repository.diff(.commit(try repository.resolve("HEAD")))
        #expect(committed.numstat == (try fixture.git("show", "--numstat", "--format=", "HEAD").lines))
    }

    /// A diff driver declared binary in the configuration, and symlinks, which git always
    /// compares as text whatever their attributes say. Found by CorpusTests (git's t4011).
    @Test func honoursBinaryDiffDriversButNotOnSymlinks() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        try fixture.write(".gitattributes", "*.bin diff=bin\n*.nod -diff\n*.raw binary\n")
        try fixture.git("config", "diff.bin.binary", "true")
        try fixture.write("data.bin", "plain\n")
        for name in ["link.bin", "link.nod", "link.raw"] {
            try FileManager.default.createSymbolicLink(atPath: "\(fixture.path)/\(name)", withDestinationPath: "one")
        }
        try fixture.commit("drivers")
        try fixture.write("data.bin", "plain\nmore\n")
        for name in ["link.bin", "link.nod", "link.raw"] {
            try fixture.remove(name)
            try FileManager.default.createSymbolicLink(atPath: "\(fixture.path)/\(name)", withDestinationPath: "two")
        }

        let diff = try fixture.openIsolated().diff(.unstaged)
        #expect(diff.numstat == (try fixture.git("diff", "--numstat").lines))
        #expect(diff.patches.map(\.isBinary) == [true, false, false, false])
    }

    /// Names git quotes in patches, and names it ends with a tab. Found by CorpusTests (git's t4016).
    @Test func quotesPathsInPatchesLikeGit() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let names = ["a b", "t\tx", "n\nx", "q\"x", "b\\x", "ü x", "d\u{7F}x", "e\u{1}x", "r\rx", "plain"]
        for name in names { try fixture.write(name, "one\n") }
        try fixture.write("bin x", "\u{0}one")
        try fixture.commit("names")
        for name in names { try fixture.write(name, "two\n") }
        try fixture.write("bin x", "\u{0}two")
        try fixture.git("mv", "plain", "q \"moved\"")

        let repository = try fixture.openIsolated()
        let unstaged = try repository.diff(.unstaged).unifiedText
        let expected = try fixture.git("-c", "core.quotePath=false", "diff", "--no-renames") + "\n"
        #expect(Self.withoutIndexLines(unstaged) == Self.withoutIndexLines(expected))
        let staged = try repository.diff(.staged).unifiedText
        #expect(staged == (try fixture.git("-c", "core.quotePath=false", "diff", "--cached", "-M")) + "\n")
    }

    /// The library does not hash working tree files to write `index` lines for them.
    private static func withoutIndexLines(_ text: String) -> [Substring] {
        text.split(separator: "\n").filter { !$0.hasPrefix("index ") }
    }
}

@Suite struct ObjectHeaderTests {
    @Test func headersMatchGitWithoutReadingContent() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        try fixture.populate()
        let listing = try fixture.git("cat-file", "--batch-all-objects", "--batch-check").lines

        func check() throws {
            let repository = try fixture.openIsolated()
            for line in listing {
                let fields = line.split(separator: " ")
                let id = try #require(ObjectID(hex: String(fields[0])))
                let header = try #require(try repository.objects.header(id))
                #expect(header.type.rawValue == fields[1], "\(line)")
                #expect(header.size == Int(fields[2]), "\(line)")
            }
            let missing = try #require(ObjectID(hex: String(repeating: "ab", count: 20)))
            #expect(try repository.objects.header(missing) == nil)
        }
        try check()
        try fixture.git("repack", "-adfq", "--depth=50", "--window=50")
        try fixture.git("prune-packed")
        try check()
    }

    @Test func inflatesOnlyTheRequestedPrefix() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        // 2 MB of incompressible content: its header must be readable from the first bytes of the file.
        var generator = SystemRandomNumberGenerator()
        try fixture.write("random.bin", Data((0..<(2 << 20)).map { _ in UInt8.random(in: 0...255, using: &generator) }))
        let id = try #require(ObjectID(hex: try fixture.git("hash-object", "-w", "random.bin")))
        let store = LooseObjectStore(directory: fixture.path + "/.git/objects", algorithm: .sha1)
        #expect(try store.header(id) == ObjectHeader(type: .blob, size: 2 << 20))
        #expect(try store.read(id)?.data.count == 2 << 20)
    }

    @Test func readsHighlyCompressibleObjects() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        // Compressed several hundred times over: the decoder hands this out in many small steps.
        for (name, content) in [
            ("zeros", Data(count: 3 << 20)), ("lines", Data(String(repeating: "abc\n", count: 200_000).utf8)),
        ] {
            try fixture.write(name, content)
            let id = try #require(ObjectID(hex: try fixture.git("hash-object", "-w", name)))
            let object = try fixture.openIsolated().object(id)
            #expect(object.data.count == content.count)
            #expect(ObjectHasher.id(of: .blob, content: object.data, algorithm: .sha1) == id)
        }
    }
}
