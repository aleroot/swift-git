import Foundation
import SwiftGit
import Testing

@Suite(.enabled(if: Benchmark.isEnabled))
struct SwitchBenchmarks {
    @Test func switchBranches() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        func git(_ args: String...) {
            Benchmark.run(["-c", "core.hooksPath=/dev/null", "-c", "commit.gpgSign=false"] + args, in: root.path)
        }
        git("init", "-q", "-b", "main")
        func commit(_ label: String, files: Int) throws {
            let data = Data(String(repeating: label, count: 1024).utf8)
            for i in 0..<files { try data.write(to: root.appending(path: "\(i).txt")) }
            git("add", "-A")
            git("-c", "user.name=Test", "-c", "user.email=test@example.com", "commit", "-qm", label)
        }
        try commit("a", files: 10_000)
        let tip = try Data(contentsOf: root.appending(path: ".git/refs/heads/main"))
        for i in 0..<998 { try tip.write(to: root.appending(path: ".git/refs/heads/topic-\(i)")) }
        git("switch", "-qc", "feature")
        try commit("b", files: 1)
        git("pack-refs", "--all")
        let repo = try Repository(at: root, environment: .isolated)
        try #require(repo.branches(.local).count == 1000)
        let listing = try Benchmark.median { _ = try repo.branches(.local) }
        print(String(format: "switch ms list %.3f", listing))

        func measure(_ label: String, action: (Branch) throws -> Void) throws {
            let branches = try repo.branches(.local)
            let main = try #require(branches.first { $0.name == "main" })
            let feature = try #require(branches.first { $0.name == "feature" })
            try #require(main.tip != feature.tip)
            var samples: [Double] = []
            for i in 0..<18 {
                let target = i.isMultiple(of: 2) ? main : feature
                let elapsed = try Benchmark.time { try action(target) }
                try #require(repo.head() == .branch(name: target.name, tip: target.tip))
                if i >= 2 { samples.append(elapsed) }
            }
            try #require(repo.status().isClean)
            let sorted = samples.sorted()
            print(String(format: "switch ms %@ %.3f", label, (sorted[7] + sorted[8]) / 2))
        }
        try measure("1 selected") { try repo.switchBranch(to: $0) }
        try measure("1 name") { try repo.switchBranch(to: $0.name) }
        try measure("1 git") { git("switch", "-q", $0.name) }
        try commit("c", files: 100)
        try measure("100 selected") { try repo.switchBranch(to: $0) }
        try measure("100 git") { git("switch", "-q", $0.name) }
    }
}
