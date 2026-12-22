// Shared helpers for the `Tests/Benchmarks` suite. Every benchmark suite is gated on
// `RUN_BENCHMARKS=1`, so these helpers only run when explicitly opted in:
//
//     RUN_BENCHMARKS=1 SWIFTGIT_BENCH_REPO=/path/to/repository swift test -c release --filter Benchmarks

import Foundation

enum Benchmark {
    static let isEnabled = ProcessInfo.processInfo.environment["RUN_BENCHMARKS"] == "1"

    /// The repository under measurement. It is only read.
    static let repository = ProcessInfo.processInfo.environment["SWIFTGIT_BENCH_REPO"]

    /// Wall-clock milliseconds of one call.
    static func time(_ block: () throws -> Void) rethrows -> Double {
        let start = DispatchTime.now().uptimeNanoseconds
        try block()
        return Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
    }

    /// Median wall-clock milliseconds of `block` over `iterations` runs, after `warmup` runs.
    static func median(iterations: Int = 15, warmup: Int = 2, _ block: () throws -> Void) rethrows -> Double {
        for _ in 0..<warmup { try block() }
        var times: [Double] = []
        for _ in 0..<iterations { times.append(try time(block)) }
        return times.sorted()[times.count / 2]
    }

    /// Median wall-clock milliseconds of `git <arguments>`, from spawn to exit, with its output
    /// discarded. The process is spawned directly, so no shell is timed.
    static func git(_ arguments: [String], in directory: String, iterations: Int = 15, warmup: Int = 2) -> Double {
        median(iterations: iterations, warmup: warmup) { run(arguments, in: directory) }
    }

    /// The git binary itself. `/usr/bin/git` on macOS is a launcher that looks the real one up
    /// on every start, which would be timed as git's work; `SWIFTGIT_BENCH_GIT` overrides.
    static let gitPath: String = {
        if let path = ProcessInfo.processInfo.environment["SWIFTGIT_BENCH_GIT"] { return path }
        let candidates = [
            "/Applications/Xcode.app/Contents/Developer/usr/bin/git",
            "/Library/Developer/CommandLineTools/usr/bin/git",
            "/opt/homebrew/bin/git", "/usr/local/bin/git", "/usr/bin/git",
        ]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) } ?? "/usr/bin/git"
    }()

    /// Runs git to completion; its output goes to `/dev/null`, or into `capture` when given.
    @discardableResult
    static func run(_ arguments: [String], in directory: String, capture: Bool = false) -> String {
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }

        var pipeEnds: [Int32] = [0, 0]
        if capture {
            pipe(&pipeEnds)
            posix_spawn_file_actions_adddup2(&actions, pipeEnds[1], 1)
            posix_spawn_file_actions_addclose(&actions, pipeEnds[0])
        } else {
            posix_spawn_file_actions_addopen(&actions, 1, "/dev/null", O_WRONLY, 0)
        }
        posix_spawn_file_actions_addopen(&actions, 2, "/dev/null", O_WRONLY, 0)

        // Optional locks would let `git status` rewrite the index of the measured repository.
        let environment = ["GIT_OPTIONAL_LOCKS=0", "GIT_CONFIG_NOSYSTEM=1", "LC_ALL=C", "HOME=\(NSHomeDirectory())"]
        let argv = [gitPath, "-C", directory, "--no-pager"] + arguments
        var cArguments: [UnsafeMutablePointer<CChar>?] = argv.map { strdup($0) } + [nil]
        var cEnvironment: [UnsafeMutablePointer<CChar>?] = environment.map { strdup($0) } + [nil]
        defer {
            for pointer in cArguments + cEnvironment { free(pointer) }
        }

        var pid: pid_t = 0
        guard posix_spawn(&pid, gitPath, &actions, nil, &cArguments, &cEnvironment) == 0 else { return "" }
        var output = Data()
        if capture {
            close(pipeEnds[1])
            let handle = FileHandle(fileDescriptor: pipeEnds[0], closeOnDealloc: true)
            output = handle.readDataToEndOfFile()
        }
        var status: Int32 = 0
        waitpid(pid, &status, 0)
        return String(decoding: output, as: UTF8.self)
    }

    /// Peak physical footprint of this process so far, in bytes.
    static var peakFootprint: Int {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? Int(info.ledger_phys_footprint_peak) : 0
    }

    /// Prints one row of a comparison: git's time, this library's on a repository that was
    /// just opened and on one that has answered before, and how many times faster each is.
    static func report(_ label: String, git: Double, first: Double, repeated: Double) {
        let name = label.padding(toLength: 46, withPad: " ", startingAt: 0)
        print(
            String(
                format: "  %@ %8.2f ms %9.2f ms %6.1fx %9.2f ms %7.1fx", name, git, first, git / first, repeated,
                git / repeated))
    }

    static func header(_ title: String) {
        print("\n=== \(title) ===")
        print(
            "  " + "".padding(toLength: 46, withPad: " ", startingAt: 0) + "        git  first call           repeated")
    }
}
