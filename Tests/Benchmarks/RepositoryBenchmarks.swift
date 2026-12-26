// The operations a change viewer runs, each measured against the `git` command that answers the
// same question.
//
// git's time is the whole process, from spawn to exit, as an application that shells out pays
// it; the `git version` row shows how much of that is process start. The library is timed twice:
// on a `Repository` that was just opened, which has nothing cached and so does all the work git
// does, and on one that has answered the question before, which is what an application that
// keeps its repository open sees on every refresh.
//
//     RUN_BENCHMARKS=1 SWIFTGIT_BENCH_REPO=/path/to/repository swift test -c release --filter Benchmarks

import Foundation
import SwiftGit
import Testing

@Suite(.serialized, .enabled(if: Benchmark.isEnabled && Benchmark.repository != nil))
struct RepositoryBenchmarks {
    let path: String
    let repository: Repository

    init() throws {
        path = Benchmark.repository ?? ""
        repository = try Repository(at: URL(fileURLWithPath: path))
    }

    /// The commit `distance` first parents before `HEAD`, when history is that deep.
    private func ancestor(_ distance: Int) -> ObjectID? {
        try? repository.resolve("HEAD~\(distance)")
    }

    private func measure(
        _ label: String, git arguments: [String], iterations: Int = 15, _ body: (Repository) throws -> Void
    ) throws {
        let warmup = iterations >= 10 ? 2 : 1
        let git = Benchmark.git(arguments, in: path, iterations: iterations, warmup: warmup)
        let first = try Benchmark.median(iterations: iterations, warmup: warmup) {
            try body(try Repository(at: URL(fileURLWithPath: path)))
        }
        let repeated = try Benchmark.median(iterations: iterations, warmup: warmup) { try body(repository) }
        Benchmark.report(label, git: git, first: first, repeated: repeated)
    }

    @Test("Working tree")
    func workingTree() throws {
        let files = Benchmark.run(["ls-files"], in: path, capture: true).split(separator: "\n").count
        let changed = try repository.status().entries.count
        Benchmark.header("Working tree: \(path) (\(files) tracked files, \(changed) changed)")
        print(String(format: "  git version (process start): %.2f ms", Benchmark.git(["version"], in: path)))

        try measure("current branch", git: ["symbolic-ref", "--short", "HEAD"]) { _ = try $0.head() }
        try measure("status", git: ["status", "--porcelain=v1", "-z", "-uall"]) { _ = try $0.status() }
        var tracked = DiffOptions()
        tracked.includeUntracked = false
        try measure("status, tracked files only", git: ["status", "--porcelain=v1", "-z", "-uno"]) {
            _ = try $0.status(options: tracked)
        }
        try measure("diff of unstaged changes", git: ["diff", "--no-ext-diff", "-M"]) {
            _ = try $0.diff(.unstaged, options: tracked).unifiedText
        }
        try measure("diff of everything uncommitted", git: ["diff", "--no-ext-diff", "-M", "HEAD"]) {
            _ = try $0.diff(.workingTree(), options: tracked).unifiedText
        }
        try measure("diff of staged changes", git: ["diff", "--no-ext-diff", "-M", "--cached"]) {
            _ = try $0.diff(.staged).unifiedText
        }
        print(String(format: "  peak footprint: %.1f MiB", Double(Benchmark.peakFootprint) / 1_048_576))
    }

    /// Reuse an existing list when files expand or an editor reports a save.
    @Test("Change viewer")
    func changeViewer() throws {
        var options = DiffOptions()
        options.includeUntracked = false
        let rows = try repository.changes(.unstaged, options: options)
        guard let file = rows.first(where: { $0.kind == .modified && $0.new?.mode.kind == .blob }) else { return }
        let visible = Array(rows.prefix(8))
        let paths = [file.path]
        #expect(try repository.unstagedChanges(forTrackedPaths: paths) == [file])
        var batch = DiffOptions()
        batch.maximumFileSize = 512 * 1024
        batch.maximumFileLines = 10_000
        let expected = try visible.map { try repository.patch(for: $0, options: batch) }
        #expect(try repository.diff(for: visible, options: batch).patches == expected)

        let scan = try Benchmark.median {
            _ = try repository.changes(.unstaged, options: options).first { $0.path == file.path }
        }
        let selected = try Benchmark.median { _ = try repository.unstagedChanges(forTrackedPaths: paths) }
        let serial = try Benchmark.median {
            _ = try visible.map { try repository.patch(for: $0, options: batch) }
        }
        let together = try Benchmark.median { _ = try repository.diff(for: visible, options: batch) }
        print(String(format: "Recheck tracked path: full %.3f ms, targeted %.3f ms", scan, selected))
        print(String(format: "Load %d patches: serial %.3f ms, batch %.3f ms", visible.count, serial, together))
    }

