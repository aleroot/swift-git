/// Consecutive lines from one revision. Both ranges start at line one.
public struct BlameHunk: Sendable, Equatable {
    public let lines: Range<Int>
    public let originalLines: Range<Int>
    public let originalPath: String
    /// Nil for lines changed in the supplied editor contents.
    public let commitID: ObjectID?
}

/// Attribution at a fixed revision. Keep it across edits to avoid another history walk.
public struct Blame: Sendable {
    public let hunks: [BlameHunk]
    fileprivate let path: String
    fileprivate let bytes: [UInt8]
    fileprivate let options: DiffOptions

    public func applying(contents: [UInt8]) throws(GitError) -> [BlameHunk] {
        try Cancellation.run { () throws(GitError) in
            try Self.validate(contents, options)
            if contents == bytes { return hunks }
            var lines = Segment.numbered(contents)
            let unchanged = Segment.transfer(&lines, from: bytes, to: contents)
            var result = lines.map { $0.hunk(path, nil) }
            var index = 0
            for segment in unchanged {
                var cursor = segment.source.lowerBound
                while cursor < segment.source.upperBound {
                    while index < hunks.count, hunks[index].lines.upperBound <= cursor { index += 1 }
                    guard index < hunks.count else { throw .corrupted("invalid line mapping") }
                    let origin = hunks[index]
                    let end = min(segment.source.upperBound, origin.lines.upperBound)
                    let offset = origin.originalLines.lowerBound - origin.lines.lowerBound
                    result.append(
                        segment.slice(cursor..<end, offset: offset).hunk(origin.originalPath, origin.commitID))
                    cursor = end
                }
            }
            return Self.join(result)
        }
    }

    fileprivate static func validate(_ bytes: [UInt8], _ options: DiffOptions) throws(GitError) {
        guard bytes.count <= options.maximumFileSize, !TextDiff.isBinary(bytes),
            !TextDiff.exceedsLineLimit(bytes, min(options.maximumFileLines, 100_000))
        else { throw .unsupported("binary or oversized blame input") }
    }

    fileprivate static func join(_ parts: [BlameHunk]) -> [BlameHunk] {
        var result: [BlameHunk] = []
        for part in parts.sorted(by: { $0.lines.lowerBound < $1.lines.lowerBound }) {
            if let last = result.last, last.commitID == part.commitID, last.originalPath == part.originalPath,
                last.lines.upperBound == part.lines.lowerBound,
                last.originalLines.upperBound == part.originalLines.lowerBound
            {
                result[result.count - 1] = BlameHunk(
                    lines: last.lines.lowerBound..<part.lines.upperBound,
                    originalLines: last.originalLines.lowerBound..<part.originalLines.upperBound,
                    originalPath: part.originalPath, commitID: part.commitID)
            } else {
                result.append(part)
            }
        }
        return result
    }
}

/// A run in the final file and its current position during the history walk.
private struct Segment {
    let first: Int
    let source: Range<Int>

    static func numbered(_ bytes: [UInt8]) -> [Segment] {
        guard !bytes.isEmpty else { return [] }
        var end = bytes.last == 10 ? 1 : 2
        for byte in bytes where byte == 10 { end += 1 }
        return [Segment(first: 1, source: 1..<end)]
    }

    func slice(_ range: Range<Int>, offset: Int = 0) -> Segment {
        Segment(
            first: first + range.lowerBound - source.lowerBound,
            source: (range.lowerBound + offset)..<(range.upperBound + offset))
    }

    func hunk(_ path: String, _ id: ObjectID?) -> BlameHunk {
        BlameHunk(lines: first..<(first + source.count), originalLines: source, originalPath: path, commitID: id)
    }

