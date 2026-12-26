/// Pairs deleted files with added files that carry the same or similar content.
///
/// Works in the three steps git's rename detection takes (identical content, then files that
/// kept their name, then every remaining pair) and scores pairs on git's scale, so that the
/// result and its similarity figures agree with `git diff -M`. Reading and fingerprinting the
/// files, and comparing every added file against every deleted one, is spread over the cores.
struct RenameDetector: Sendable {
    let loader: ContentLoader
    /// Minimum similarity, in percent.
    let threshold: Int
    /// Like `diff.renameLimit`: with more than `limit`² pairs left to compare,
    /// only identical files and files that kept their name are matched.
    let limit: Int
    /// Larger files are only matched when their content is identical.
    let maximumFileSize: Int

    /// git's scale for similarity scores.
    private static let maximumScore = 60_000
    /// How many of the best sources git remembers for each added file.
    private static let candidatesPerTarget = 4

    private struct Candidate {
        let source: Int
        let target: Int
        let score: Int
        let hasSameName: Bool

        func isBetter(than other: Candidate) -> Bool {
            score != other.score ? score > other.score : hasSameName && !other.hasSameName
        }
    }

    func apply(to changes: [FileChange]) throws(GitError) -> [FileChange] {
        var sources = changes.indices.filter { changes[$0].kind == .deleted && changes[$0].old?.mode.kind != .tree }
        var targets = changes.indices.filter { changes[$0].kind == .added && changes[$0].new?.mode.kind != .tree }
        guard !sources.isEmpty, !targets.isEmpty else { return changes }

        /// For each added file that turned out to be a rename, where it came from.
        var renames = [(source: Int, score: Int)?](repeating: nil, count: changes.count)
        var isConsumed = [Bool](repeating: false, count: changes.count)
        func accept(_ source: Int, _ target: Int, _ score: Int) {
            renames[target] = (source, score)
            isConsumed[source] = true
        }
        func removeMatched() {
            sources.removeAll { isConsumed[$0] }
            targets.removeAll { renames[$0] != nil }
        }
        let names = Self.fileNames(of: changes, sources + targets)

        // 1. Identical content, decided by object ID alone. A source with the same name wins.
        var sourcesByID: [ObjectID: [Int]] = [:]
        for source in sources {
            if let id = changes[source].old?.id { sourcesByID[id, default: []].append(source) }
        }
        for target in targets {
            guard let version = changes[target].new, let id = version.id, let candidates = sourcesByID[id] else {
                continue
            }
            let usable = candidates.filter { changes[$0].old?.mode.kind == version.mode.kind }
            guard let source = usable.first(where: { names[$0] == names[target] }) ?? usable.first else { continue }
            accept(source, target, Self.maximumScore)
            sourcesByID[id] = candidates.filter { $0 != source }
        }
        removeMatched()
        guard !sources.isEmpty, !targets.isEmpty else { return Self.applying(renames, isConsumed, to: changes) }

        // Similarity is only measured between regular files of a diffable size:
        // the others have no size here, and so never score.
        let sizes = try measure(sources + targets, of: changes)
        let minimumScore = threshold * Self.maximumScore / 100
        var fingerprints = [[UInt64]?](repeating: nil, count: changes.count)

        // 2. Files that kept their name, when the name is unambiguous on both
        // sides: accepted at a stricter threshold, which settles most moves cheaply.
        let stricter = minimumScore + (Self.maximumScore - minimumScore) / 2
        let targetsByName = Self.uniqueNames(targets, names)
        let pairs = Self.uniqueNames(sources, names).compactMap { name, source in
            targetsByName[name].map { (source, $0) }
        }
        .filter { Self.canScore($0.0, $0.1, sizes, atLeast: stricter) }
        .sorted { $0.0 < $1.0 }
        try fingerprint(pairs.flatMap { [$0.0, $0.1] }, of: changes, into: &fingerprints)
        var lines = LineSizes()
        for (source, target) in pairs {
            lines.replace(with: fingerprints[target] ?? [])
            let similarity = Self.score(fingerprints[source] ?? [], lines, sizes[source], sizes[target])
            if similarity >= stricter { accept(source, target, similarity) }
        }
        removeMatched()
        for target in targets { fingerprints[target] = nil }

        // 3. Every remaining pair: keep the best few sources of each target,
        // then hand out sources best match first.
        if !sources.isEmpty, !targets.isEmpty, sources.count * targets.count <= limit * limit {
            // Only sources that some target is close enough to in size are read.
            let comparable = sources.filter { source in
                fingerprints[source] == nil
                    && targets.contains { Self.canScore(source, $0, sizes, atLeast: minimumScore) }
            }
            try fingerprint(comparable, of: changes, into: &fingerprints)

            let best = try bestSources(
                for: targets, among: sources, of: changes, names, sizes, fingerprints, atLeast: minimumScore)

            // Stable, like git's sort: equally good pairs keep their order.
            let ranked = best.joined().enumerated().sorted {
                $0.element.isBetter(than: $1.element)
                    || (!$1.element.isBetter(than: $0.element) && $0.offset < $1.offset)
            }
            for (_, candidate) in ranked {
                if candidate.score < minimumScore { break }
                if renames[candidate.target] == nil, !isConsumed[candidate.source] {
                    accept(candidate.source, candidate.target, candidate.score)
                }
            }
        }
        return Self.applying(renames, isConsumed, to: changes)
    }

