import Dispatch
import Foundation
import Synchronization

/// Spreads a loop over several cores.
enum Parallel {
    /// Threads worth using. Directory reads and file hashing stop getting faster well before
    /// every core is busy (the kernel serialises part of the work), so more would only add heat.
    static let width = max(1, min(ProcessInfo.processInfo.activeProcessorCount, 8))

    /// Calls `body` once for every item in `0..<count`, on up to `width` threads, and returns
    /// when all calls have. Items are claimed one at a time, so uneven items balance out.
    /// `worker` numbers the calling thread from 0: per-thread scratch can be indexed by it.
    ///
    /// `body` runs concurrently with itself: it may only write to what belongs to its item or
    /// to its worker. It runs with the caller's cancellation (see `Cancellation`), and once
    /// that is cancelled no further item starts and the call throws `GitError.cancelled`.
    /// An item may itself stop early once `Cancellation.isCancelled`: the call throws then too.
    /// - Parameter minimumPerWorker: how many items make another thread worth waking.
    static func forEach(
        _ count: Int, minimumPerWorker: Int = 1, _ body: (_ worker: Int, _ item: Int) -> Void
    ) throws(GitError) {
        let cancelled = Cancellation.withCurrentToken { token in
            _ = run(count, minimumPerWorker, token) { worker, item in
                if let token, token.isCancelled { return false }
                body(worker, item)
                return true
            }
            // Also when every item ran: one may have stopped early on seeing the cancellation.
            return token?.isCancelled ?? false
        }
        if cancelled { throw GitError.cancelled }
    }

    /// The results of `transform` for every item in `0..<count`, computed like `forEach` does.
    /// When items fail, every other one still runs and the first failure is thrown.
    static func map<Result>(
        _ count: Int, minimumPerWorker: Int = 1, _ transform: (_ item: Int) throws(GitError) -> Result
    ) throws(GitError) -> [Result] {
        var results = [Result?](repeating: nil, count: count)
        let failure = Mutex<GitError?>(nil)
        // Each item writes its own element, which is what makes the unsynchronised access safe.
        try results.withUnsafeMutableBufferPointer { (results) throws(GitError) in
            try forEach(count, minimumPerWorker: minimumPerWorker) { _, item in
                do throws(GitError) {
                    results[item] = try transform(item)
                } catch {
                    failure.withLock { $0 = $0 ?? error }
                }
            }
        }
        if let failure = failure.withLock({ $0 }) { throw failure }
        return results.compactMap { $0 }
    }

    /// Like `forEach`, for work too short to be worth stopping: it always runs every item.
    static func forEachToCompletion(
        _ count: Int, minimumPerWorker: Int = 1, _ body: (_ worker: Int, _ item: Int) -> Void
    ) {
        _ = run(count, minimumPerWorker, nil) { worker, item in
            body(worker, item)
            return true
        }
    }

    /// Calls `body` for items until it returns `false`; whether it never did.
    private static func run(
        _ count: Int, _ minimumPerWorker: Int, _ token: Cancellation.Token?,
        _ body: (_ worker: Int, _ item: Int) -> Bool
    ) -> Bool {
        let workers = min(width, count / max(minimumPerWorker, 1))
        guard workers > 1 else {
            for item in 0..<count where !body(0, item) { return false }
            return true
        }
        let next = Atomic<Int>(0)
        let stopped = Atomic<Bool>(false)
        withoutActuallyEscaping(body) { body in
            let body = Body(call: body)
            DispatchQueue.concurrentPerform(iterations: workers) { worker in
                Cancellation.adopting(token) {
                    while !stopped.load(ordering: .relaxed) {
                        let item = next.add(1, ordering: .relaxed).oldValue
                        guard item < count else { return }
                        if !body.call(worker, item) { stopped.store(true, ordering: .relaxed) }
                    }
                }
            }
        }
        return !stopped.load(ordering: .relaxed)
    }

    /// `@unchecked Sendable`: the closure is called from several threads at once, under the
    /// contract `forEach` documents, and never outlives the call.
    private struct Body: @unchecked Sendable {
        let call: (_ worker: Int, _ item: Int) -> Bool
    }
}
