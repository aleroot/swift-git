/// One uninterrupted run of deletions and additions in a reviewed patch.
/// Line ranges are zero-based. The block keeps the file versions, without retaining diff text.
public struct ChangeBlock: Sendable, Hashable {
    public let change: FileChange
    public let oldLines: Range<Int>
    public let newLines: Range<Int>
}

/// Compatibility name for a reviewed change block.
public typealias RestoreBlock = ChangeBlock

extension FilePatch {
    /// The same blocks as `blocks`, retained for existing restore clients.
    public var restoreBlocks: [RestoreBlock] { blocks }

    /// Runs separated by at least one context line can be staged or restored independently.
    public var blocks: [ChangeBlock] {
        var result: [ChangeBlock] = []
        for hunk in hunks {
            var old = hunk.oldStart - (hunk.oldCount == 0 ? 0 : 1)
            var new = hunk.newStart - (hunk.newCount == 0 ? 0 : 1)
            var index = 0
            while index < hunk.lines.count {
                if hunk.lines[index].kind == .context {
                    old += 1
                    new += 1
                    index += 1
                    continue
                }
                let startOld = old, startNew = new
                while index < hunk.lines.count, hunk.lines[index].kind != .context {
                    if hunk.lines[index].kind == .deletion { old += 1 } else { new += 1 }
                    index += 1
                }
                result.append(ChangeBlock(change: change, oldLines: startOld..<old, newLines: startNew..<new))
            }
        }
        return result
    }
}

extension ChangeBlock {
    /// Advance over complete lines. A line split between chunks ends in a later chunk.
    static func advance(_ remaining: inout Int, in bytes: Span<UInt8>, from start: Int = 0) -> Int {
        var offset = start
        while remaining > 0 {
            guard let newline = bytes.firstIndex(of: 10, from: offset) else { return bytes.count }
            remaining -= 1
            offset = newline + 1
        }
        return offset
    }

    /// The patch and the bytes have the same object ID. A final unterminated line ends at EOF.
    static func bytes(_ lines: Range<Int>, in data: Span<UInt8>) -> Range<Int> {
        var prefix = lines.lowerBound, count = lines.count
        let start = advance(&prefix, in: data)
        return start..<advance(&count, in: data, from: start)
    }
}
