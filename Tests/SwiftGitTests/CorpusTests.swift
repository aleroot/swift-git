import Foundation
import Testing

@testable import SwiftGit

/// Compares the library with git on every repository left behind by git's own
/// test suite: thousands of repositories in states that git's authors thought
/// worth testing (renames, conflicts, CRLF, submodules, worktrees, packs,
/// commit-graphs, SHA-256).
///
/// `SWIFTGIT_CORPUS=<corpus> SWIFTGIT_GIT_SOURCE=<git-source> swift test -c release --filter CorpusTests`
/// first builds the corpus with `CorpusBuilder` when `<corpus>` holds none yet (delete it to build
/// again), then compares. `SWIFTGIT_CORPUS_SCRIPTS` and `SWIFTGIT_CORPUS_HASHES` (comma-separated)
/// choose other test scripts and hash functions for the build.
/// `SWIFTGIT_CORPUS_FILTER` (comma-separated) limits the run to repositories whose path contains one.
/// Every disagreement is written to `<corpus>/report.txt`; nothing in the corpus
/// is modified by the library (git may refresh an index, after the library ran).
@Suite struct CorpusTests {
    static let root = ProcessInfo.processInfo.environment["SWIFTGIT_CORPUS"]
    static let filter = ProcessInfo.processInfo.environment["SWIFTGIT_CORPUS_FILTER"]

    @Test(.enabled(if: root != nil))
    func corpusMatchesGit() throws {
        let root = try #require(Self.root)
        if Self.repositories(in: root).isEmpty { try Self.buildCorpus(in: root) }
        let filters = Self.filter?.split(separator: ",").map(String.init)
        let repositories = Self.repositories(in: root).filter { candidate in
            filters.map { $0.contains(where: candidate.path.contains) } ?? true
        }
        let findings = Findings(log: root + "/progress.log")
        // Each worker holds a repository's mapped files and git's pipes open.
        var limit = rlimit()
        getrlimit(RLIMIT_NOFILE, &limit)
        limit.rlim_cur = min(limit.rlim_max, 10240)
        setrlimit(RLIMIT_NOFILE, &limit)
        let next = Counter()
        let descriptorsBefore = Self.openDescriptors()
        DispatchQueue.concurrentPerform(iterations: 8) { _ in
            while case let item = next.next() - 1, item < repositories.count {
                let candidate = repositories[item]
                findings.started(candidate.path)
                // Releases the pipes of git's processes, which Foundation autoreleases.
                autoreleasepool { Comparison(candidate, findings).run() }
            }
        }
        let report =
            findings.report(repositoryCount: repositories.count)
            + "\nopen file descriptors: \(descriptorsBefore) before, \(Self.openDescriptors()) after\n"
        try report.write(toFile: root + "/report.txt", atomically: true, encoding: .utf8)
        #expect(!repositories.isEmpty)
        #expect(findings.mismatchCount == 0, "\(String(report.prefix(4000)))")
    }

