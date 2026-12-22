import Synchronization

/// A value computed on first use and then kept, safe to share between threads. Callers that
/// arrive while it is being computed wait for it.
final class Lazy<Value: Sendable>: Sendable {
    private let make: @Sendable () -> Value
    private let storage = Mutex<Value?>(nil)

    init(_ make: @escaping @Sendable () -> Value) {
        self.make = make
    }

    var value: Value {
        storage.withLock { storage in
            if let value = storage { return value }
            let value = make()
            storage = value
            return value
        }
    }
}
