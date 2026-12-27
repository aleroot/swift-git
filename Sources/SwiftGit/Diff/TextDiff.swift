import Foundation

/// Turns two versions of a text file into unified-diff hunks.
///
/// Most edits touch a small part of a file, so the lines both versions start and end with are
/// set aside by comparing bytes, and only what lies between is split into lines, interned and
/// handed to the diff algorithm. Lines keep their terminator, so a final line with and without
/// a trailing newline are different lines, as in git. Text is decoded only for the lines that
/// end up in a hunk.
enum TextDiff {
    /// Git's heuristic: content with a NUL byte near the start is binary.
    static func isBinary(_ bytes: [UInt8]) -> Bool {
        bytes.span.extracting(first: 8000).firstIndex(of: 0) != nil
    }

    static func exceedsLineLimit(_ bytes: [UInt8], _ limit: Int) -> Bool {
        guard bytes.count > limit else { return false }
        var remaining = max(0, limit)
        for byte in bytes where byte == 0x0A {
            guard remaining > 0 else { return true }
            remaining -= 1
        }
        return remaining == 0 && !bytes.isEmpty && bytes.last != 0x0A
    }

    static func hunks(old: [UInt8], new: [UInt8], context: Int) -> [Hunk] {
        old.withUnsafeBytes { old in
            new.withUnsafeBytes { new in
                hunks(old: old, new: new, context: min(max(context, 0), max(old.count, new.count)))
            }
        }
    }

    static func counts(old: [UInt8], new: [UInt8]) -> (additions: Int, deletions: Int) {
        old.withUnsafeBytes { old in
            new.withUnsafeBytes { new in
                let prefix = commonPrefix(old, new)
                let suffix = commonSuffix(old, new, after: prefix)
                let a = LineTable(old, range: prefix..<(old.count - suffix), context: 0)
                let b = LineTable(new, range: prefix..<(new.count - suffix), context: 0)
                guard let (left, right) = LineInterner.identifiers(old: a, new: b) else {
                    return (b.changeable.count, a.changeable.count)
                }
                let changes = MyersDiff.changes(
                    old: left, new: right, identifierCount: min(left.count, right.count) + 1)
                return (changes.new.count(where: { $0 }), changes.old.count(where: { $0 }))
            }
        }
    }

    private static func hunks(old: UnsafeRawBufferPointer, new: UnsafeRawBufferPointer, context: Int) -> [Hunk] {
        // Whole lines that both versions start with, and end with.
        let prefix = commonPrefix(old, new)
        let suffix = commonSuffix(old, new, after: prefix)
        let oldMiddle = prefix..<(old.count - suffix)
        let newMiddle = prefix..<(new.count - suffix)
        guard !oldMiddle.isEmpty || !newMiddle.isEmpty else { return [] }

        let oldLines = LineTable(old, range: oldMiddle, context: context)
        let newLines = LineTable(new, range: newMiddle, context: context)
        let oldCount = oldLines.changeable.count, newCount = newLines.changeable.count
        var hunks: [Hunk] = []
        var builder = HunkBuilder(old: oldLines, new: newLines, context: context)
        // No common lines in the middle means one replacement, including pure inserts and deletes.
        guard let (oldIDs, newIDs) = LineInterner.identifiers(old: oldLines, new: newLines) else {
            builder.add(deletions: 0..<oldCount, additions: 0..<newCount, into: &hunks)
            builder.finish(into: &hunks)
            return hunks
        }

        let (oldChanged, newChanged) = MyersDiff.changes(
            old: oldIDs, new: newIDs, identifierCount: min(oldCount, newCount) + 1)

        // Walk both sides in step. A change is a run of deletions followed by a run of
        // additions; changes whose context would touch or overlap share a hunk.
        var oldIndex = 0, newIndex = 0
        while oldIndex < oldCount || newIndex < newCount {
            if (oldIndex < oldCount && oldChanged[oldIndex]) || (newIndex < newCount && newChanged[newIndex]) {
                let oldStart = oldIndex, newStart = newIndex
                while oldIndex < oldCount, oldChanged[oldIndex] { oldIndex += 1 }
                while newIndex < newCount, newChanged[newIndex] { newIndex += 1 }
                builder.add(deletions: oldStart..<oldIndex, additions: newStart..<newIndex, into: &hunks)
            } else {
                oldIndex += 1
                newIndex += 1
            }
        }
        builder.finish(into: &hunks)
        return hunks
    }