    static func buildCorpus(in root: String) throws {
        let environment = ProcessInfo.processInfo.environment
        let source = try #require(
            environment["SWIFTGIT_GIT_SOURCE"], "no corpus in \(root), and no git checkout to build it")
        var builder = CorpusBuilder(source: source, output: root)
        if let scripts = environment["SWIFTGIT_CORPUS_SCRIPTS"] {
            builder.scripts = scripts.split(separator: ",").map(String.init)
        }
        if let hashes = environment["SWIFTGIT_CORPUS_HASHES"] {
            builder.hashes = hashes.split(separator: ",").map(String.init)
        }
        let failed = try builder.build()
        // A failing test of git's leaves its repositories as they were: still worth comparing.
        if !failed.isEmpty { print("git test scripts with failures: \(failed.joined(separator: ", "))") }
    }

    static func openDescriptors() -> Int {
        (try? FileManager.default.contentsOfDirectory(atPath: "/dev/fd").count) ?? -1
    }

    struct Candidate {
        /// The repository: a working tree, or a bare git directory.
        let path: String
        /// The trash directory it lives in, which git's tests use as `HOME`.
        let home: String
        let isBare: Bool
    }

    /// Working trees (a directory holding `.git`) and bare repositories (a
    /// directory holding `HEAD`, `objects` and `refs`), at most a few levels down.
    static func repositories(in root: String) -> [Candidate] {
        let manager = FileManager.default
        var found: [Candidate] = []
        var homes: [String] = []
        for hash in ["sha1", "sha256"] {
            let snapshots = "\(root)/\(hash)/snapshots"
            homes += ((try? manager.contentsOfDirectory(atPath: snapshots)) ?? []).sorted().map { "\(snapshots)/\($0)" }
            homes += ((try? manager.contentsOfDirectory(atPath: "\(root)/\(hash)")) ?? [])
                .filter { $0.hasPrefix("trash directory.") }.sorted().map { "\(root)/\(hash)/\($0)" }
        }
        func visit(_ directory: String, home: String, depth: Int) {
            guard let names = try? manager.contentsOfDirectory(atPath: directory) else { return }
            let set = Set(names)
            if set.contains(".git") {
                found.append(Candidate(path: directory, home: home, isBare: false))
            } else if set.contains("HEAD"), set.contains("objects"), set.contains("refs") {
                found.append(Candidate(path: directory, home: home, isBare: true))
                return
            }
            guard depth < 4 else { return }
            for name in names.sorted() where name != ".git" {
                var isDirectory: ObjCBool = false
                let path = "\(directory)/\(name)"
                // Symbolic links are not followed: they would visit repositories twice.
                if (try? manager.attributesOfItem(atPath: path)[.type] as? FileAttributeType) == .typeDirectory,
                    manager.fileExists(atPath: path, isDirectory: &isDirectory), isDirectory.boolValue
                {
                    visit(path, home: home, depth: depth + 1)
                }
            }
        }
        for home in homes { visit(home, home: home, depth: 0) }
        return found
    }
}

/// Everything that disagreed, by check.
final class Findings: @unchecked Sendable {
    private let lock = NSLock()
    private var mismatches: [String: [String]] = [:]
    private var skipped: [String: Int] = [:]
    private let progress: FileHandle?

    init(log: String) {
        FileManager.default.createFile(atPath: log, contents: nil)
        progress = FileHandle(forWritingAtPath: log)
    }

    func started(_ path: String) {
        lock.withLock { progress?.write(Data("\(path)\n".utf8)) }
    }

    func mismatch(_ check: String, _ path: String, _ detail: String) {
        lock.withLock { mismatches[check, default: []].append("\(path)\n\(detail)") }
    }

    func skip(_ reason: String) {
        lock.withLock { skipped[reason, default: 0] += 1 }
    }

    var mismatchCount: Int { lock.withLock { mismatches.values.reduce(0) { $0 + $1.count } } }

    func report(repositoryCount: Int) -> String {
        lock.withLock {
            var text = "\(repositoryCount) repositories\n"
            for (reason, count) in skipped.sorted(by: { $0.value > $1.value }) {
                text += "skipped \(count): \(reason)\n"
            }
            for (check, list) in mismatches.sorted(by: { $0.key < $1.key }) {
                text += "MISMATCH \(check): \(list.count)\n"
            }
            for (check, list) in mismatches.sorted(by: { $0.key < $1.key }) {
                text += "\n===== \(check) (\(list.count))\n"
                for entry in list.prefix(200) { text += "--- \(entry)\n" }
            }
            return text
        }
    }
}

/// One repository: what git says against what the library says.
private struct Comparison {
    let candidate: CorpusTests.Candidate
    let findings: Findings

    init(_ candidate: CorpusTests.Candidate, _ findings: Findings) {
        self.candidate = candidate
        self.findings = findings
    }

