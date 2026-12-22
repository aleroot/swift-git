import Foundation

/// Stops long calls when the Swift task that made them is cancelled.
///
/// The public API is synchronous: a call runs on its caller's thread, inside the caller's
/// task, so `Task.isCancelled` there reports the caller's cancellation. Work spread over other
/// threads by `Parallel` runs outside any task, so `Parallel` hands its workers the caller's
/// task through a thread-specific token, and `isCancelled` consults that first.
///
/// Long loops call `check()` at points where stopping leaves nothing half-done: between
/// directories, trees, files, chunks of a file and commits. Nothing is cached from work that
/// was cancelled: every cache stores only what a call finished computing, and the stat cache
/// checks once more before storing (see `WorkingTreeScanner`).
enum Cancellation {
    /// Whether the task this work belongs to has been cancelled; `false` outside any task.
    static var isCancelled: Bool {
        if let token = pthread_getspecific(tokenKey) {
            return Unmanaged<Token>.fromOpaque(token).takeUnretainedValue().isCancelled
        }
        return Task.isCancelled
    }

    /// Throws `GitError.cancelled` once the task this work belongs to has been cancelled.
    @inline(__always)
    static func check() throws(GitError) {
        if isCancelled { throw GitError.cancelled }
    }

    /// Runs one public operation: it fails with `GitError.cancelled`, rather than with whatever
    /// error or result the interrupted work produced, whenever the task was cancelled before it
    /// returned. Work that swallows errors (an optional submodule, a damaged pack recovered
    /// from elsewhere) may have seen the cancellation as an ordinary failure: its result is
    /// never returned.
    static func run<Result>(_ body: () throws(GitError) -> Result) throws(GitError) -> Result {
        try check()
        let result: Result
        do {
            result = try body()
        } catch {
            throw isCancelled ? GitError.cancelled : error
        }
        try check()
        return result
    }

    /// Calls `body` with the token the current work answers to, for other threads to adopt;
    /// `nil` when nothing can cancel it.
    static func withCurrentToken<Result>(_ body: (Token?) -> Result) -> Result {
        if let token = pthread_getspecific(tokenKey) {
            return body(Unmanaged<Token>.fromOpaque(token).takeUnretainedValue())
        }
        return withUnsafeCurrentTask { task in body(task.map(Token.init)) }
    }

    /// Makes `token` the one `isCancelled` consults on this thread while `body` runs.
    static func adopting<Result>(_ token: Token?, _ body: () -> Result) -> Result {
        guard let token else { return body() }
        let previous = pthread_getspecific(tokenKey)
        pthread_setspecific(tokenKey, Unmanaged.passUnretained(token).toOpaque())
        defer { pthread_setspecific(tokenKey, previous) }
        return body()
    }

    /// The task a piece of work answers to, readable from any thread.
    ///
    /// `@unchecked Sendable`: a token is only created inside `withUnsafeCurrentTask`, for the
    /// length of a call made from that task, so the task outlives every thread that reads it,
    /// and reading whether a task is cancelled is an atomic load of its status.
    final class Token: @unchecked Sendable {
        private let task: UnsafeCurrentTask

        fileprivate init(_ task: UnsafeCurrentTask) {
            self.task = task
        }

        var isCancelled: Bool { task.isCancelled }
    }

    private static let tokenKey: pthread_key_t = {
        var key = pthread_key_t()
        pthread_key_create(&key, nil)
        return key
    }()
}

/// Checks for cancellation once every `stride` steps of a loop whose steps are too cheap to
/// check each time.
struct CancellationCheckpoint {
    private var remaining: Int
    private let stride: Int

    init(every stride: Int = 16) {
        self.stride = stride
        remaining = stride
    }

    @inline(__always)
    mutating func step() throws(GitError) {
        remaining -= 1
        guard remaining <= 0 else { return }
        remaining = stride
        try Cancellation.check()
    }
}