    /// Length of the longest run of whole lines both buffers start with.
    private static func commonPrefix(_ old: UnsafeRawBufferPointer, _ new: UnsafeRawBufferPointer) -> Int {
        let limit = min(old.count, new.count)
        var index = 0
        while index + 8 <= limit,
            old.loadUnaligned(fromByteOffset: index, as: UInt64.self)
                == new.loadUnaligned(fromByteOffset: index, as: UInt64.self)
        {
            index += 8
        }
        while index < limit, old[index] == new[index] { index += 1 }
        // Identical buffers are common to their very end, whether or not a newline ends them.
        if index == old.count, index == new.count { return index }
        while index > 0, old[index - 1] != 0x0A { index -= 1 }
        return index
    }

    /// Length of the longest run of whole lines both buffers end with, not reaching into the
    /// first `prefix` bytes of either.
    private static func commonSuffix(
        _ old: UnsafeRawBufferPointer, _ new: UnsafeRawBufferPointer, after prefix: Int
    ) -> Int {
        let limit = min(old.count, new.count) - prefix
        var length = 0
        while length + 8 <= limit,
            old.loadUnaligned(fromByteOffset: old.count - length - 8, as: UInt64.self)
                == new.loadUnaligned(fromByteOffset: new.count - length - 8, as: UInt64.self)
        {
            length += 8
        }
        while length < limit, old[old.count - length - 1] == new[new.count - length - 1] { length += 1 }
        // The run has to start at the start of a line in both buffers. Where it does not,
        // it is cut back to the first line that starts inside it.
        func startsLine(_ buffer: UnsafeRawBufferPointer) -> Bool {
            let start = buffer.count - length
            return start == 0 || buffer[start - 1] == 0x0A
        }
        if length > 0, !(startsLine(old) && startsLine(new)) {
            let start = old.count - length
            guard let newline = memchr(old.baseAddress.unsafelyUnwrapped + start, 0x0A, length) else { return 0 }
            length = old.count - (old.baseAddress.unsafelyUnwrapped.distance(to: UnsafeRawPointer(newline)) + 1)
        }
        return length
    }
}

/// The lines of one version that a diff can touch: the ones that may differ, and up to
/// `context` unchanged lines on either side of them for hunks to show.
private struct LineTable {
    let bytes: UnsafeRawBufferPointer
    /// Offsets where lines start, with one more entry for the end of the last line.
    private(set) var starts: [Int] = []
    /// The positions in `starts` of the lines between the common prefix and suffix.
    private(set) var changeable: Range<Int> = 0..<0
    /// Zero-based number, in the file, of the first line in `starts`.
    private(set) var firstLine = 0

    init(_ bytes: UnsafeRawBufferPointer, range: Range<Int>, context: Int) {
        self.bytes = bytes
        guard let base = bytes.baseAddress else {
            starts = [0]
            return
        }
        // Lines of the common prefix, counted, and the last few of them kept as context.
        var leading: [Int] = []
        var position = range.lowerBound
        var prefixLines = 0
        while position > 0 {
            var start = position - 1
            while start > 0, base.load(fromByteOffset: start - 1, as: UInt8.self) != 0x0A { start -= 1 }
            if leading.count < context {
                leading.append(start)
            } else {
                // Only their number matters from here on.
                prefixLines = Self.lineCount(UnsafeRawBufferPointer(rebasing: bytes[..<position]))
                break
            }
            position = start
        }
        firstLine = prefixLines
        starts = leading.reversed()

        let first = starts.count
        position = range.lowerBound
        while position < range.upperBound {
            starts.append(position)
            let rest = range.upperBound - position
            position =
                memchr(base + position, 0x0A, rest).map { base.distance(to: UnsafeRawPointer($0)) + 1 }
                ?? range.upperBound
        }
        changeable = first..<starts.count

        // The first few lines of the common suffix.
        position = range.upperBound
        var trailing = 0
        while position < bytes.count, trailing < context {
            starts.append(position)
            let rest = bytes.count - position
            position =
                memchr(base + position, 0x0A, rest).map { base.distance(to: UnsafeRawPointer($0)) + 1 } ?? bytes.count
            trailing += 1
        }
        starts.append(position)
    }

