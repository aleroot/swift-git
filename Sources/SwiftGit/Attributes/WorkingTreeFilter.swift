/// Converts working tree files to the form git stores them in ("clean", in
/// git's terms), which is the only form they can be compared with blobs in.
///
/// Covers what needs no external program: line-ending normalisation
/// (`core.autocrlf`, the `text` and `eol` attributes), the `ident` attribute and
/// Git LFS pointers.
struct WorkingTreeFilter: Sendable {
    struct Conversion: Hashable, Sendable {
        let filter: Filter
        let ident: Bool
    }

    enum Filter: Hashable, Sendable {
        case none
        /// CRLF becomes LF. When `guessed`, nothing declares the file to be text,
        /// so it is converted only if its content looks like text.
        case lineEndings(guessed: Bool)
        /// The file is stored as a Git LFS pointer.
        case lfsPointer
    }

    let attributes: AttributeSource
    /// `core.autocrlf` is `true` or `input`: files are text unless they look binary.
    let normalizesByDefault: Bool
    let objects: any ObjectStore
    let algorithm: HashAlgorithm

    func conversion(for path: String) -> Conversion {
        let attributes = attributes.attributes(of: path)
        return Conversion(filter: filter(for: attributes), ident: attributes["ident"] == .set)
    }

    private func filter(for attributes: [String: AttributeValue]) -> Filter {
        if attributes["filter"] == .value("lfs") { return .lfsPointer }

        switch attributes["text"] ?? attributes["crlf"] {
        case .unset: return .none
        case .set, .value("input"): return .lineEndings(guessed: false)
        case .value("auto"): return .lineEndings(guessed: true)
        default: break
        }
        // `eol` alone declares the file to be text.
        if attributes["eol"] == .value("lf") || attributes["eol"] == .value("crlf") {
            return .lineEndings(guessed: false)
        }
        return normalizesByDefault ? .lineEndings(guessed: true) : .none
    }

    /// ID of the blob that adding the regular file at `location` would create,
    /// or `nil` when there is no such file. Ordinary files are streamed.
    /// - Parameters:
    ///   - conversion: the attributes and defaults resolved for this path.
    ///   - indexed: the blob the index has for the path, if any.
    func blobID(
        ofFileAt location: String, conversion: Conversion, indexed: () -> ObjectID?
    ) throws(GitError) -> ObjectID? {
        guard let status = FileSystem.status(of: location), status.kind == .file else { return nil }
        // Files with `$Id$` keywords are rare and small: they are converted whole.
        if conversion.ident {
            return try content(ofFileAt: location, conversion: conversion, indexed: indexed).map {
                ObjectHasher.id(of: .blob, content: $0, algorithm: algorithm)
            }
        }
        if conversion.filter == .lfsPointer {
            return try lfsPointer(forFileAt: location).map {
                ObjectHasher.id(of: .blob, content: $0, algorithm: algorithm)
            }
        }

        // Most files have nothing to convert, so hash them as they are while finding that out.
        var hasher = ObjectHasher(type: .blob, size: Int(status.size), algorithm: algorithm)
        var statistics = TextStatistics()
        guard
            try FileSystem.read(
                location,
                { chunk in
                    hasher.update(chunk)
                    if conversion.filter != .none { statistics.add(chunk) }
                })
        else { return nil }
        guard case .lineEndings(let guessed) = conversion.filter,
            needsNormalizing(statistics, guessed: guessed, indexed: indexed)
        else {
            return hasher.finalize()
        }

        hasher = ObjectHasher(type: .blob, size: Int(status.size) - statistics.crlf, algorithm: algorithm)
        var normalizer = LineEndingNormalizer()
        var converted: [UInt8] = []
        guard
            try FileSystem.read(
                location,
                { chunk in
                    converted.removeAll(keepingCapacity: true)
                    normalizer.append(chunk, to: &converted)
                    hasher.update(converted.span)
                })
        else { return nil }
        converted.removeAll(keepingCapacity: true)
        normalizer.finish(into: &converted)
        hasher.update(converted.span)
        return hasher.finalize()
    }

    /// Content of the regular file at `location` as git would store it.
    func content(
        ofFileAt location: String, path: String, noFollow: Bool = false, indexed: () -> ObjectID?
    ) throws(GitError) -> [UInt8]? {
        try content(ofFileAt: location, conversion: conversion(for: path), noFollow: noFollow, indexed: indexed)
    }

