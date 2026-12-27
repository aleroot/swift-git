import Foundation
import SwiftGit
import Testing

/// Run each test separately to isolate the process high-water mark.
@Suite(.enabled(if: Benchmark.isEnabled))
struct AgentBenchmarks {
    private func measure(_ label: String, _ body: () throws -> Void) throws {
        func resident() -> UInt64 {
            var info = mach_task_basic_info()
            var count = mach_msg_type_number_t(MemoryLayout.size(ofValue: info) / MemoryLayout<integer_t>.size)
            let result = withUnsafeMutablePointer(to: &info) { pointer in
                pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                    task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
                }
            }
            precondition(result == KERN_SUCCESS)
            return info.resident_size
        }
        let before = resident()
        let ms = try Benchmark.median(iterations: 7, body)
        let after = resident()
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        print(
            String(
                format: "%@ median %.2f ms, RSS MiB before %.2f after %.2f peak %.2f",
                label, ms, Double(before) / 1048576, Double(after) / 1048576, Double(usage.ru_maxrss) / 1048576))
    }

    @Test func search() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        Benchmark.run(["init", "-q"], in: root.path)
        let text = Data(String(repeating: "abcdefghijklmno\n", count: 256).utf8)
        for i in 0..<10000 { try text.write(to: root.appending(path: "\(i).txt")) }
        Benchmark.run(["add", "-A"], in: root.path)
        let repo = try Repository(at: root, environment: .isolated)
        var count = 0
        try measure("search first") { count = try repo.search("abc", limit: 1).count }
        #expect(count == 1)
        try measure("search all") { count = try repo.search("absent").count }
        #expect(count == 0)
    }

    @Test func apply() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        Benchmark.run(["init", "-q"], in: root.path)
        let file = root.appending(path: "f")
        try Data((String(repeating: "abcdefghijklmno\n", count: 524287) + "old\n").utf8).write(to: file)
        let repo = try Repository(at: root, environment: .isolated)
        var reverse = false
        try measure("apply near EOF") {
            var options = ApplyOptions()
            options.reverse = reverse
            try repo.apply("--- f\n+++ f\n@@ -524288 +524288 @@\n-old\n+new\n", options: options)
            reverse.toggle()
        }
        #expect(try Data(contentsOf: file).suffix(4) == Data("new\n".utf8))
    }
}
