import Foundation

/// Search one ordered batch at a time, keeping the index cursor and result order
/// independent of worker completion order.
struct FileSearch {
    /// A literal needle searched at the byte level, or a compiled pattern for everything else.
    enum Matcher {
        case needle([UInt8])
        case regex(NSRegularExpression)
    }

    let root: String
    let options: SearchOptions
    let matcher: Matcher

    init(root: String, query: String, options: SearchOptions) throws(GitError) {
        self.root = root
        self.options = options
        if options.isRegex || options.ignoresCase {
            let pattern = options.isRegex ? query : NSRegularExpression.escapedPattern(for: query)
            let flags: NSRegularExpression.Options = options.ignoresCase ? [.caseInsensitive] : []
            do {
                matcher = .regex(try NSRegularExpression(pattern: pattern, options: flags))
            } catch {
                throw .unsupported("invalid search pattern: \(error.localizedDescription)")
            }
        } else {
            matcher = .needle(Array(query.utf8))
        }
    }

    /// Whether the path filters keep this path. Same matching as `DiffOptions`: an exact file
    /// or a directory prefix, with exclusions winning.
    func selects(_ path: String) -> Bool {
        func matches(_ patterns: [String]) -> Bool {
            patterns.contains { pattern in
                let prefix = pattern.hasSuffix("/") ? String(pattern.dropLast()) : pattern
                return path == prefix || path.hasPrefix(prefix + "/")
            }
        }
        return (options.paths.isEmpty || matches(options.paths)) && !matches(options.excluding)
    }

    /// Avoid the generic collection search setup for each short line. The query
    /// and file slices are contiguous UTF-8 bytes and may contain embedded NULs.
    private func contains(_ needle: [UInt8], in bytes: ArraySlice<UInt8>) -> Bool {
        guard bytes.count >= needle.count, !needle.isEmpty else { return false }
        return bytes.withUnsafeBytes { haystack in
            needle.withUnsafeBytes { pattern in
                memmem(haystack.baseAddress!, haystack.count, pattern.baseAddress!, pattern.count) != nil
            }
        }
    }

    /// Search one file. Skipped files (links, binary, oversized, unreadable) report no matches.
    func file(_ path: String, limit: Int) throws(GitError) -> SearchResults.FileMatches {
        try Repository.validate(path)
        let location = root + "/" + path
        guard let info = FileSystem.status(of: location), info.kind == .file,
            info.size <= options.maximumFileSize,
            FileDescriptor(opening: location, flags: O_NOFOLLOW_ANY) != nil,
            // Read one byte past the limit so a file that grew since the status is skipped
            // whole, not searched on a truncated prefix with a partial last line.
            let bytes = try FileSystem.contents(
                of: location, limit: min(options.maximumFileSize, Int.max - 1) + 1, noFollow: true),
            bytes.count <= options.maximumFileSize,
            !TextDiff.isBinary(bytes)
        else { return .init(path: path, count: 0, matches: []) }

        // Most files have no hits. A literal without LF cannot cross a line
        // boundary, so one byte search also answers filesWithMatches directly.
        if case .needle(let needle) = matcher {
            guard !needle.contains(10), contains(needle, in: bytes[...]) else {
                return .init(path: path, count: 0, matches: [])
            }
            if options.mode == .filesWithMatches { return .init(path: path, count: 1, matches: []) }
        }

        let content = options.mode == .content
        var count = 0
        let context = max(0, options.contextLines)
        var decodedContext = [Int: String]()
        var matches: [SearchMatch] = []
        var lineNumber = 0, start = 0
        var checkpoint = CancellationCheckpoint(every: 64)
        while start < bytes.count {
            try checkpoint.step()
            let end = bytes[start...].firstIndex(of: 10) ?? bytes.count
            let line = bytes[start..<end]
            var hit = false
            var text: String?
            switch matcher {
            case .needle(let needle):
                hit = contains(needle, in: line)
            case .regex(let regex):
                let decoded = String(decoding: line, as: UTF8.self)
                let range = NSRange(location: 0, length: decoded.utf16.count)
                hit = regex.rangeOfFirstMatch(in: decoded, range: range).location != NSNotFound
                if hit { text = decoded }
            }
            if hit {
                count += 1
                if options.mode == .filesWithMatches { break }
                if content {
                    let around =
                        context == 0
                        ? ([], [])
                        : try self.context(
                            bytes, around: start..<end, count: context, decoded: &decodedContext)
                    matches.append(
                        SearchMatch(
                            path: path, line: lineNumber + 1,
                            text: text ?? decodedContext[start] ?? String(decoding: line, as: UTF8.self),
                            before: around.0, after: around.1))
                    if count == limit { break }
                }
            }
            lineNumber += 1
            start = end + 1
        }

        return .init(path: path, count: count, matches: matches)
    }