    private func content(
        ofFileAt location: String, conversion: Conversion, noFollow: Bool = false, indexed: () -> ObjectID?
    ) throws(GitError) -> [UInt8]? {
        guard
            let content = try convertedContent(
                ofFileAt: location, filter: conversion.filter, noFollow: noFollow, indexed: indexed)
        else { return nil }
        return conversion.ident ? Self.collapsingKeywords(content) : content
    }

    private func convertedContent(
        ofFileAt location: String, filter: Filter, noFollow: Bool, indexed: () -> ObjectID?
    ) throws(GitError)
        -> [UInt8]?
    {
        switch filter {
        case .none:
            return try FileSystem.contents(of: location, noFollow: noFollow)
        case .lfsPointer:
            return try lfsPointer(forFileAt: location)
        case .lineEndings(let guessed):
            guard let bytes = try FileSystem.contents(of: location, noFollow: noFollow) else { return nil }
            guard needsNormalizing(TextStatistics(bytes), guessed: guessed, indexed: indexed) else { return bytes }
            var normalizer = LineEndingNormalizer()
            var converted: [UInt8] = []
            converted.reserveCapacity(bytes.count)
            normalizer.append(bytes.span, to: &converted)
            normalizer.finish(into: &converted)
            return converted
        }
    }

    /// Upper bound of what `content(ofFileAt:path:indexed:)` would return, without reading the file.
    func contentSize(ofFileAt location: String, path: String) -> Int {
        // A pointer is tiny however large the file it stands for.
        if conversion(for: path).filter == .lfsPointer { return Self.lfsPointerLimit }
        return Int(FileSystem.status(of: location)?.size ?? 0)
    }

    private func needsNormalizing(_ statistics: TextStatistics, guessed: Bool, indexed: () -> ObjectID?) -> Bool {
        guard statistics.crlf > 0 else { return false }
        guard guessed else { return true }
        if statistics.isBinary { return false }
        // A file committed with CRLF keeps it: git does not convert it behind the user's back.
        // (Blobs too large to be worth holding in memory are taken not to be such files.)
        if let id = indexed(), let header = try? objects.header(id), header.size <= Self.largestInspectedBlob,
            let blob = try? objects.object(id, as: .blob)
        {
            let committed = TextStatistics(blob.data)
            if committed.crlf > 0, !committed.isBinary { return false }
        }
        return true
    }

    private static let largestInspectedBlob = 64 << 20

    // MARK: ident

    /// Turns each `$Id:` keyword, up to the next `$` on the same line, back into `$Id$`.
    static func collapsingKeywords(_ bytes: [UInt8]) -> [UInt8] {
        let keyword = Array("$Id:".utf8), dollar = UInt8(ascii: "$"), newline = UInt8(ascii: "\n")
        var result: [UInt8] = []
        var copied = 0, index = 0
        while index + keyword.count <= bytes.count {
            guard bytes[index] == dollar, bytes[index..<index + keyword.count].elementsEqual(keyword) else {
                index += 1
                continue
            }
            var end = index + keyword.count
            while end < bytes.count, bytes[end] != dollar, bytes[end] != newline { end += 1 }
            guard end < bytes.count, bytes[end] == dollar else {
                index = end
                continue
            }
            result += bytes[copied..<index]
            result += Array("$Id$".utf8)
            copied = end + 1
            index = end + 1
        }
        if copied == 0 { return bytes }
        result += bytes[copied...]
        return result
    }

    // MARK: Git LFS

    private static let lfsPointerLimit = 1024
    private static let lfsVersionLine = Array("version https://git-lfs.github.com/spec/v1\n".utf8)

    /// The pointer that stands in the repository for the file at `location`.
    private func lfsPointer(forFileAt location: String) throws(GitError) -> [UInt8]? {
        guard let status = FileSystem.status(of: location), status.kind == .file else { return nil }
        // git-lfs leaves alone empty files and files that already are pointers.
        if status.size < Self.lfsPointerLimit {
            guard let bytes = try FileSystem.contents(of: location) else { return nil }
            if bytes.isEmpty || bytes.starts(with: Self.lfsVersionLine) { return bytes }
        }
        var digest = Digest(.sha256)
        var size = 0
        guard
            try FileSystem.read(
                location,
                { chunk in
                    digest.update(chunk)
                    size += chunk.count
                })
        else { return nil }
        return Self.lfsVersionLine + Array("oid sha256:\(digest.finalize(HexCoding.encode))\nsize \(size)\n".utf8)
    }
}