    /// For each of `targets` the few sources most similar to it. One whose size alone rules out
    /// that it reaches `minimum` is not read.
    private func bestSources(
        for targets: [Int], among sources: [Int], of changes: [FileChange], _ names: [Int], _ sizes: [Int],
        _ fingerprints: [[UInt64]?], atLeast minimum: Int
    ) throws(GitError) -> [[Candidate]] {
        try Parallel.map(targets.count) { (position) throws(GitError) in
            let target = targets[position]
            var lines: LineSizes?
            var kept: [Candidate] = []
            for source in sources {
                var score = 0
                if Self.canScore(source, target, sizes, atLeast: minimum), let sourceFingerprint = fingerprints[source]
                {
                    // A row can take milliseconds.
                    try Cancellation.check()
                    let targetLines: LineSizes
                    if let lines {
                        targetLines = lines
                    } else {
                        targetLines = LineSizes(try fingerprint(target, of: changes))
                        lines = targetLines
                    }
                    score = Self.score(sourceFingerprint, targetLines, sizes[source], sizes[target])
                }
                let candidate = Candidate(
                    source: source, target: target, score: score, hasSameName: names[source] == names[target])
                if kept.count < Self.candidatesPerTarget {
                    kept.append(candidate)
                } else if let worst = kept.indices.max(by: { kept[$0].isBetter(than: kept[$1]) }),
                    candidate.isBetter(than: kept[worst])
                {
                    kept[worst] = candidate
                }
            }
            return kept
        }
    }

    /// `changes` with each renamed pair merged into one change.
    private static func applying(
        _ renames: [(source: Int, score: Int)?], _ isConsumed: [Bool], to changes: [FileChange]
    ) -> [FileChange] {
        guard isConsumed.contains(true) else { return changes }
        var result: [FileChange] = []
        result.reserveCapacity(changes.count)
        for index in changes.indices where !isConsumed[index] {
            if let rename = renames[index] {
                let source = changes[rename.source]
                result.append(
                    FileChange(
                        kind: .renamed, path: changes[index].path, oldPath: source.path, old: source.old,
                        new: changes[index].new,
                        similarity: rename.score * 100 / maximumScore
                    ))
            } else {
                result.append(changes[index])
            }
        }
        return result
    }

    // MARK: Names

    /// A number for the file name of each of `indices`, equal names having equal numbers; -1 elsewhere.
    private static func fileNames(of changes: [FileChange], _ indices: [Int]) -> [Int] {
        var numbers: [Substring: Int] = [:]
        var names = [Int](repeating: -1, count: changes.count)
        for index in indices {
            let path = changes[index].path
            let name = path[(path.utf8.lastIndex(of: 0x2F).map(path.utf8.index(after:)) ?? path.startIndex)...]
            if let known = numbers[name] {
                names[index] = known
            } else {
                names[index] = numbers.count
                numbers[name] = numbers.count
            }
        }
        return names
    }

    /// File name → index, for the names that only one of `indices` has.
    private static func uniqueNames(_ indices: [Int], _ names: [Int]) -> [Int: Int] {
        var unique: [Int: Int] = [:]
        var ambiguous: Set<Int> = []
        for index in indices where unique.updateValue(index, forKey: names[index]) != nil {
            ambiguous.insert(names[index])
        }
        return unique.filter { !ambiguous.contains($0.key) }
    }

    // MARK: Scores

    /// Size of each of `indices` that is a regular file of a diffable size; -1 for everything else.
    private func measure(_ indices: [Int], of changes: [FileChange]) throws(GitError) -> [Int] {
        let measured = try Parallel.map(indices.count, minimumPerWorker: 64) { (position) throws(GitError) in
            let change = changes[indices[position]]
            guard let version = change.kind == .deleted ? change.old : change.new, version.mode.kind == .blob else {
                return -1
            }
            let size = try loader.size(of: version, at: change.path)
            return size <= maximumFileSize ? size : -1
        }
        var sizes = [Int](repeating: -1, count: changes.count)
        for (index, size) in zip(indices, measured) { sizes[index] = size }
        return sizes
    }