    /// Number of lines in `bytes`, a last line without a newline included.
    private static func lineCount(_ bytes: UnsafeRawBufferPointer) -> Int {
        guard let base = bytes.baseAddress else { return 0 }
        var count = 0
        var position = 0
        while position < bytes.count, let newline = memchr(base + position, 0x0A, bytes.count - position) {
            count += 1
            position = base.distance(to: UnsafeRawPointer(newline)) + 1
        }
        return position < bytes.count ? count + 1 : count
    }

    @inline(__always)
    func line(_ index: Int) -> UnsafeRawBufferPointer {
        UnsafeRawBufferPointer(rebasing: bytes[starts[index]..<starts[index + 1]])
    }

    /// How many lines the table holds.
    var count: Int { starts.count - 1 }

    func hasNewline(_ line: Int) -> Bool {
        starts[line + 1] > starts[line] && bytes[starts[line + 1] - 1] == 0x0A
    }

    /// Content of a line, without its terminator.
    func text(_ line: Int) -> String {
        let end = hasNewline(line) ? starts[line + 1] - 1 : starts[line + 1]
        return String(decoding: UnsafeRawBufferPointer(rebasing: bytes[starts[line]..<end]), as: UTF8.self)
    }
}

/// Index only the smaller middle. Its first occurrence of each line gives the line
/// its one-based ID. A line missing from that side can never match, so all misses
/// share ID zero. Even when sliding a run, Myers only compares with unchanged lines.
private enum LineInterner {
    static func identifiers(old: LineTable, new: LineTable) -> ([UInt32], [UInt32])? {
        guard !old.changeable.isEmpty, !new.changeable.isEmpty else { return nil }
        if old.changeable.count <= new.changeable.count {
            return match(index: old, against: new)
        }
        guard let (newIDs, oldIDs) = match(index: new, against: old) else { return nil }
        return (oldIDs, newIDs)
    }

    private static func match(index: LineTable, against other: LineTable) -> ([UInt32], [UInt32])? {
        var size = 16
        while size < index.changeable.count * 2 { size <<= 1 }
        let mask = size - 1
        var slots = UniqueArray<UInt32>(repeating: 0, count: size)

        func identifiers(_ table: LineTable, inserting: Bool) -> [UInt32] {
            var result: [UInt32] = []
            result.reserveCapacity(table.changeable.count)
            for position in table.changeable {
                let line = table.line(position)
                var slot = Int(truncatingIfNeeded: hash(line)) & mask
                while slots[slot] != 0 {
                    let known = index.line(index.changeable.lowerBound + Int(slots[slot]) - 1)
                    if known.count == line.count, memcmp(known.baseAddress, line.baseAddress, line.count) == 0 {
                        break
                    }
                    slot = (slot + 1) & mask
                }
                if inserting, slots[slot] == 0 { slots[slot] = UInt32(result.count + 1) }
                result.append(slots[slot])
            }
            return result
        }
        let first = identifiers(index, inserting: true)
        let second = identifiers(other, inserting: false)
        guard second.contains(where: { $0 != 0 }) else { return nil }
        return (first, second)
    }

