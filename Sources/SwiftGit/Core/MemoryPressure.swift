import Dispatch
import Synchronization

/// Process-wide registry of cache purgers, run when the system reports memory pressure.
///
/// Everything the library caches can be read again from the repository, so under pressure all
/// of it is given back: on a phone that is the difference between a slower next call and the
/// app being terminated.
final class MemoryPressureRelief: Sendable {
    static let shared = MemoryPressureRelief()

    private let purgers = Mutex<[UInt64: @Sendable () -> Void]>([:])
    private let nextID = Atomic<UInt64>(0)
    private let source: any DispatchSourceMemoryPressure

    private init() {
        source = DispatchSource.makeMemoryPressureSource(
            eventMask: [.warning, .critical], queue: .global(qos: .utility))
        source.setEventHandler { MemoryPressureRelief.shared.purgeAll() }
        source.activate()
    }

    /// Registers `purge`; it runs on every memory pressure event until `unregister(_:)`.
    func register(_ purge: @escaping @Sendable () -> Void) -> UInt64 {
        let id = nextID.add(1, ordering: .relaxed).newValue
        purgers.withLock { $0[id] = purge }
        return id
    }

    func unregister(_ id: UInt64) {
        _ = purgers.withLock { $0.removeValue(forKey: id) }
    }

    /// Runs every registered purger.
    func purgeAll() {
        let all = purgers.withLock { Array($0.values) }
        for purge in all { purge() }
    }
}