    /// Pass unchanged runs to the parent. Other parents can still claim the rest.
    static func transfer(_ lines: inout [Segment], from old: [UInt8], to new: [UInt8]) -> [Segment] {
        let changes = TextDiff.hunks(old: old, new: new, context: 0)
        var inherited: [Segment] = []
        var remaining: [Segment] = []
        var index = 0
        var offset = 0
        for run in lines {
            var cursor = run.source.lowerBound
            let end = run.source.upperBound
            while cursor < end, index < changes.count {
                let change = changes[index]
                // A deletion names the line before the gap.
                let start = change.newStart + (change.newCount == 0 ? 1 : 0)
                if start >= end { break }
                if start > cursor {
                    inherited.append(run.slice(cursor..<start, offset: offset))
                    cursor = start
                }
                let stop = start + change.newCount
                if stop > cursor {
                    remaining.append(run.slice(cursor..<min(stop, end)))
                    cursor = min(stop, end)
                }
                if stop > end { break }
                offset += change.oldCount - change.newCount
                index += 1
            }
            if cursor < end { inherited.append(run.slice(cursor..<end, offset: offset)) }
        }
        lines = remaining
        return inherited
    }
}

extension Repository {
    /// Follow a file through merges and renames. Nil means the path is absent.
    public func blame(
        path: String, at revision: ObjectID? = nil, options: DiffOptions = DiffOptions()
    )
        throws(GitError) -> Blame?
    {
        try Cancellation.run { () throws(GitError) in
            var start = revision
            if start == nil { start = try head().commitID }
            guard let start else { return nil }
            let tip = try objects.peel(start, to: .commit)
            var lookup = PathLookup(objects: objects, hashLength: objectFormat.byteCount, path: path)
            guard let blobID = try lookup.entry(in: objects.node(tip).treeID)?.id else { return nil }
            func read(_ id: ObjectID) throws(GitError) -> [UInt8] {
                guard try header(of: id).size <= options.maximumFileSize else {
                    throw .unsupported("oversized blame input")
                }
                let bytes = try blob(id)
                try Blame.validate(bytes, options)
                return bytes
            }

            let bytes = try read(blobID)
            let shallow = shallowCommits()
            var pending = [(tip, path, blobID, Segment.numbered(bytes))]
            var parts: [BlameHunk] = []
            var currentPath = path
            while let (id, name, current, candidates) = pending.popLast() {
                try Cancellation.check()
                guard !candidates.isEmpty else { continue }
                if !name.utf8.elementsEqual(currentPath.utf8) {
                    lookup = PathLookup(objects: objects, hashLength: objectFormat.byteCount, path: name)
                    currentPath = name
                }
                var lines = candidates
                if !shallow.contains(id) {
                    let node = try objects.node(id)
                    var parents: [(ObjectID, ObjectID?)] = []
                    for parent in node.parentIDs {
                        let entry = try lookup.entry(in: objects.node(parent).treeID)
                        parents.append((parent, entry?.id))
                        if entry?.id == current {
                            pending.append((parent, name, current, lines))
                            lines = []
                            break
                        }
                    }
                    for (parent, entry) in parents {
                        if lines.isEmpty { break }
                        var previous = entry
                        var previousPath = name
                        if previous == nil, options.detectRenames {
                            let changes = try changes(.between(parent, id), options: options)
                            if let rename = changes.first(where: {
                                $0.kind == .renamed && $0.path.utf8.elementsEqual(name.utf8)
                            }),
                                let oldPath = rename.oldPath
                            {
                                previous = rename.old?.id
                                previousPath = oldPath
                            }
                        }
                        guard let previous else { continue }
                        if previous == current {
                            pending.append((parent, previousPath, previous, lines))
                            lines = []
                            break
                        }
                        let inherited = try Segment.transfer(&lines, from: read(previous), to: read(current))
                        if !inherited.isEmpty { pending.append((parent, previousPath, previous, inherited)) }
                    }
                }
                parts.append(contentsOf: lines.map { $0.hunk(name, id) })
            }
            return Blame(hunks: Blame.join(parts), path: path, bytes: bytes, options: options)
        }
    }
}
