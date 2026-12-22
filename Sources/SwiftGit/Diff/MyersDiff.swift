/// Myers' O(ND) difference algorithm in its linear-space, divide-and-conquer form, the
/// algorithm behind `diff` and git's default. Works on interned line identifiers.
///
/// The search loops are where a large diff spends its time, and the only code here that skips
/// bounds checks in optimised builds: every position they use lies in the box being compared.
///
/// One value holds the state of one comparison. It owns its working arrays, which the search
/// loops read and write millions of times, and cannot be copied.
struct MyersDiff: ~Copyable {
    private let old: OwnedBuffer<UInt32>
    private let new: OwnedBuffer<UInt32>
    private var oldChanged: OwnedBuffer<Bool>
    private var newChanged: OwnedBuffer<Bool>
    /// Furthest-reaching x per diagonal, for the forward and backward searches.
    private var forward: Frontier
    private var backward: Frontier
    /// Search depth after which a good-enough split is taken instead of the optimal one.
    /// A change of up to about twice this many lines is found in its shortest form; beyond
    /// that the time stays bounded and the result stays correct, if somewhat longer. The
    /// floor of 256 is where git stops insisting too: on the 4,800 files that changed over
    /// 5,000 commits of git's own history it yields as many changed lines as `git diff`
    /// does (0.01% more).
    private let maximumCost: Int

    /// One value per diagonal. Diagonals are numbered from minus the length of the new
    /// sequence to the length of the old one, with room for one more at either end.
    private struct Frontier: ~Copyable {
        private var values: OwnedBuffer<Int>
        private let origin: Int

        init(oldCount: Int, newCount: Int) {
            values = OwnedBuffer(repeating: 0, count: oldCount + newCount + 3)
            origin = newCount + 1
        }

        subscript(diagonal: Int) -> Int {
            @inline(__always) get { values[unchecked: origin + diagonal] }
            @inline(__always) set { values[unchecked: origin + diagonal] = newValue }
        }
    }

    /// Which elements of each sequence are not part of the common subsequence.
    /// - Parameters:
    ///   - old, new: small identifiers, equal elements having equal identifiers.
    ///   - identifierCount: one more than the largest identifier.
    static func changes(old: [UInt32], new: [UInt32], identifierCount: Int) -> (old: [Bool], new: [Bool]) {
        // Elements that occur on one side only can never match: set them aside
        // first. Unrelated inputs then cost almost nothing, and the result is unchanged.
        var presence = [UInt8](repeating: 0, count: identifierCount)
        for identifier in old { presence[Int(identifier)] |= 1 }
        for identifier in new { presence[Int(identifier)] |= 2 }
        let oldPositions = old.indices.filter { presence[Int(old[$0])] == 3 }
        let newPositions = new.indices.filter { presence[Int(new[$0])] == 3 }

        var diff = MyersDiff(old: old, oldPositions, new: new, newPositions)
        diff.compare(0, oldPositions.count, 0, newPositions.count)

        var oldChanged = [Bool](repeating: true, count: old.count)
        var newChanged = [Bool](repeating: true, count: new.count)
        for (index, position) in oldPositions.enumerated() { oldChanged[position] = diff.oldChanged[index] }
        for (index, position) in newPositions.enumerated() { newChanged[position] = diff.newChanged[index] }
        slideDown(&oldChanged, old)
        slideDown(&newChanged, new)
        return (oldChanged, newChanged)
    }

    private init(old: [UInt32], _ oldPositions: [Int], new: [UInt32], _ newPositions: [Int]) {
        func kept(_ sequence: [UInt32], _ positions: [Int]) -> OwnedBuffer<UInt32> {
            var kept = OwnedBuffer<UInt32>(minimumCapacity: positions.count)
            for position in positions { kept.append(sequence[position]) }
            return kept
        }
        self.old = kept(old, oldPositions)
        self.new = kept(new, newPositions)
        oldChanged = OwnedBuffer(repeating: false, count: oldPositions.count)
        newChanged = OwnedBuffer(repeating: false, count: newPositions.count)
        forward = Frontier(oldCount: oldPositions.count, newCount: newPositions.count)
        backward = Frontier(oldCount: oldPositions.count, newCount: newPositions.count)
        maximumCost = max(256, Int(Double(oldPositions.count + newPositions.count + 3).squareRoot()))
    }

    private mutating func compare(_ oldStart: Int, _ oldLimit: Int, _ newStart: Int, _ newLimit: Int) {
        var oldLow = oldStart, oldHigh = oldLimit, newLow = newStart, newHigh = newLimit
        // Each round finds one point on the edit path, recurses into the smaller half
        // and continues with the larger one: the stack stays logarithmic.
        while true {
            while oldLow < oldHigh, newLow < newHigh, old[unchecked: oldLow] == new[unchecked: newLow] {
                oldLow += 1
                newLow += 1
            }
            while oldLow < oldHigh, newLow < newHigh, old[unchecked: oldHigh - 1] == new[unchecked: newHigh - 1] {
                oldHigh -= 1
                newHigh -= 1
            }

            if oldLow == oldHigh {
                for index in newLow..<newHigh { newChanged[index] = true }
                return
            }
            if newLow == newHigh {
                for index in oldLow..<oldHigh { oldChanged[index] = true }
                return
            }
            let (x, y) = split(oldLow, oldHigh, newLow, newHigh)
            let isInside = x >= oldLow && x <= oldHigh && y >= newLow && y <= newHigh
            let isCorner = (x == oldLow && y == newLow) || (x == oldHigh && y == newHigh)
            guard isInside, !isCorner else {
                // Cannot divide further: report the whole box as replaced.
                for index in oldLow..<oldHigh { oldChanged[index] = true }
                for index in newLow..<newHigh { newChanged[index] = true }
                return
            }
            if (x - oldLow) + (y - newLow) < (oldHigh - x) + (newHigh - y) {
                compare(oldLow, x, newLow, y)
                oldLow = x
                newLow = y
            } else {
                compare(x, oldHigh, y, newHigh)
                oldHigh = x
                newHigh = y
            }
        }
    }