    func run() {
        // A repository git refuses (a `.git` file leading nowhere, a missing `core.worktree`)
        // must be refused by the library too, not shown as some other repository.
        let gitOpens = git("rev-parse", "--git-dir") != nil
        let repository: Repository
        do {
            repository = try Repository(
                at: URL(fileURLWithPath: candidate.path),
                environment: .init(homeDirectory: URL(fileURLWithPath: candidate.home, isDirectory: true)))
        } catch {
            guard gitOpens else { return findings.skip("refused by git and by the library") }
            if case .unsupported(let what) = error { return findings.skip("unsupported: \(what)") }
            return mismatch("open", "\(error)")
        }
        guard gitOpens else {
            // git stopped at the ceiling the comparison sets (the candidate's parent); without it,
            // git too would have gone on to the repository the library found further up.
            let candidatePath = URL(fileURLWithPath: candidate.path).standardizedFileURL.path
            if let root = repository.workingDirectory?.standardizedFileURL.path, candidatePath.hasPrefix(root + "/") {
                return findings.skip("not a repository; one further up was found")
            }
            return mismatch("open", "git refuses it; the library opened \(repository.gitDirectory.path)")
        }
        let settings = Settings(git("config", "--get-regexp", "-z", "^(core\\.fsmonitor$|diff\\.|status\\.)"))
        var checks: [(String, (Repository, Settings) throws(GitError) -> Void)] = [
            ("objects", objects), ("head", head), ("references", references),
        ]
        // What git reads from replacements and grafts is not what the objects say, and the
        // library reads the objects: history is only compared where the two agree.
        let replaced = git("for-each-ref", "--count=1", "refs/replace/")?.isEmpty == false
        if replaced || FileManager.default.fileExists(atPath: repository.commonDirectory.path + "/info/grafts") {
            findings.skip("history rewritten by replace refs or grafts")
        } else {
            checks += [
                ("revisions", revisions), ("log", log), ("path log", pathLog), ("merge base", mergeBases),
                ("commit diff", commitDiffs),
            ]
        }
        // With `core.fsmonitor` git believes a hook about which files changed; the library looks.
        if replaced || FileManager.default.fileExists(atPath: repository.commonDirectory.path + "/info/grafts") {
            // (`HEAD`'s tree is a replaced one too.)
        } else if settings.values["core.fsmonitor"] != nil {
            findings.skip("working tree state reported by an fsmonitor hook")
        } else {
            checks += [("status", status), ("worktree diff", workingTreeDiffs)]
        }
        for (name, check) in checks {
            do {
                try check(repository, settings)
            } catch {
                if case .unsupported(let what) = error {
                    findings.skip("unsupported (\(name)): \(what)")
                } else {
                    mismatch(name, "library threw \(error)")
                }
            }
        }
    }

    /// The repository's diff settings that git applies by itself and the library takes as options.
    struct Settings {
        var values: [String: String] = [:]

        init(_ output: String?) {
            for entry in (output ?? "").split(separator: "\0") {
                let parts = entry.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
                values[String(parts[0])] = parts.count > 1 ? String(parts[1]) : "true"
            }
        }

        private func bool(_ key: String) -> Bool? {
            values[key].map { !["false", "no", "off", "0"].contains($0.lowercased()) }
        }

        /// Options for diffs; `renames` decides whether renames are looked for.
        func diff(renames: Bool) -> DiffOptions {
            var options = DiffOptions()
            options.detectRenames = renames
            options.includeUntracked = false
            if let context = values["diff.context"].flatMap(Int.init) { options.contextLines = context }
            if let limit = values["diff.renamelimit"].flatMap(Int.init), limit > 0 { options.renameLimit = limit }
            return options
        }

        /// Options for status, which has rename settings of its own.
        var status: DiffOptions {
            var options = DiffOptions()
            options.detectRenames = bool("status.renames") ?? bool("diff.renames") ?? true
            let limit = values["status.renamelimit"] ?? values["diff.renamelimit"]
            if let limit = limit.flatMap(Int.init), limit > 0 { options.renameLimit = limit }
            return options
        }
    }

    private func mismatch(_ check: String, _ detail: String) {
        findings.mismatch(check, candidate.path, detail)
    }

    private func compare(_ check: String, _ actual: [String], _ expected: [String], _ context: String = "") {
        guard actual != expected else { return }
        let missing = expected.filter { !actual.contains($0) }, extra = actual.filter { !expected.contains($0) }
        var detail = context.isEmpty ? "" : "\(context)\n"
        if missing.isEmpty, extra.isEmpty {
            detail += "same lines, different order\n  git:     \(expected.prefix(8))\n  library: \(actual.prefix(8))"
        } else {
            detail += missing.prefix(12).map { "  only git:     \($0)" }.joined(separator: "\n")
            if !missing.isEmpty, !extra.isEmpty { detail += "\n" }
            detail += extra.prefix(12).map { "  only library: \($0)" }.joined(separator: "\n")
        }
        mismatch(check, detail)
    }

    // MARK: Checks