    /// Whether two files are close enough in size to reach `minimum`: the difference in
    /// size alone is content they cannot share.
    private static func canScore(_ source: Int, _ target: Int, _ sizes: [Int], atLeast minimum: Int) -> Bool {
        let sourceSize = sizes[source], targetSize = sizes[target]
        guard sourceSize >= 0, targetSize >= 0 else { return false }
        let larger = max(sourceSize, targetSize)
        return larger > 0 && larger * (maximumScore - minimum) >= (larger - min(sourceSize, targetSize)) * maximumScore
    }

    /// Shared content relative to the larger file, on git's scale. Exact for poor matches too:
    /// which of equally good pairs comes first depends on what they were ranked against.
    private static func score(_ source: [UInt64], _ target: LineSizes, _ sourceSize: Int, _ targetSize: Int) -> Int {
        target.sharedBytes(with: source) * maximumScore / max(sourceSize, targetSize)
    }

    /// Reads and fingerprints the files of `indices` that are not fingerprinted yet.
    private func fingerprint(
        _ indices: [Int], of changes: [FileChange], into fingerprints: inout [[UInt64]?]
    ) throws(GitError) {
        let pending = Array(Set(indices.filter { fingerprints[$0] == nil }))
        let computed = try Parallel.map(pending.count) { (position) throws(GitError) in
            try fingerprint(pending[position], of: changes)
        }
        for (index, fingerprint) in zip(pending, computed) { fingerprints[index] = fingerprint }
    }

    private func fingerprint(_ index: Int, of changes: [FileChange]) throws(GitError) -> [UInt64] {
        let change = changes[index]
        let bytes: [UInt8]
        do throws(GitError) {
            bytes = try loader.bytes(of: change.kind == .deleted ? change.old : change.new, at: change.path)
        } catch  where error.isAccessDenied && change.new?.source == .workingTree {
            // Nothing is known to be shared with a file that cannot be read.
            return []
        }
        return Self.fingerprint(bytes, isText: loader.isDiffable(change.path) ?? !TextDiff.isBinary(bytes))
    }

    /// Line hashes are smaller than this.
    private static let hashCount: UInt32 = 107_927

    /// git's content fingerprint: the file cut into lines (of at most 64
    /// bytes), as hash and byte count of each distinct line, sorted by hash.
    /// Each entry is `hash << 32 | bytes`.
    static func fingerprint(_ bytes: [UInt8], isText: Bool) -> [UInt64] {
        var lines: [UInt64] = []
        lines.reserveCapacity(bytes.count / 24 + 1)
        var first: UInt32 = 0, second: UInt32 = 0, length: UInt32 = 0
        @inline(__always) func entry() -> UInt64 {
            UInt64((first &+ second &* 0x61) % hashCount) << 32 | UInt64(length)
        }

        do {
            let buffer = bytes.span
            var index = 0
            while index < buffer.count {
                let byte = buffer[index]
                index += 1
                // The CR of a CRLF pair does not count in text.
                if isText, byte == 0x0D, index < buffer.count, buffer[index] == 0x0A { continue }
                let previous = first
                first = (first << 7) ^ (second >> 25)
                second = (second << 7) ^ (previous >> 25)
                first = first &+ UInt32(byte)
                length += 1
                if length < 64, byte != 0x0A { continue }
                lines.append(entry())
                (first, second, length) = (0, 0, 0)
            }
        }
        if length > 0 { lines.append(entry()) }

        // Equal lines add up: one entry per hash, with the bytes of all its lines.
        lines.sort()
        var count = 0
        for index in lines.indices {
            let line = lines[index]
            if count > 0, lines[count - 1] >> 32 == line >> 32 {
                let bytes = min((lines[count - 1] & 0xFFFF_FFFF) + (line & 0xFFFF_FFFF), 0xFFFF_FFFF)
                lines[count - 1] = (line & ~0xFFFF_FFFF) | bytes
            } else {
                lines[count] = line
                count += 1
            }
        }
        lines.removeSubrange(count...)
        return lines
    }

    /// A fingerprint laid out for comparing many others with it: the bytes on the lines of each
    /// hash, found by the hash itself. A comparison is then one pass over the other fingerprint.
    struct LineSizes {
        private var sizes = [UInt32](repeating: 0, count: Int(hashCount))
        private var fingerprint: [UInt64] = []

        init(_ fingerprint: [UInt64] = []) {
            replace(with: fingerprint)
        }

        mutating func replace(with fingerprint: [UInt64]) {
            for entry in self.fingerprint { sizes[Int(entry >> 32)] = 0 }
            for entry in fingerprint { sizes[Int(entry >> 32)] = UInt32(truncatingIfNeeded: entry) }
            self.fingerprint = fingerprint
        }

        /// How many bytes of `source` sit on lines that this file has too.
        func sharedBytes(with source: [UInt64]) -> Int {
            source.reduce(0) { $0 + Int(min(UInt32(truncatingIfNeeded: $1), sizes[Int($1 >> 32)])) }
        }
    }
}
