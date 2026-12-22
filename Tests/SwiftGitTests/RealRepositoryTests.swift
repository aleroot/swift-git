import Foundation
import Testing

@testable import SwiftGit

/// Cross-checks the library against git on existing repositories.
///
/// Opt in with `SWIFTGIT_REAL_REPOS=/path/one:/path/two swift test`. Nothing is
/// written to those repositories.
@Suite struct RealRepositoryTests {
    static let paths = (ProcessInfo.processInfo.environment["SWIFTGIT_REAL_REPOS"] ?? "").split(separator: ":").map(
        String.init)

    private func git(_ path: String, _ arguments: String...) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["git", "-c", "core.quotePath=false"] + arguments
        process.currentDirectoryURL = URL(fileURLWithPath: path)
        // Keeps `git status` from refreshing the index of a repository that is not ours to touch.
        process.environment = ProcessInfo.processInfo.environment.merging(["GIT_OPTIONAL_LOCKS": "0"]) { _, new in new }
        let output = Pipe()
        process.standardOutput = output
        process.standardError = Pipe()
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }

    @Test(.enabled(if: !paths.isEmpty), arguments: paths)
    func everyObjectIsReadable(path: String) throws {
        let repository = try Repository(at: URL(fileURLWithPath: path))
        let listing = try git(path, "cat-file", "--batch-all-objects", "--batch-check").lines
        #expect(!listing.isEmpty)
        var mismatches = 0
        for line in listing {
            let fields = line.split(separator: " ")
            let id = try #require(ObjectID(hex: String(fields[0])))
            let object = try repository.object(id)
            if object.type.rawValue != fields[1]
                || ObjectHasher.id(of: object.type, content: object.data, algorithm: repository.objectFormat) != id
            {
                mismatches += 1
            }
        }
        #expect(mismatches == 0, "\(mismatches) of \(listing.count) objects differ")
    }

    @Test(.enabled(if: !paths.isEmpty), arguments: paths)
    func historyAndStateMatchGit(path: String) throws {
        let repository = try Repository(at: URL(fileURLWithPath: path))
        #expect(try repository.log().map(\.id.hex).sorted() == (try git(path, "rev-list", "HEAD").lines.sorted()))
        #expect(
            try repository.branches().map { "\($0.referenceName) \($0.tip)" }
                == (try git(path, "for-each-ref", "--format=%(refname) %(objectname)", "refs/heads", "refs/remotes")
                    .lines.filter { !$0.hasSuffix("/HEAD") && !$0.contains("/HEAD ") }))
        #expect(
            try repository.status().porcelain
                == (try git(path, "status", "--porcelain=v1", "--untracked-files=all").split(separator: "\n").map(
                    String.init
                ).sorted()))
    }

    /// On a rewrite of hundreds of lines the shortest diff is not searched for to the end: the
    /// counts may then exceed those of `git diff --minimal`, by as many additions as deletions.
    private func isLongerDiffOfLargeRewrite(_ actual: String, than expected: String) -> Bool {
        let actual = actual.split(separator: "\t", maxSplits: 2),
            expected = expected.split(separator: "\t", maxSplits: 2)
        guard actual.count == 3, expected.count == 3, actual[2] == expected[2],
            let additions = Int(actual[0]), let deletions = Int(actual[1]),
            let fewestAdditions = Int(expected[0]), let fewestDeletions = Int(expected[1])
        else { return false }
        let fewest = fewestAdditions + fewestDeletions, excess = additions + deletions - fewest
        return fewest > 256 && excess > 0 && excess * 10 <= fewest
            && additions - deletions == fewestAdditions - fewestDeletions
    }

    @Test(.enabled(if: !paths.isEmpty), arguments: paths)
    func commitDiffsMatchGit(path: String) throws {
        let repository = try Repository(at: URL(fileURLWithPath: path))
        var options = DiffOptions()
        options.detectRenames = false
        var compared = 0
        let commits = try repository.log(limit: 200)
        for commit in commits where commit.parentIDs.count == 1 {
            let expected = try git(
                path, "diff", "--numstat", "--no-renames", "--minimal", commit.parentIDs[0].hex, commit.id.hex
            ).lines
            let actual = try repository.diff(.commit(commit.id), options: options).patches.map {
                $0.isBinary ? "-\t-\t\($0.change.path)" : "\($0.additions)\t\($0.deletions)\t\($0.change.path)"
            }
            #expect(actual.count == expected.count, "commit \(commit.id)")
            for (actual, expected) in zip(actual, expected) where actual != expected {
                #expect(
                    isLongerDiffOfLargeRewrite(actual, than: expected), "commit \(commit.id): \(actual), \(expected)")
            }

            let renames = try repository.changes(.commit(commit.id)).filter { $0.kind == .renamed }
                .map { "R\(String(format: "%03d", $0.similarity ?? 0))\t\($0.oldPath ?? "")\t\($0.path)" }
            let expectedRenames = try git(path, "diff", "--name-status", "-M", commit.parentIDs[0].hex, commit.id.hex)
                .lines.filter { $0.hasPrefix("R") }
            #expect(renames == expectedRenames, "renames of commit \(commit.id)")
            compared += 1
        }
        // A shallow clone may have nothing but a root commit.
        #expect(compared > 0 || commits.count <= 1)
    }

    /// A comparison across a long stretch of history: thousands of files, hundreds of renames.
    @Test(.enabled(if: !paths.isEmpty), arguments: paths)
    func changesAcrossHistoryMatchGit(path: String) throws {
        let repository = try Repository(at: URL(fileURLWithPath: path))
        let depth = min(
            5000, (Int(try git(path, "rev-list", "--count", "--first-parent", "HEAD").lines.first ?? "") ?? 1) - 1)
        guard depth > 0 else { return }
        let old = try repository.resolve("HEAD~\(depth)"), new = try repository.resolve("HEAD")

        let changes = try repository.changes(.between(old, new)).map { change in
            switch change.kind {
            case .renamed: "R\(String(format: "%03d", change.similarity ?? 0))\t\(change.oldPath ?? "")\t\(change.path)"
            case .added: "A\t\(change.path)"
            case .deleted: "D\t\(change.path)"
            case .typeChanged: "T\t\(change.path)"
            default: "M\t\(change.path)"
            }
        }
        let expected = try git(path, "diff", "--name-status", "-M", old.hex, new.hex).lines
        #expect(changes.sorted() == expected.sorted())
        #expect(changes.contains { $0.hasPrefix("R") } == expected.contains { $0.hasPrefix("R") })
    }

    /// The history of single paths, simplified the way `git log -- <path>` simplifies it.
    @Test(.enabled(if: !paths.isEmpty), arguments: paths)
    func pathHistoryMatchesGit(path: String) throws {
        let repository = try Repository(at: URL(fileURLWithPath: path))
        let files = try git(path, "ls-tree", "-r", "--name-only", "HEAD").lines
        guard !files.isEmpty else { return }
        // A spread of files, and the directories of some of them.
        var subjects = stride(from: 0, to: files.count, by: max(1, files.count / 12)).map { files[$0] }
        subjects += subjects.compactMap { file in file.lastIndex(of: "/").map { String(file[..<$0]) } }.prefix(4)
        for subject in subjects {
            let expected = try git(path, "log", "--format=%H", "--", subject).lines
            let actual = try repository.log(path: subject).map(\.id.hex)
            #expect(actual == expected, "history of \(subject): \(actual.count) commits, git lists \(expected.count)")
        }
    }

    /// How pairs of commits relate, from neighbours to ones thousands of commits apart.
    @Test(.enabled(if: !paths.isEmpty), arguments: paths)
    func mergeBasesAndCountsMatchGit(path: String) throws {
        let repository = try Repository(at: URL(fileURLWithPath: path))
        let depth = (Int(try git(path, "rev-list", "--count", "--first-parent", "HEAD").lines.first ?? "") ?? 1) - 1
        guard depth > 2 else { return }
        var revisions = ["HEAD"]
        for distance in [1, 7, 50, 333, 2000, 5000, 20000] where distance <= depth {
            revisions.append("HEAD~\(distance)")
        }
        // Side branches too: the second parents of a few merges.
        revisions += try git(path, "rev-list", "--merges", "-n", "400", "HEAD").lines.enumerated()
            .filter { $0.offset % 80 == 0 }.map { "\($0.element)^2" }

        for (position, first) in revisions.enumerated() {
            for second in revisions[(position + 1)...] {
                let local = try repository.resolve(first), upstream = try repository.resolve(second)
                let counts = try repository.aheadBehind(local: local, upstream: upstream)
                let expected = try git(path, "rev-list", "--left-right", "--count", "\(local.hex)...\(upstream.hex)")
                #expect("\(counts.ahead)\t\(counts.behind)" == expected.lines.first, "\(first)...\(second)")

                // git prints one of the best common ancestors; any of them is a correct answer.
                let bases = try git(path, "merge-base", "--all", local.hex, upstream.hex).lines
                let base = try repository.mergeBase(local, upstream)
                #expect(base.map { bases.contains($0.hex) } ?? bases.isEmpty, "merge base of \(first) and \(second)")
            }
        }
    }
}