    /// Finds a point on an optimal (or, past `maximumCost`, a far-reaching) edit
    /// path by searching from both corners of the box until the searches meet.
    private mutating func split(_ oldLow: Int, _ oldHigh: Int, _ newLow: Int, _ newHigh: Int) -> (Int, Int) {
        let minimumDiagonal = oldLow - newHigh
        let maximumDiagonal = oldHigh - newLow
        let forwardMiddle = oldLow - newLow
        let backwardMiddle = oldHigh - newHigh
        let isOdd = (forwardMiddle - backwardMiddle) & 1 != 0
        var forwardMin = forwardMiddle, forwardMax = forwardMiddle
        var backwardMin = backwardMiddle, backwardMax = backwardMiddle
        forward[forwardMiddle] = oldLow
        backward[backwardMiddle] = oldHigh

        var cost = 1
        while true {
            if forwardMin > minimumDiagonal {
                forwardMin -= 1
                forward[forwardMin - 1] = -1
            } else {
                forwardMin += 1
            }
            if forwardMax < maximumDiagonal {
                forwardMax += 1
                forward[forwardMax + 1] = -1
            } else {
                forwardMax -= 1
            }
            var diagonal = forwardMax
            while diagonal >= forwardMin {
                let below = forward[diagonal - 1], above = forward[diagonal + 1]
                var x = below >= above ? below + 1 : above
                var y = x - diagonal
                while x < oldHigh, y < newHigh, old[unchecked: x] == new[unchecked: y] {
                    x += 1
                    y += 1
                }
                forward[diagonal] = x
                if isOdd, backwardMin <= diagonal, diagonal <= backwardMax, backward[diagonal] <= x {
                    return (x, y)
                }
                diagonal -= 2
            }

            if backwardMin > minimumDiagonal {
                backwardMin -= 1
                backward[backwardMin - 1] = Int.max
            } else {
                backwardMin += 1
            }
            if backwardMax < maximumDiagonal {
                backwardMax += 1
                backward[backwardMax + 1] = Int.max
            } else {
                backwardMax -= 1
            }
            diagonal = backwardMax
            while diagonal >= backwardMin {
                let below = backward[diagonal - 1], above = backward[diagonal + 1]
                var x = below < above ? below : above - 1
                var y = x - diagonal
                while x > oldLow, y > newLow, old[unchecked: x - 1] == new[unchecked: y - 1] {
                    x -= 1
                    y -= 1
                }
                backward[diagonal] = x
                if !isOdd, forwardMin <= diagonal, diagonal <= forwardMax, x <= forward[diagonal] {
                    return (x, y)
                }
                diagonal -= 2
            }

            if cost >= maximumCost {
                // Too expensive to be exact: cut at whichever search got furthest.
                var forwardBest = -1, forwardX = -1
                diagonal = forwardMax
                while diagonal >= forwardMin {
                    var x = min(forward[diagonal], oldHigh)
                    var y = x - diagonal
                    if y > newHigh {
                        x = newHigh + diagonal
                        y = newHigh
                    }
                    if forwardBest < x + y {
                        forwardBest = x + y
                        forwardX = x
                    }
                    diagonal -= 2
                }
                var backwardBest = Int.max, backwardX = Int.max
                diagonal = backwardMax
                while diagonal >= backwardMin {
                    var x = max(backward[diagonal], oldLow)
                    var y = x - diagonal
                    if y < newLow {
                        x = newLow + diagonal
                        y = newLow
                    }
                    if x + y < backwardBest {
                        backwardBest = x + y
                        backwardX = x
                    }
                    diagonal -= 2
                }
                if (oldHigh + newHigh) - backwardBest < forwardBest - (oldLow + newLow) {
                    return (forwardX, forwardBest - forwardX)
                }
                return (backwardX, backwardBest - backwardX)
            }
            cost += 1
        }
    }

    /// Moves each run of changes as far down as it can go without altering the
    /// result, so that e.g. an added function is shown with its own closing
    /// brace rather than the previous one's.
    private static func slideDown(_ changed: inout [Bool], _ lines: [UInt32]) {
        var index = 0
        while index < lines.count {
            guard changed[index] else {
                index += 1
                continue
            }
            var start = index
            var end = index
            while end < lines.count, changed[end] { end += 1 }
            while end < lines.count, lines[start] == lines[end] {
                changed[start] = false
                changed[end] = true
                start += 1
                end += 1
                while end < lines.count, changed[end] { end += 1 }
            }
            index = end
        }
    }
}