    private func objects(_ repository: Repository, _: Settings) throws(GitError) {
        guard let listing = git("cat-file", "--batch-all-objects", "--batch-check=%(objectname) %(objecttype)") else {
            return
        }
        for line in listing.lines.prefix(4000) {
            let fields = line.split(separator: " ")
            // git lists objects it cannot read as `missing`.
            guard fields.count == 2, fields[1] != "missing", let id = ObjectID(hex: String(fields[0])) else { continue }
            do {
                let object = try repository.object(id)
                if object.type.rawValue != fields[1] {
                    mismatch("objects", "\(id): git says \(fields[1]), library \(object.type.rawValue)")
                } else if ObjectHasher.id(of: object.type, content: object.data, algorithm: repository.objectFormat)
                    != id,
                    gitData(["cat-file", String(fields[1]), id.hex]).map(Array.init) != object.data
                {
                    // A corrupt object is fine as long as it reads as git reads it.
                    mismatch("objects", "\(id): content hashes differently")
                }
            } catch {
                // A damaged object: fine when git cannot read it either.
                if gitData(["cat-file", String(fields[1]), id.hex]) == nil { continue }
                mismatch("objects", "\(id) (\(fields[1])): \(error)")
            }
        }
    }

    private func head(_ repository: Repository, _: Settings) throws(GitError) {
        let branch = git("symbolic-ref", "-q", "HEAD")?.lines.first
        let tip = git("rev-parse", "-q", "--verify", "HEAD^{commit}")?.lines.first
        let head: Head
        do {
            head = try repository.head()
        } catch {
            // A broken `HEAD`: fine when git cannot make sense of it either.
            if branch == nil, tip == nil { return }
            throw error
        }
        // A branch whose reference is broken: git's `status` calls it unborn, as the library does.
        if branch == nil, tip == nil, case .branch(_, nil) = head { return }
        let expected: String =
            if let branch { "branch \(branch) \(tip ?? "unborn")" } else { "detached \(tip ?? "?")" }
        let actual: String =
            switch head {
            case .branch(let name, let id): "branch refs/heads/\(name) \(id?.hex ?? "unborn")"
            case .detached(let id): "detached \(id.hex)"
            }
        compare("head", [actual], [expected])
    }

    private func references(_ repository: Repository, _: Settings) throws(GitError) {
        guard
            let branches = git(
                "for-each-ref", "--format=%(refname) %(objectname) %(symref)", "refs/heads", "refs/remotes"),
            let tags = git("for-each-ref", "--format=%(refname) %(objectname)", "refs/tags")
        else { return }
        // Symbolic references (`origin/HEAD`, a branch that is an alias of another) are not branches.
        let expected = branches.lines.filter { $0.hasSuffix(" ") }.map { String($0.dropLast()) }
        compare("references", try repository.branches().map { "\($0.referenceName) \($0.tip)" }, expected)
        compare(
            "references",
            try repository.references(withPrefix: "refs/tags/").compactMap { reference in
                if case .direct(let id) = reference.target { return "\(reference.name) \(id)" }
                return nil
            }.sorted(), tags.lines.sorted())
    }

    private func revisions(_ repository: Repository, _: Settings) throws(GitError) {
        var expressions = ["HEAD", "HEAD^", "HEAD~2", "HEAD^2", "HEAD^{tree}", "HEAD^0", "@", "HEAD~1^{commit}"]
        let names =
            git("for-each-ref", "--count=12", "--format=%(refname:short)", "refs/heads", "refs/tags")?.lines ?? []
        for name in names { expressions += [name, "\(name)^{}", "\(name)~1"] }
        if let tip = git("rev-parse", "-q", "--verify", "HEAD")?.lines.first {
            expressions += [String(tip.prefix(7)), String(tip.prefix(12)) + "^{tree}"]
        }
        if let file = git("ls-tree", "-r", "--name-only", "HEAD")?.lines.first { expressions.append("HEAD:\(file)") }
        // One process answers them all: a line per expression, an ID or `<expression> missing`.
        guard
            let answers = git(["cat-file", "--batch-check=%(objectname)"], input: expressions.joined(separator: "\n"))?
                .split(separator: "\n", omittingEmptySubsequences: false), answers.count >= expressions.count
        else { return }
        for (expression, answer) in zip(expressions, answers) {
            let expected = answer.contains(" ") ? nil : String(answer)
            let actual = try? repository.resolve(expression)
            if actual?.hex == expected { continue }
            // `missing` also means the name resolved to an object the repository lacks.
            if expected == nil, answer.hasSuffix(" missing"), let actual, (try? repository.header(of: actual)) == nil {
                continue
            }
            mismatch("revisions", "\(expression): git \(expected ?? "fails"), library \(actual?.hex ?? "fails")")
        }
    }