    /// No limit on the result: git is timed producing all of it.
    private var whole: DiffOptions {
        var options = DiffOptions()
        options.maximumDiffSize = .max
        return options
    }

    @Test("History")
    func history() throws {
        guard let head = try repository.head().commitID, let old = ancestor(200) else { return }
        Benchmark.header("History: \(path)")

        try measure("show HEAD (commit and its diff)", git: ["show", "--no-ext-diff", "-M", "--format=%H", "HEAD"]) {
            _ = try $0.diff(.commit(head)).unifiedText
        }
        try measure("log, 200 commits", git: ["log", "-n", "200", "--format=%H %an %s"]) { _ = try $0.log(limit: 200) }
        try measure("changed files, HEAD~200..HEAD", git: ["diff", "--name-status", "-M", "HEAD~200", "HEAD"]) {
            _ = try $0.changes(.between(old, head))
        }
        try measure("diff, HEAD~200..HEAD", git: ["diff", "--no-ext-diff", "-M", "HEAD~200", "HEAD"]) {
            _ = try $0.diff(.between(old, head), options: whole).unifiedText
        }
        try measure("ahead/behind, HEAD~200...HEAD", git: ["rev-list", "--left-right", "--count", "HEAD~200...HEAD"]) {
            _ = try $0.aheadBehind(local: head, upstream: old)
        }
        try measure("merge base, HEAD~200 HEAD", git: ["merge-base", "HEAD~200", "HEAD"]) {
            _ = try $0.mergeBase(head, old)
        }
        let files = Benchmark.run(["ls-tree", "-r", "--name-only", "HEAD"], in: path, capture: true).split(
            separator: "\n"
        ).map(String.init)
        if let file = files.first(where: { $0.hasSuffix(".c") || $0.hasSuffix(".swift") || $0.hasSuffix(".md") })
            ?? files.first
        {
            try measure("file at HEAD~200", git: ["show", "HEAD~200:\(file)"]) { _ = try $0.blob(at: file, in: old) }
            try measure(
                "log of one file, 20 commits", git: ["log", "-n", "20", "--format=%H", "--", file], iterations: 7
            ) {
                _ = try $0.log(limit: 20, path: file)
            }
        }
        try measure("branches", git: ["branch", "-a", "--format=%(refname) %(objectname)"]) { _ = try $0.branches() }
        print(String(format: "  peak footprint: %.1f MiB", Double(Benchmark.peakFootprint) / 1_048_576))
    }

    @Test("Deep history")
    func deepHistory() throws {
        guard let head = try repository.head().commitID, let old = ancestor(5000) else { return }
        Benchmark.header("Deep history: \(path)")

        try measure(
            "ahead/behind, HEAD~5000...HEAD", git: ["rev-list", "--left-right", "--count", "HEAD~5000...HEAD"],
            iterations: 7
        ) {
            _ = try $0.aheadBehind(local: head, upstream: old)
        }
        try measure(
            "changed files + renames, HEAD~5000..HEAD", git: ["diff", "--name-status", "-M", "HEAD~5000", "HEAD"],
            iterations: 7
        ) {
            _ = try $0.changes(.between(old, head))
        }
        try measure("diff, HEAD~5000..HEAD", git: ["diff", "--no-ext-diff", "-M", "HEAD~5000", "HEAD"], iterations: 5) {
            _ = try $0.diff(.between(old, head), options: whole).unifiedText
        }
        if let file = Benchmark.run(["ls-tree", "--name-only", "HEAD"], in: path, capture: true).split(separator: "\n")
            .first.map(String.init)
        {
            try measure("whole history of one file", git: ["log", "--format=%H", "--", file], iterations: 5) {
                _ = try $0.log(path: file)
            }
        }
        try measure("log, every commit", git: ["log", "--format=%H %an %s"], iterations: 5) { _ = try $0.log() }
        print(String(format: "  peak footprint: %.1f MiB", Double(Benchmark.peakFootprint) / 1_048_576))
    }
}
