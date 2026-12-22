import Foundation

/// Builds the corpus `CorpusTests` compares the library with git on, from a checkout of git's
/// sources: git's test scripts put repositories through renames, conflicts, CRLF rules,
/// submodules, worktrees, packs and commit-graphs, and a copy-on-write snapshot of a script's
/// repositories is taken as its tests pass (after each of the first 15, then every tenth).
///
/// Each selected script runs twice, for SHA-1 and SHA-256 repositories, with `--debug`, which
/// keeps its trash directory. Nothing from git is copied into this package: the corpus is made
/// from a checkout you provide (GPL-2.0), into a directory you choose. git's scripts are run by
/// the shell they are written for; the one change made to the checkout is a line added to the
/// function git's harness calls when a test passes, which takes the snapshot.
struct CorpusBuilder {
    /// The checkout of git's sources.
    let source: String
    /// Where the corpus goes: `<output>/<hash>/snapshots` and the scripts' logs.
    let output: String
    /// Globs naming test scripts, without their `-<name>.sh` suffix.
    var scripts = Self.defaultScripts
    var hashes = ["sha1", "sha256"]
    /// A script running longer than this is stopped; its snapshots so far are kept.
    var watchdog: TimeInterval = 900

    /// Scripts about what this library reads: attributes, ignore rules, line endings, objects,
    /// refs and revisions, the index, worktrees, diffs and renames, packs and commit-graphs,
    /// history, merges and their conflicts, status, submodules. Left out: t3070 tests wildmatch
    /// alone (see `GlobTests`), and t0021 runs filter processes, which the library does not, and
    /// can hang without Perl.
    static let defaultScripts = [
        "t000[38]", "t002[02-7]", "t1006", "t140[0-9]", "t15[0-1]?", "t21??", "t22??", "t24??", "t300?",
        "t30[1-6]?", "t32??", "t40[0-7]?", "t42[01]?", "t53[0-2]?", "t60??", "t64??", "t70??", "t74[01]?", "t75??",
    ]

    /// The line added to `test_ok_` in git's `t/test-lib.sh`.
    static let snapshotHook =
        "\ttest -z \"$SWIFTGIT_SNAPSHOTS\" || { test $test_count -gt 15 && test $((test_count % 10)) -ne 0; }"
        + " || cp -cRp \"$TRASH_DIRECTORY\" \"$SWIFTGIT_SNAPSHOTS/$this_test-$test_count\" 2>/dev/null || :"

    struct Failure: Error, CustomStringConvertible {
        let description: String
    }

    /// Builds git, installs the hook and runs the scripts; returns the scripts that had failures.
    @discardableResult
    func build() throws -> [String] {
        let manager = FileManager.default
        try manager.createDirectory(atPath: output, withIntermediateDirectories: true)
        try compileGit()
        try installSnapshotHook()
        let selected = try selectedScripts()
        guard !selected.isEmpty else { throw Failure(description: "no test script matches \(scripts)") }

        let failures = Failures()
        let workers = ProcessInfo.processInfo.activeProcessorCount
        for hash in hashes {
            let directory = "\(output)/\(hash)"
            try? manager.removeItem(atPath: directory)
            try manager.createDirectory(atPath: directory + "/snapshots", withIntermediateDirectories: true)
            let next = Counter()
            DispatchQueue.concurrentPerform(iterations: workers) { _ in
                while case let item = next.next() - 1, item < selected.count {
                    if !run(selected[item], hash: hash, in: directory) { failures.add("\(hash) \(selected[item])") }
                }
            }
        }
        return failures.list
    }

    private func compileGit() throws {
        let status = try Self.execute(
            "/usr/bin/make",
            [
                "-C", source, "-j\(ProcessInfo.processInfo.activeProcessorCount)", "NO_GETTEXT=YesPlease",
                "NO_PERL=YesPlease", "NO_PYTHON=YesPlease", "NO_TCLTK=YesPlease",
            ],
            log: output + "/make.log")
        guard status == 0 else { throw Failure(description: "building git failed, see \(output)/make.log") }
    }

    private func installSnapshotHook() throws {
        let path = source + "/t/test-lib.sh"
        let library = try String(contentsOfFile: path, encoding: .utf8)
        guard !library.contains("SWIFTGIT_SNAPSHOTS") else { return }
        var lines = library.components(separatedBy: "\n")
        guard let function = lines.firstIndex(of: "test_ok_ () {") else {
            throw Failure(description: "\(path) has no test_ok_ function")
        }
        lines.insert(Self.snapshotHook, at: function + 1)
        try lines.joined(separator: "\n").write(toFile: path, atomically: true, encoding: .utf8)
    }

    private func selectedScripts() throws -> [String] {
        let names = try FileManager.default.contentsOfDirectory(atPath: source + "/t")
        let matching = names.filter { name in
            scripts.contains { fnmatch($0 + "-*.sh", name, 0) == 0 }
        }
        return Set(matching).sorted()
    }

    /// Runs one script with its output in `<directory>/<script>.log`; `false` when it failed.
    private func run(_ script: String, hash: String, in directory: String) -> Bool {
        var environment = ProcessInfo.processInfo.environment
        environment["GIT_TEST_DEFAULT_HASH"] = hash
        environment["SWIFTGIT_SNAPSHOTS"] = directory + "/snapshots"
        let status = try? Self.execute(
            "/bin/sh", [script, "--debug", "--root=\(directory)"], in: source + "/t", environment: environment,
            log: "\(directory)/\(script).log", timeout: watchdog)
        return status == 0
    }

    /// Runs a program to completion, or until `timeout`, with its output in `log`.
    private static func execute(
        _ executable: String, _ arguments: [String], in directory: String? = nil,
        environment: [String: String]? = nil, log: String, timeout: TimeInterval? = nil
    ) throws -> Int32 {
        FileManager.default.createFile(atPath: log, contents: nil)
        let output = try FileHandle(forWritingTo: URL(fileURLWithPath: log))
        defer { try? output.close() }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        if let directory { process.currentDirectoryURL = URL(fileURLWithPath: directory) }
        if let environment { process.environment = environment }
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = output
        let finished = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in finished.signal() }
        try process.run()
        if let timeout, finished.wait(timeout: .now() + timeout) == .timedOut {
            process.terminate()
            finished.wait()
        } else if timeout == nil {
            finished.wait()
        }
        return process.terminationStatus
    }
}

private final class Failures: @unchecked Sendable {
    private let lock = NSLock()
    private var scripts: [String] = []

    func add(_ script: String) { lock.withLock { scripts.append(script) } }
    var list: [String] { lock.withLock { scripts.sorted() } }
}