    private func log(_ repository: Repository, _: Settings) throws(GitError) {
        guard let expected = git("rev-list", "HEAD") else { return }
        compare("log", try repository.log().map(\.id.hex), expected.lines)
    }

    private func pathLog(_ repository: Repository, _: Settings) throws(GitError) {
        guard let files = git("ls-tree", "-r", "--name-only", "-z", "HEAD")?.split(separator: "\0") else { return }
        var subjects = stride(from: 0, to: files.count, by: max(1, files.count / 3)).map { String(files[$0]) }
        subjects += subjects.compactMap { file in file.lastIndex(of: "/").map { String(file[..<$0]) } }
        for subject in subjects.prefix(5) {
            guard let expected = git("log", "--format=%H", "--", subject) else { continue }
            compare("path log", try repository.log(path: subject).map(\.id.hex), expected.lines, "path \(subject)")
        }
    }

    private func mergeBases(_ repository: Repository, _: Settings) throws(GitError) {
        guard let tips = git("for-each-ref", "--count=4", "--format=%(objectname)", "refs/heads")?.lines else {
            return
        }
        let commits = tips.compactMap { git("rev-parse", "-q", "--verify", "\($0)^{commit}")?.lines.first }
        for (position, first) in commits.enumerated() {
            for second in commits[(position + 1)...] where first != second {
                guard let one = ObjectID(hex: first), let two = ObjectID(hex: second) else { continue }
                guard let expected = git("rev-list", "--left-right", "--count", "\(first)...\(second)")?.lines.first
                else { continue }
                let counts = try repository.aheadBehind(local: one, upstream: two)
                if "\(counts.ahead)\t\(counts.behind)" != expected {
                    mismatch("ahead/behind", "\(first)...\(second): git \(expected), library \(counts)")
                }
                let bases = git("merge-base", "--all", first, second)?.lines ?? []
                let base = try repository.mergeBase(one, two)
                if !(base.map { bases.contains($0.hex) } ?? bases.isEmpty) {
                    mismatch("merge base", "\(first) \(second): git \(bases), library \(base?.hex ?? "none")")
                }
            }
        }
    }

    /// Output options the repository's configuration could change, pinned to the defaults the
    /// library follows. `--minimal` makes the line diff the smallest one, which is unique in size.
    private static let patchFormat = [
        "--no-ext-diff", "--no-textconv", "--submodule=short", "--src-prefix=a/", "--dst-prefix=b/",
        "--diff-algorithm=myers", "--minimal", "--inter-hunk-context=0", "--abbrev=7", "--no-color",
    ]

    private func commitDiffs(_ repository: Repository, _ settings: Settings) throws(GitError) {
        // One `git log` per format for the newest commits; a merge is compared with its
        // first parent, like the library's `.commit`.
        let options = settings.diff(renames: false)
        // (`-U` asks for patches, so it only goes with `-p`.)
        let log =
            ["log", "--max-count=12", "--root", "--format=\(Self.commitMarker)%H", "--diff-merges=first-parent"]
            + Self.patchFormat
        guard let numstat = Self.byCommit(git(log + ["-z", "--numstat", "--no-renames"])),
            let text = Self.byCommit(git(log + ["-p", "-U\(options.contextLines)", "--no-renames"])),
            let nameStatus = Self.byCommit(git(log + ["-z", "--name-status", "-M"]))
        else { return }
        for (commit, expected) in numstat {
            guard let id = ObjectID(hex: commit) else { continue }
            let diff = try repository.diff(.commit(id), options: options)
            compare("commit numstat", Self.numstat(diff), Self.parseNumstat(expected), "commit \(commit)")
            compare(
                "commit patch text", Self.normalised(diff.unifiedText, keepIndex: true),
                Self.normalised(text.first { $0.commit == commit }?.output ?? "", keepIndex: true), "commit \(commit)")
            compare(
                "commit changes",
                Self.nameStatus(try repository.changes(.commit(id), options: settings.diff(renames: true))),
                Self.parseNameStatus(nameStatus.first { $0.commit == commit }?.output ?? ""), "commit \(commit)")
        }
    }

    /// Starts each commit in `git log` output; file content could hold any single byte.
    private static let commitMarker = "%x01swiftgit-corpus-commit%x02"

