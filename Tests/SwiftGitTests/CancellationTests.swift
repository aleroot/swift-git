import Foundation
import Testing

@testable import SwiftGit

/// Cancelling the task that made a call stops the call promptly with `GitError.cancelled`, never
/// with a partial result, and leaves the repository's caches as correct as before.
@Suite(.serialized) struct CancellationTests {
    // MARK: Mechanism

    @Test func callsFromACancelledTaskThrowAtOnce() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        try fixture.populate()
        try fixture.write("README.md", "# Changed\n")
        let repository = try fixture.openIsolated()
        let head = try repository.resolve("HEAD")
        let first = try repository.resolve("HEAD~3")

        let errors = await Task.detached { () -> [GitError?] in
            withUnsafeCurrentTask { $0?.cancel() }
            func error(_ body: () throws(GitError) -> some Any) -> GitError? {
                do throws(GitError) {
                    _ = try body()
                    return nil
                } catch {
                    return error
                }
            }
            return [
                error { () throws(GitError) in try repository.status() },
                error { () throws(GitError) in try repository.unstagedChanges(forTrackedPaths: ["README.md"]) },
                error { () throws(GitError) in try repository.diff(for: []) },
                error { () throws(GitError) in try repository.changes(.workingTree()) },
                error { () throws(GitError) in try repository.diff(.workingTree()) },
                error { () throws(GitError) in try repository.diff(.commit(head)) },
                error { () throws(GitError) in try repository.log() },
                error { () throws(GitError) in try repository.log(path: "big.txt") },
                error { () throws(GitError) in try repository.mergeBase(head, first) },
                error { () throws(GitError) in try repository.aheadBehind(local: head, upstream: first) },
            ]
        }.value
        #expect(errors.allSatisfy { $0 == .cancelled }, "\(errors)")
        // Quick lookups are not cancellable: they finish in microseconds.
        #expect(try repository.status().entries.map(\.path) == ["README.md"])
    }

    @Test func parallelLoopStopsOnceCancelled() async {
        let calls = Counter()
        let error = await Task.detached { () -> GitError? in
            withUnsafeCurrentTask { task in
                do throws(GitError) {
                    try Parallel.forEach(100_000) { _, item in
                        _ = calls.next()
                        if item == 1_000 { task?.cancel() }
                    }
                    return nil
                } catch {
                    return error
                }
            }
        }.value
        #expect(error == .cancelled)
        // Items already claimed when the task was cancelled may still run; no later one does.
        #expect(calls.peek() < 1_100)
    }

    @Test func itemThatStopsEarlyFailsTheLoop() async {
        let error = await Task.detached { () -> GitError? in
            withUnsafeCurrentTask { task in
                do throws(GitError) {
                    // The last item notices the cancellation itself, after every item was claimed.
                    try Parallel.forEach(8) { _, item in
                        if item == 7 { task?.cancel() }
                    }
                    return nil
                } catch {
                    return error
                }
            }
        }.value
        #expect(error == .cancelled)
    }

    @Test func workOutsideAnyTaskRunsToTheEnd() throws {
        let calls = Counter()
        let done = DispatchSemaphore(value: 0)
        Thread {
            try? Parallel.forEach(1_000) { _, _ in _ = calls.next() }
            done.signal()
        }.start()
        done.wait()
        #expect(calls.peek() == 1_000)
    }

    @Test func checkpointChecksEveryStride() async {
        let steps = await Task.detached { () -> Int in
            withUnsafeCurrentTask { $0?.cancel() }
            var checkpoint = CancellationCheckpoint(every: 16)
            var steps = 0
            do throws(GitError) {
                while steps < 1_000 {
                    steps += 1
                    try checkpoint.step()
                }
            } catch {}
            return steps
        }.value
        #expect(steps == 16)
    }

    // MARK: Real work

    /// A working tree an agent might leave behind: many edited files, some moved, some new.
    private static func busyFixture() throws -> Fixture {
        let fixture = try Fixture()
        let body = (1...60).map { "line \($0) of a source file that an agent is busy rewriting" }
        for directory in 0..<16 {
            for file in 0..<50 {
                try fixture.write(
                    "module\(directory)/file\(file).swift",
                    "// \(directory)/\(file)\n" + body.joined(separator: "\n") + "\n")
            }
        }
        try fixture.commit("initial")
        for directory in 0..<16 {
            for file in [1, 3, 5] {
                let content = try String(
                    contentsOfFile: fixture.path + "/module\(directory)/file\(file).swift", encoding: .utf8)
                try fixture.remove("module\(directory)/file\(file).swift")
                try fixture.write("moved\(directory)/renamed\(file).swift", content + "// moved\n")
            }
        }
        try fixture.git("add", "-A")
        for directory in 0..<16 {
            for file in stride(from: 0, to: 50, by: 2) {
                try fixture.write(
                    "module\(directory)/file\(file).swift",
                    "// \(directory)/\(file) edited\n" + body.dropLast(3).joined(separator: "\n") + "\n")
            }
            try fixture.write("module\(directory)/new.swift", "let added = \(directory)\n")
        }
        return fixture
    }

    private enum Outcome<Value: Sendable & Equatable>: Sendable {
        case finished(Value)
        case cancelled(latency: Duration)
        case failed(GitError)
    }

    /// Starts `body` in a task, cancels the task after `delay`, and reports what came of it.
    private static func cancel<Value: Sendable & Equatable>(
        after delay: Duration, _ body: @escaping @Sendable () throws(GitError) -> Value
    ) async -> Outcome<Value> {
        let task = Task.detached { () -> Result<Value, GitError> in
            Result { () throws(GitError) in try body() }
        }
        if delay > .zero { try? await Task.sleep(for: delay) }
        let clock = ContinuousClock()
        let cancelledAt = clock.now
        task.cancel()
        switch await task.value {
        case .success(let value): return .finished(value)
        case .failure(.cancelled): return .cancelled(latency: clock.now - cancelledAt)
        case .failure(let error): return .failed(error)
        }
    }

    /// Cancels `operation` at moments spread over the time it takes, on a repository whose
    /// caches are emptied before each attempt: each attempt must end cancelled or with the
    /// right answer, and the next uncancelled call must still give the right answer.
    private static func cancelThroughout<Value: Sendable & Equatable>(
        _ repository: Repository, expected: Value, attempts: Int = 16,
        _ operation: @escaping @Sendable () throws(GitError) -> Value
    ) async throws -> (cancelled: Int, slowest: Duration) {
        repository.purgeCaches()
        let clock = ContinuousClock()
        let start = clock.now
        #expect(try operation() == expected)
        let duration = clock.now - start

        var cancelled = 0
        var slowest = Duration.zero
        for attempt in 0..<attempts {
            repository.purgeCaches()
            switch await cancel(after: duration * attempt / attempts, operation) {
            case .finished(let value):
                #expect(value == expected, "attempt \(attempt) finished with a different result")
            case .cancelled(let latency):
                cancelled += 1
                slowest = max(slowest, latency)
            case .failed(let error):
                Issue.record("attempt \(attempt) failed: \(error)")
            }
            #expect(try operation() == expected, "attempt \(attempt) left a wrong cache entry behind")
        }
        return (cancelled, slowest)
    }

    @Test func cancellingAtAnyMoment() async throws {
        let fixture = try Self.busyFixture()
        defer { fixture.cleanUp() }
        let repository = try fixture.openIsolated()
        let status = try fixture.openIsolated().status()
        #expect(
            status.porcelain.sorted()
                == (try fixture.git("status", "--porcelain=v1", "--untracked-files=all").lines.sorted()))
        #expect(status.entries.contains { $0.staged?.kind == .renamed })
        let diff = try fixture.openIsolated().diff(.workingTree()).unifiedText

        let statusRun = try await Self.cancelThroughout(repository, expected: status) { () throws(GitError) in
            try repository.status()
        }
        let diffRun = try await Self.cancelThroughout(repository, expected: diff) { () throws(GitError) in
            try repository.diff(.workingTree()).unifiedText
        }
        for (name, run) in [("status", statusRun), ("diff", diffRun)] {
            #expect(run.cancelled > 0, "\(name) was never cancelled")
            #expect(run.slowest < .milliseconds(100), "\(name) took \(run.slowest) to stop")
        }
    }

    @Test func cancellingOneReaderLeavesTheOthersAlone() async throws {
        let fixture = try Self.busyFixture()
        defer { fixture.cleanUp() }
        let repository = try fixture.openIsolated()
        let expected = try fixture.openIsolated().status()

        for delay in [Duration.zero, .milliseconds(1), .milliseconds(5)] {
            repository.purgeCaches()
            let tasks = (0..<8).map { _ in
                Task.detached { () -> Result<Status, GitError> in
                    Result { () throws(GitError) in try repository.status() }
                }
            }
            if delay > .zero { try await Task.sleep(for: delay) }
            for task in tasks.enumerated() where task.offset.isMultiple(of: 2) { task.element.cancel() }
            for (position, task) in tasks.enumerated() {
                switch await task.value {
                case .success(let status): #expect(status == expected, "reader \(position)")
                case .failure(let error):
                    #expect(error == .cancelled && position.isMultiple(of: 2), "reader \(position): \(error)")
                }
            }
            #expect(try repository.status() == expected)
        }
    }

    // MARK: Real repositories

    /// How quickly the slow operations stop on a real repository, cold and warm.
    @Test(.enabled(if: !RealRepositoryTests.paths.isEmpty), arguments: RealRepositoryTests.paths)
    func realRepositoryStopsPromptly(path: String) async throws {
        let repository = try Repository(at: URL(fileURLWithPath: path))
        let operations: [(String, @Sendable () throws(GitError) -> Int)] = [
            ("status", { () throws(GitError) in try repository.status().entries.count }),
            ("diff", { () throws(GitError) in try repository.diff(.workingTree()).patches.count }),
            ("log", { () throws(GitError) in try repository.log().count }),
        ]
        for (name, operation) in operations {
            let expected = try operation()
            let (cancelled, slowest) = try await Self.cancelThroughout(
                repository, expected: expected, attempts: 8, operation)
            #expect(slowest < .milliseconds(100), "\(name) took \(slowest) to stop")
            print("\(name): \(cancelled) of 8 attempts cancelled, slowest stop \(slowest)")
        }
    }
}