    @inline(__always)
    private static func hash(_ line: UnsafeRawBufferPointer) -> UInt64 {
        var hash: UInt64 = 0x9E37_79B9_7F4A_7C15 ^ UInt64(truncatingIfNeeded: line.count)
        var index = 0
        while index + 8 <= line.count {
            hash = (hash ^ line.loadUnaligned(fromByteOffset: index, as: UInt64.self)) &* 0xFF51_AFD7_ED55_8CCD
            hash ^= hash >> 32
            index += 8
        }
        var tail: UInt64 = 0
        while index < line.count {
            tail = tail << 8 | UInt64(line[index])
            index += 1
        }
        hash = (hash ^ tail) &* 0xC4CE_B9FE_1A85_EC53
        return hash ^ (hash >> 29)
    }

}

/// Collects changes into hunks, adding the unchanged lines around them.
private struct HunkBuilder {
    let old: LineTable
    let new: LineTable
    let context: Int

    /// The changes of the hunk being built, as ranges of changeable lines.
    private var changes: [(deletions: Range<Int>, additions: Range<Int>)] = []

    init(old: LineTable, new: LineTable, context: Int) {
        self.old = old
        self.new = new
        self.context = context
    }

    mutating func add(deletions: Range<Int>, additions: Range<Int>, into hunks: inout [Hunk]) {
        // Unchanged lines are the same on both sides: counting them on the old one is enough.
        if let last = changes.last, deletions.lowerBound - last.deletions.upperBound > 2 * context {
            finish(into: &hunks)
        }
        changes.append((deletions, additions))
    }

    mutating func finish(into hunks: inout [Hunk]) {
        guard let first = changes.first, let last = changes.last else { return }
        defer { changes.removeAll(keepingCapacity: true) }

        // Positions in the line tables, which hold the context lines around what can change.
        let oldBase = old.changeable.lowerBound, newBase = new.changeable.lowerBound
        let before = min(context, oldBase + first.deletions.lowerBound)
        let after = min(context, old.count - (oldBase + last.deletions.upperBound))
        var oldLine = oldBase + first.deletions.lowerBound - before
        var newLine = newBase + first.additions.lowerBound - before
        let oldStart = oldLine, newStart = newLine

        var lines: [DiffLine] = []
        if changes.count == 1 {
            lines.reserveCapacity(before + first.deletions.count + first.additions.count + after)
        }
        func appendContext(upTo oldEnd: Int) {
            while oldLine < oldEnd {
                lines.append(
                    DiffLine(
                        kind: .context, text: old.text(oldLine), oldNumber: old.firstLine + oldLine + 1,
                        newNumber: new.firstLine + newLine + 1,
                        isMissingNewline: !old.hasNewline(oldLine)
                    ))
                oldLine += 1
                newLine += 1
            }
        }
        for change in changes {
            appendContext(upTo: oldBase + change.deletions.lowerBound)
            for line in change.deletions {
                let position = oldBase + line
                lines.append(
                    DiffLine(
                        kind: .deletion, text: old.text(position), oldNumber: old.firstLine + position + 1,
                        newNumber: nil,
                        isMissingNewline: !old.hasNewline(position)
                    ))
            }
            for line in change.additions {
                let position = newBase + line
                lines.append(
                    DiffLine(
                        kind: .addition, text: new.text(position), oldNumber: nil,
                        newNumber: new.firstLine + position + 1,
                        isMissingNewline: !new.hasNewline(position)
                    ))
            }
            oldLine = oldBase + change.deletions.upperBound
            newLine = newBase + change.additions.upperBound
        }
        appendContext(upTo: oldLine + after)

        let oldCount = oldLine - oldStart, newCount = newLine - newStart
        // An empty range is addressed by the line before it.
        hunks.append(
            Hunk(
                oldStart: old.firstLine + oldStart + (oldCount == 0 ? 0 : 1), oldCount: oldCount,
                newStart: new.firstLine + newStart + (newCount == 0 ? 0 : 1), newCount: newCount,
                lines: lines
            ))
    }
}