    /// Splits `git log --format=<marker>%H` output into each commit's part.
    private static func byCommit(_ output: String?) -> [(commit: String, output: String)]? {
        output?.components(separatedBy: "\u{1}swiftgit-corpus-commit\u{2}").dropFirst().map { part in
            let end = part.firstIndex { $0 == "\0" || $0 == "\n" } ?? part.endIndex
            return (String(part[..<end]), String(part[end...].dropFirst()))
        }
    }

    private func status(_ repository: Repository, _ settings: Settings) throws(GitError) {
        guard !candidate.isBare else { return }
        // The library first: `git status` refreshes the index, which would hide stale stat data.
        let actual: [String]
        do {
            actual = try repository.status(options: settings.status).porcelain
        } catch {
            // A broken index: fine when git cannot read it either.
            guard git("status", "--porcelain") != nil else { return }
            throw error
        }
        guard let expected = git("status", "--porcelain=v1", "-z", "--untracked-files=all") else { return }
        // git's status calls a file modified when its size changed, even if its content did not
        // (a documented difference): such a file is unchanged when `git diff` finds nothing.
        let contentChanged = Set(
            git("diff", "--name-only", "-z", "--no-renames", "--ignore-submodules=none")?.split(separator: "\0")
                .map(String.init) ?? [])
        var lines: [String] = []
        var fields = expected.split(separator: "\0", omittingEmptySubsequences: true).map(String.init)[...]
        while let field = fields.popFirst() {
            var code = String(field.prefix(2))
            let path = String(field.dropFirst(3))
            if code.contains("R") || code.contains("C"), let old = fields.popFirst() {
                lines.append("\(code) \(old) -> \(path)")
                continue
            }
            if code.last == "M", !contentChanged.contains(path) { code = String(code.prefix(1)) + " " }
            if code != "  " { lines.append("\(code) \(path)") }
        }
        compare("status", actual, lines.sorted())
    }

    private func workingTreeDiffs(_ repository: Repository, _ settings: Settings) throws(GitError) {
        guard !candidate.isBare else { return }
        let options = settings.diff(renames: false)
        let targets: [(String, DiffTarget, [String])] = [
            ("unstaged", .unstaged, []), ("staged", .staged, ["--cached"]), ("HEAD", .workingTree(), ["HEAD"]),
        ]
        // git diffs an unmerged path its own way (`0 0`, `* Unmerged path`); the library compares
        // "our" side with the file on disk. Those paths are left out on both sides.
        let unmerged = Set(
            git("ls-files", "--unmerged", "-z")?.split(separator: "\0").compactMap { entry in
                entry.split(separator: "\t", maxSplits: 1).last.map(String.init)
            } ?? [])
        for (name, target, arguments) in targets {
            let common = ["diff", "--no-renames"] + Self.patchFormat + arguments
            guard let expected = git(common + ["--numstat", "-z"]) else { continue }
            let diff = try repository.diff(target, options: options)
            let patches = diff.patches.filter { !unmerged.contains($0.change.path) }
            compare(
                "worktree numstat", Self.numstat(Diff(patches: patches)),
                Self.parseNumstat(expected).filter {
                    !unmerged.contains(String($0.split(separator: "\t", maxSplits: 2).last ?? ""))
                },
                name)
            if let text = git(common + ["-U\(options.contextLines)"]) {
                let isUnmerged = { (file: String) in
                    file.hasPrefix("* Unmerged path ") || unmerged.contains { file.hasPrefix("diff --git a/\($0) ") }
                }
                compare(
                    "worktree patch text", Self.normalised(Diff(patches: patches).unifiedText, keepIndex: false),
                    Self.normalised(text, keepIndex: false).filter { !isUnmerged($0) }, name)
            }
        }
    }

    // MARK: Formats

    private static func numstat(_ diff: Diff) -> [String] {
        diff.patches.map { patch in
            // git counts a submodule that is only dirty as unchanged in numbers, though its patch
            // shows the `-dirty` line.
            if let old = patch.change.old, let new = patch.change.new, old.mode == .gitlink, old.id == new.id {
                return "0\t0\t\(patch.change.path)"
            }
            return patch.isBinary
                ? "-\t-\t\(patch.change.path)" : "\(patch.additions)\t\(patch.deletions)\t\(patch.change.path)"
        }.sorted()
    }

