#if canImport(Darwin)
    import Darwin
#endif

/// Recursion over repository data checks the remaining native stack before going one level
/// deeper, so a tree nested pathologically deep raises a `GitError` instead of overflowing
/// the stack.
///
/// A fixed depth limit cannot be both permissive and safe: the main thread has 8 MB of stack,
/// Swift concurrency and secondary threads have 512 KB, and unoptimised builds use far larger
/// frames.
enum StackGuard {
    /// Stack left free for the work below the deepest checked level and for the caller.
    static let reserve = 96 * 1024

    /// Whether at least `reserve` bytes of stack remain on the current thread.
    @inline(__always)
    static var hasRoom: Bool {
        #if canImport(Darwin)
            let thread = pthread_self()
            let top = UInt(bitPattern: pthread_get_stackaddr_np(thread))
            let size = UInt(pthread_get_stacksize_np(thread))
            var marker: UInt8 = 0
            let current = withUnsafeMutablePointer(to: &marker) { UInt(bitPattern: $0) }
            return current &- (top &- size) > UInt(reserve)
        #else
            return true
        #endif
    }

    @inline(__always)
    static func check() throws(GitError) {
        guard hasRoom else { throw .unsupported("directories nested deeper than the thread's stack allows") }
    }
}
