import Synchronization

/// A cache with a byte budget, shared between threads.
///
/// It keeps two generations. What is added goes to the young one; when that has used half of the
/// budget it becomes the old one, and what was old is dropped. Recency is not tracked: that is
/// crude, but looking something up writes nothing, and what the cache holds (immutable objects) is
/// cheap to read again.
final class BoundedCache<Key: Hashable & Sendable, Value: Sendable>: Sendable {
    private struct Generations: Sendable {
        var young: [Key: Value] = [:]
        var old: [Key: Value] = [:]
        /// Cost of the values in `young`.
        var cost = 0
    }

    private let generations = Mutex(Generations())
    private let limit: Int

    init(limit: Int) {
        self.limit = limit
    }

    subscript(key: Key) -> Value? {
        generations.withLock { $0.young[key] ?? $0.old[key] }
    }

    func insert(_ value: Value, for key: Key, cost: Int) {
        guard cost <= limit / 4 else { return }
        // Freeing thousands of values takes a while: it happens after the lock is released.
        let dropped = generations.withLock { generations -> [Key: Value] in
            var dropped: [Key: Value] = [:]
            if generations.cost + cost > limit / 2 {
                dropped = generations.old
                generations.old = generations.young
                generations.young = [:]
                generations.cost = 0
            }
            if generations.young.updateValue(value, forKey: key) == nil { generations.cost += cost }
            return dropped
        }
        _ = dropped
    }

    /// Empties the cache and returns its memory.
    func removeAll() {
        generations.withLock { $0 = Generations() }
    }
}