    /// The decoded lines surrounding a match, clamped at the file's start and end.
    private func context(
        _ bytes: [UInt8], around range: Range<Int>, count: Int, decoded: inout [Int: String]
    ) throws(GitError) -> (before: [String], after: [String]) {
        // Adjacent matches share most of their context. Bound the cache even when
        // callers request thousands of context lines.
        func line(_ range: Range<Int>) -> String {
            if let text = decoded[range.lowerBound] { return text }
            let text = String(decoding: bytes[range], as: UTF8.self)
            if decoded.count == 256 { decoded.removeAll(keepingCapacity: true) }
            decoded[range.lowerBound] = text
            return text
        }
        var checkpoint = CancellationCheckpoint(every: 256)
        var before: [String] = []
        var start = range.lowerBound
        for _ in 0..<count {
            try checkpoint.step()
            guard start > 0 else { break }
            let previous = bytes[..<(start - 1)].lastIndex(of: 10).map { $0 + 1 } ?? 0
            before.append(line(previous..<start - 1))
            start = previous
        }
        var after: [String] = []
        var end = range.upperBound
        for _ in 0..<count {
            try checkpoint.step()
            guard end + 1 < bytes.count else { break }
            let next = end + 1
            let stop = bytes[next...].firstIndex(of: 10) ?? bytes.count
            after.append(line(next..<stop))
            end = stop
        }
        return (Array(before.reversed()), after)
    }
}

extension Repository {
    /// Stop enumerating as soon as the ordered result fills the requested limit.
    func runSearch(_ query: String, options: SearchOptions) throws(GitError) -> SearchResults {
        guard !query.isEmpty, options.limit > 0, options.maximumFileSize >= 0 else {
            return SearchResults(files: [], limitReached: false)
        }
        guard let directory = layout.workingDirectory else { throw .bareRepository }
        let root = try Self.physical(directory)
        let search = try FileSearch(root: root, query: query, options: options)

        var paths: [String] = []
        var files: [SearchResults.FileMatches] = []
        var remaining = options.limit
        // Bound speculative reads and decoded results. Context can be substantially
        // larger than the input, so compute it only for files we will return.
        let width = options.mode == .content && options.contextLines > 0 ? 1 : min(4, Parallel.width)
        func flush() throws(GitError) {
            guard !paths.isEmpty else { return }
            let budget = remaining
            let batch = try Parallel.map(paths.count) { (item) throws(GitError) in
                try search.file(paths[item], limit: budget)
            }
            paths.removeAll(keepingCapacity: true)
            for file in batch where file.count > 0 {
                if options.mode == .content {
                    let take = min(remaining, file.count)
                    if take == file.count {
                        files.append(file)
                    } else {
                        files.append(.init(path: file.path, count: take, matches: Array(file.matches.prefix(take))))
                    }
                    remaining -= take
                } else {
                    files.append(file)
                    remaining -= 1
                }
                if remaining == 0 { break }
            }
        }
        try enumerateFiles(options.scope) { (path) throws(GitError) in
            if search.selects(path) {
                paths.append(path)
                if paths.count == min(width, remaining) { try flush() }
            }
            return remaining > 0
        }
        try flush()
        return SearchResults(files: files, limitReached: remaining == 0)
    }
}
