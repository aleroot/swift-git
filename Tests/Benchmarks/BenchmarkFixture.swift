// Turns a clean clone into a working tree full of changes, deterministically: every Nth
// source file is edited in the middle and at the end, some of those edits are staged, a few files
// are renamed, deleted and copied, and notes are created.
//
//     SWIFTGIT_BENCH_PREPARE=/path/to/clone SWIFTGIT_BENCH_EDITS=120 swift test --filter BenchmarkFixture

import Foundation
import Testing

extension Benchmark {
    /// The clone `BenchmarkFixture` edits, and how many files.
    static let fixtureClone = ProcessInfo.processInfo.environment["SWIFTGIT_BENCH_PREPARE"]
    static let fixtureEdits = ProcessInfo.processInfo.environment["SWIFTGIT_BENCH_EDITS"].flatMap { Int($0) } ?? 120
}

@Suite(.enabled(if: Benchmark.fixtureClone != nil))
struct BenchmarkFixture {
    @Test func prepare() throws {
        let clone = try #require(Benchmark.fixtureClone)
        let status = Benchmark.run(["status", "--porcelain"], in: clone, capture: true)
        try #require(status.isEmpty, "\(clone) is not a clean clone")
        let summary = try Self.prepare(clone, edits: Benchmark.fixtureEdits)
        print(summary)
    }

    /// Edits `edits` files of the clone; returns `git status --short` counted by state.
    static func prepare(_ clone: String, edits: Int) throws -> String {
        let listing = Benchmark.run(
            ["ls-files", "-z", "--", "*.c", "*.h", "*.sh", "*.txt", "*.md", "*.py", "*.rs"], in: clone, capture: true)
        let files = listing.split(separator: "\0").map(String.init)
        let step = max(1, files.count / max(1, edits))
        let chosen = files.enumerated().filter { ($0.offset + 1) % step == 0 }.prefix(edits).map(\.element)

        for (offset, file) in chosen.enumerated() {
            let number = offset + 1
            let url = URL(fileURLWithPath: clone + "/" + file)
            try edit(url, number: number)
            switch number % 10 {
            case 0: Benchmark.run(["add", "--", file], in: clone)
            case 3: Benchmark.run(["mv", "--", file, file + ".moved"], in: clone)
            case 7: try FileManager.default.removeItem(at: url)
            case 9: try FileManager.default.copyItem(atPath: url.path, toPath: url.path + ".untracked-copy")
            default: break
            }
        }

        let notes = clone + "/agent-notes"
        try FileManager.default.createDirectory(atPath: notes, withIntermediateDirectories: true)
        for number in 1...8 {
            try Data("note \(number)\nwritten by the agent\n".utf8).write(
                to: URL(fileURLWithPath: "\(notes)/note-\(number).md"))
        }

        let states = Benchmark.run(["status", "--short"], in: clone, capture: true)
            .split(separator: "\n").map { String($0.prefix(2)).trimmingCharacters(in: .whitespaces) }
        return Dictionary(grouping: states, by: { $0 }).sorted { $0.key < $1.key }
            .map { "\($0.value.count) \($0.key)" }.joined(separator: "\n")
    }

    /// Replaces the middle line and appends three, keeping every line ended by a newline.
    static func edit(_ url: URL, number: Int) throws {
        let content = try Data(contentsOf: url)
        var lines = content.split(separator: 0x0A, omittingEmptySubsequences: false)
        if content.last == 0x0A || content.isEmpty { lines.removeLast() }
        let middle = content.count(where: { $0 == 0x0A }) / 2
        if lines.indices.contains(middle) { lines[middle] = Data("/* edited by the agent, change \(number) */".utf8) }
        var edited = Data(capacity: content.count + 64)
        for line in lines {
            edited.append(line)
            edited.append(0x0A)
        }
        edited.append(Data("\n/* appended by the agent */\n/* change \(number) */\n".utf8))
        try edited.write(to: url)
    }
}
