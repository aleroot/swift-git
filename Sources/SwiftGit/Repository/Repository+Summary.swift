/// Counts for text changes. Inspect skipped paths before treating totals as complete.
public struct DiffStats: Sendable, Hashable {
    public let filesChanged: Int
    public let additions: Int
    public let deletions: Int
    public let binaryPaths: [String]
    public let omittedPaths: [String]
}

extension Repository {
    /// Count changed lines without building hunks or retaining decoded lines.
    /// Honors file limits. The rendered diff budget does not apply.
    public func diffStats(_ target: DiffTarget, options: DiffOptions = DiffOptions()) throws(GitError) -> DiffStats {
        let changes = try changes(target, options: options)
        let loader = contentLoader()
        var added = 0, removed = 0
        var binary = [String](), omitted = [String]()
        for change in changes {
            try Cancellation.check()
            let path = change.path, oldPath = change.oldPath ?? path
            do throws(GitError) {
                guard
                    try max(loader.size(of: change.old, at: oldPath), loader.size(of: change.new, at: path))
                        <= options.maximumFileSize
                else {
                    omitted.append(path)
                    continue
                }
                if change.kind == .typeChanged {
                    let patch = try patch(for: change, options: options)
                    if patch.omission != nil { omitted.append(path) } else if patch.isBinary { binary.append(path) }
                    added += patch.additions
                    removed += patch.deletions
                    continue
                }
                let diffable = (change.new ?? change.old)?.mode.kind == .blob ? loader.isDiffable(path) : nil
                if diffable == false { binary.append(path); continue }
                let old = try loader.bytes(of: change.old, at: oldPath)
                let new = try loader.bytes(of: change.new, at: path)
                if diffable != true && (TextDiff.isBinary(old) || TextDiff.isBinary(new)) {
                    binary.append(path)
                    continue
                }
                guard !TextDiff.exceedsLineLimit(old, options.maximumFileLines),
                    !TextDiff.exceedsLineLimit(new, options.maximumFileLines)
                else {
                    omitted.append(path)
                    continue
                }
                let counts = TextDiff.counts(old: old, new: new)
                added += counts.additions
                removed += counts.deletions
            } catch {
                guard error.isAccessDenied else { throw error }
                omitted.append(path)
            }
        }
        try Cancellation.check()
        return DiffStats(
            filesChanged: changes.count, additions: added, deletions: removed, binaryPaths: binary,
            omittedPaths: omitted)
    }
}

/// A prefix of complete patches with a hard UTF-8 byte limit including headers.
public struct DiffPreview: Sendable, Hashable {
    public let text: String
    public let omittedPaths: [String]
}

extension Diff {
    public func preview(maximumBytes: Int) -> DiffPreview {
        var output = [UInt8](), omitted = [String]()
        for (i, patch) in patches.enumerated() {
            if patch.omission != nil { omitted.append(patch.change.path); continue }
            let remaining = max(0, maximumBytes) - output.count
            let bytes = patch.unifiedText.utf8
            guard bytes.count <= remaining else {
                omitted += patches[i...].map { $0.change.path }
                break
            }
            output.append(contentsOf: bytes)
        }
        return DiffPreview(text: String(decoding: output, as: UTF8.self), omittedPaths: omitted)
    }
}