    /// `added\tdeleted\tpath\0`; a rename would add two paths, but renames are off.
    private static func parseNumstat(_ output: String) -> [String] {
        output.split(separator: "\0").map(String.init).filter { !$0.isEmpty }.map {
            $0.hasPrefix("\n") ? String($0.dropFirst()) : $0
        }.sorted()
    }

    private static func nameStatus(_ changes: [FileChange]) -> [String] {
        changes.map { change in
            switch change.kind {
            case .renamed: "R\(String(format: "%03d", change.similarity ?? 0))\t\(change.oldPath ?? "")\t\(change.path)"
            case .added: "A\t\(change.path)"
            case .deleted: "D\t\(change.path)"
            case .typeChanged: "T\t\(change.path)"
            case .conflicted: "U\t\(change.path)"
            default: "M\t\(change.path)"
            }
        }.sorted()
    }

    private static func parseNameStatus(_ output: String) -> [String] {
        var fields = output.split(separator: "\0").map(String.init).filter { !$0.isEmpty }[...]
        var lines: [String] = []
        while let status = fields.popFirst() {
            let status = status.hasPrefix("\n") ? String(status.dropFirst()) : status
            if status.hasPrefix("R") || status.hasPrefix("C") {
                lines.append("\(status)\t\(fields.popFirst() ?? "")\t\(fields.popFirst() ?? "")")
            } else {
                lines.append("\(status)\t\(fields.popFirst() ?? "")")
            }
        }
        return lines.sorted()
    }

    /// Patch text without what the library does not write: the function name git adds
    /// to hunk headers, and (for working tree files, whose IDs the library may not compute)
    /// `index` lines. Lines are split at LF bytes only; files are sorted by their header.
    private static func normalised(_ text: String, keepIndex: Bool) -> [String] {
        var files: [[String]] = []
        for bytes in text.utf8.split(separator: 0x0A, omittingEmptySubsequences: false) {
            let line = String(decoding: bytes, as: UTF8.self)
            if line.hasPrefix("diff --git ") || line.hasPrefix("* Unmerged path ") { files.append([]) }
            guard !files.isEmpty else { continue }
            if !keepIndex, line.hasPrefix("index ") { continue }
            if line.hasPrefix("@@ "),
                let end = line.range(of: " @@", range: line.index(line.startIndex, offsetBy: 3)..<line.endIndex)
            {
                files[files.count - 1].append(String(line[..<end.upperBound]))
            } else {
                files[files.count - 1].append(line)
            }
        }
        return files.map { lines in
            var lines = lines
            while lines.last?.isEmpty == true { lines.removeLast() }
            return lines.joined(separator: "\n")
        }.sorted()
    }

    // MARK: git

    /// git's output, or `nil` when it fails.
    private func git(_ arguments: String...) -> String? { git(arguments) }

    private func git(_ arguments: [String], input: String? = nil) -> String? {
        gitData(arguments, input: input).map { String(decoding: $0, as: UTF8.self) }
    }

    /// The real git binary: `/usr/bin/git` on macOS is a shim that runs `xcrun` first.
    private static let gitExecutable: URL = {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        process.arguments = ["--find", "git"]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try? process.run()
        let path = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        return URL(fileURLWithPath: trimmed.isEmpty ? "/usr/bin/git" : trimmed)
    }()

    private func gitData(_ arguments: [String], input: String? = nil) -> Data? {
        let process = Process()
        process.executableURL = Self.gitExecutable
        process.arguments = ["-c", "core.quotePath=false", "-c", "color.ui=false"] + arguments
        process.currentDirectoryURL = URL(fileURLWithPath: candidate.path)
        process.environment = [
            "PATH": ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin",
            "HOME": candidate.home,
            "GIT_CONFIG_NOSYSTEM": "1",
            "GIT_CEILING_DIRECTORIES": (candidate.path as NSString).deletingLastPathComponent,
            "GIT_PAGER": "cat",
            // Nothing in the corpus is written: the index is left alone, and a partial clone does
            // not fetch what it lacks.
            "GIT_OPTIONAL_LOCKS": "0",
            "GIT_NO_LAZY_FETCH": "1",
            "LC_ALL": "C",
        ]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        let pipe = Pipe()
        process.standardInput = input == nil ? FileHandle.nullDevice : pipe
        do { try process.run() } catch { return nil }
        if let input {
            pipe.fileHandleForWriting.write(Data((input + "\n").utf8))
            try? pipe.fileHandleForWriting.close()
        }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return nil }
        return data
    }
}
