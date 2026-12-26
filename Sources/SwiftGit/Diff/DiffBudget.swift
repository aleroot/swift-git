import Synchronization

/// Keeps a diff that is computed in parallel within `DiffOptions.maximumDiffSize`.
///
/// Files count in their order: the first that takes the sum over the limit is left out, and so
/// is everything after it. Files done early only spare work on the later ones; they never
/// change which are left out.
final class DiffBudget: Sendable {
    private struct State {
        /// Size of each patch that is done.
        var sizes: [Int]
        /// The smallest number of files, from the first on, known to exceed the limit
        /// together; all of them while none are. It only ever goes down.
        var cutoff: Int
        /// Sum of the sizes before `cutoff`.
        var total = 0
    }

    private let limit: Int
    private let state: Mutex<State>

    init(limit: Int, count: Int) {
        self.limit = max(0, limit)
        state = Mutex(State(sizes: [Int](repeating: 0, count: count), cutoff: count))
    }

    /// Whether the files before `item` that are done already exceed the limit.
    func isSpent(before item: Int) -> Bool {
        state.withLock { $0.total > limit && item >= $0.cutoff }
    }

    func spend(_ size: Int, on item: Int) {
        state.withLock { state in
            state.sizes[item] = size
            guard item < state.cutoff else { return }
            state.total += size
            while state.total > limit, state.total - state.sizes[state.cutoff - 1] > limit {
                state.cutoff -= 1
                state.total -= state.sizes[state.cutoff]
            }
        }
    }

    /// The first file that does not fit, once every file is done or was skipped.
    var firstOmitted: Int {
        state.withLock { $0.total > limit ? $0.cutoff - 1 : $0.sizes.count }
    }
}
