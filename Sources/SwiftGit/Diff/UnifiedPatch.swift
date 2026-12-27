import Foundation

/// One file section of a git-style unified diff, parsed into raw lines.
///
/// Content is kept as bytes and split only on `\n`: a `\r` before a line's `\n` belongs to the
/// line, so a CRLF patch produced by `git diff` matches a CRLF working file exactly. Each side
/// of a hunk tracks whether its last line ends the file without a final newline.
struct UnifiedPatch {
    struct Hunk {
        var oldStart: Int
        var oldCount: Int
        var newStart: Int
        var newCount: Int
        var old: [UInt8]
        var new: [UInt8]

        mutating func reverse() {
            swap(&oldStart, &newStart)
            swap(&oldCount, &newCount)
            swap(&old, &new)
        }
    }

    /// Keep just the next line decoded. Long patches can contain millions of short lines.
    private struct Lines {
        var rest: Substring.UTF8View
        var next: String?

        init(_ text: String) {
            rest = text[...].utf8
            advance()
        }

        mutating func advance() {
            guard !rest.isEmpty else { next = nil; return }
            let end = rest.firstIndex(of: 10) ?? rest.endIndex
            next = String(decoding: rest[..<end], as: UTF8.self)
            rest = end == rest.endIndex ? rest[end...] : rest[rest.index(after: end)...]
        }
    }

    struct File {
        /// `nil` for a creation (the old side is `/dev/null`).
        var oldPath: String?
        /// `nil` for a deletion (the new side is `/dev/null`).
        var newPath: String?
        /// Mode for a created file: `new file mode`, or `deleted file mode` when reversed.
        var createdMode: FileMode?
        var hunks: [Hunk]

        var path: String { (newPath ?? oldPath)! }
        var isCreation: Bool { oldPath == nil }
        var isDeletion: Bool { newPath == nil }
    }

    /// Parse the file sections of `text`, optionally reversed. Leading mail headers and trailing
    /// prose (as around a `git format-patch` body) are skipped. Malformed text is `corrupted`;
    /// valid git features outside this library's scope are `unsupported`.
    static func parse(
        _ text: String, options: ApplyOptions, visit: (File) throws(GitError) -> Void
    ) throws(GitError) {
        guard options.maximumFileSize >= 0 else { throw .unsupported("negative file size limit") }
        var lines = Lines(text)
        var found = false
        var trailing = false
        while let line = lines.next {
            try Cancellation.check()
            if line.hasPrefix("diff --git ") || line.hasPrefix("--- ") {
                guard !trailing else { throw .unsupported("more than one patch in the input") }
                try visit(section(&lines, options: options))
                found = true
            } else {
                if line.hasPrefix("diff --") || line.hasPrefix("@@") { throw .unsupported("unexpected diff") }
                trailing = found
                lines.advance()
            }
        }
        if !found && !text.allSatisfy({ $0.isWhitespace }) { throw .corrupted("no unified diff found") }
    }

    private static func section(_ lines: inout Lines, options: ApplyOptions) throws(GitError) -> File {
        let reverse = options.reverse
        var header: String?
        if lines.next!.hasPrefix("diff --git ") {
            header = lines.next!
            if lines.next!.dropFirst("diff --git ".count).hasPrefix("\"") {
                throw .unsupported("quoted path in diff header")
            }
            lines.advance()
        }
        var newFileMode: FileMode?
        var deletedFileMode: FileMode?
        while let line = lines.next {
            if line.hasPrefix("index ") {
                try indexLine(line.dropFirst("index ".count))
            } else if line.hasPrefix("new file mode ") {
                newFileMode = try fileMode(line.dropFirst("new file mode ".count))
            } else if line.hasPrefix("deleted file mode ") {
                deletedFileMode = try fileMode(line.dropFirst("deleted file mode ".count))
            } else if line.hasPrefix("old mode") || line.hasPrefix("new mode") {
                throw .unsupported("mode change")
            } else if line.hasPrefix("rename ") || line.hasPrefix("copy ") || line.hasPrefix("similarity index")
                || line.hasPrefix("dissimilarity index")
            {
                throw .unsupported("rename or copy")
            } else if line.hasPrefix("GIT binary patch") || line.hasPrefix("Binary files ") {
                throw .unsupported("binary patch")
            } else {
                break
            }
            lines.advance()
        }
        let oldPath: String?
        let newPath: String?
        if lines.next?.hasPrefix("--- ") == true {
            let left = try path(lines.next!.dropFirst("--- ".count))
            lines.advance()
            guard lines.next?.hasPrefix("+++ ") == true else { throw .corrupted("expected a +++ line") }
            let right = try path(lines.next!.dropFirst("+++ ".count))
            // A common literal path such as a/file on both sides is a -p0 patch.
            // A git header or a matching a/ and b/ pair establishes the prefix convention.
            let paired = left?.hasPrefix("a/") == true && right?.hasPrefix("b/") == true
            let strip = header != nil || paired
            if strip {
                guard left?.hasPrefix("a/") != false, right?.hasPrefix("b/") != false else {
                    throw .corrupted("invalid git prefixes")
                }
                oldPath = left.map { String($0.dropFirst(2)) }
                newPath = right.map { String($0.dropFirst(2)) }
            } else {
                oldPath = left
                newPath = right
            }
            if let oldPath { try Repository.validate(oldPath) }
            if let newPath { try Repository.validate(newPath) }
            lines.advance()
        } else if newFileMode != nil || deletedFileMode != nil {
            // An empty file's creation or deletion has no ---/+++ lines and no hunks.
            guard let header else { throw .corrupted("empty file change without a diff header") }
            let name = try headerPath(header)
            oldPath = newFileMode != nil ? nil : name
            newPath = deletedFileMode != nil ? nil : name
        } else {
            throw .corrupted("expected a --- line")
        }
        if oldPath == nil, newPath == nil { throw .corrupted("both sides are /dev/null") }
        if let oldPath, let newPath, !oldPath.utf8.elementsEqual(newPath.utf8) { throw .unsupported("rename") }
        if let header {
            let name = (newPath ?? oldPath)!
            guard header.utf8.elementsEqual("diff --git a/\(name) b/\(name)".utf8) else {
                throw .corrupted("diff header does not match the file paths")
            }
        }
        if newFileMode != nil, oldPath != nil { throw .corrupted("new file mode on a modification") }
        if deletedFileMode != nil, newPath != nil { throw .corrupted("deleted file mode on a modification") }
        var hunks: [Hunk] = []
        var oldBudget = options.maximumFileSize
        var newBudget = options.maximumFileSize
        while lines.next?.hasPrefix("@@") == true {
            if lines.next!.hasPrefix("@@@") { throw .unsupported("combined diff") }
            hunks.append(try hunk(&lines, oldBudget: &oldBudget, newBudget: &newBudget))
        }
        if hunks.isEmpty, newFileMode == nil, deletedFileMode == nil {
            throw .corrupted("patch section without hunks")
        }
        // Lines that look like hunk content after the counts are satisfied are a miscounted
        // or truncated patch, not prose: git refuses them as corrupt. The mail signature
        // separator `-- ` is the one deletion-looking line a patch may end with.
        if let next = lines.next {
            if next.hasPrefix("+") || next.hasPrefix(" ") || next.hasPrefix("\\")
                || (next.hasPrefix("-") && next != "-- " && !next.hasPrefix("--- "))
            {
                throw .corrupted("unexpected line after hunk")
            }
        }
        if oldPath == nil, hunks.contains(where: { $0.oldCount != 0 }) {
            throw .corrupted("creation hunk with old lines")
        }
        if newPath == nil, hunks.contains(where: { $0.newCount != 0 }) {
            throw .corrupted("deletion hunk with new lines")
        }
        var file = File(
            oldPath: oldPath, newPath: newPath, createdMode: reverse ? deletedFileMode : newFileMode, hunks: hunks)
        if reverse {
            swap(&file.oldPath, &file.newPath)
            for k in file.hunks.indices { file.hunks[k].reverse() }
        }
        return file
    }

    /// The single path of a `diff --git a/P b/P` header whose two sides name the same file.
    private static func headerPath(_ header: String) throws(GitError) -> String {
        let prefix = "diff --git a/"
        guard header.hasPrefix(prefix) else { throw .corrupted("malformed diff header") }
        let bytes = Array(header.dropFirst(prefix.count).utf8)
        let n = (bytes.count - 3) / 2
        guard bytes.count >= 3, (bytes.count - 3) % 2 == 0, n > 0,
            bytes[n] == 0x20, bytes[n + 1] == 0x62, bytes[n + 2] == 0x2F,
            bytes[(n + 3)...].elementsEqual(bytes[..<n])
        else { throw .corrupted("malformed diff header") }
        let name = String(decoding: bytes[..<n], as: UTF8.self)
        try Repository.validate(name)
        return name
    }

    private static func path(_ text: Substring) throws(GitError) -> String? {
        var text = text
        if let tab = text.firstIndex(of: "\t") { text = text[..<tab] }
        if text == "/dev/null" { return nil }
        if text.hasPrefix("\"") { throw .unsupported("quoted path") }
        if text.hasPrefix("/") { throw .unsupported("absolute path") }
        let name = String(text)
        guard !name.isEmpty else { throw .corrupted("empty path") }
        try Repository.validate(name)
        return name
    }

    private static func fileMode(_ text: Substring) throws(GitError) -> FileMode {
        guard let value = UInt32(text, radix: 8), value == 0o100644 || value == 0o100755 else {
            throw .unsupported("unsupported file mode: \(text)")
        }
        return FileMode(rawValue: value)
    }

    /// `index <old>..<new> [<mode>]`. The IDs are not verified against the working tree; the mode
    /// must be a regular file, so submodule and symlink diffs are refused.
    private static func indexLine(_ text: Substring) throws(GitError) {
        let fields = text.split(separator: " ")
        guard let ids = fields.first, let range = ids.firstRange(of: "..") else {
            throw .corrupted("malformed index line")
        }
        for side in [ids[..<range.lowerBound], ids[range.upperBound...]] {
            guard !side.isEmpty, side.count <= 64, side.allSatisfy(\.isHexDigit) else {
                throw .corrupted("malformed index line")
            }
        }
        if fields.count > 1 { _ = try fileMode(fields[1]) }
    }

    private static func hunk(_ lines: inout Lines, oldBudget: inout Int, newBudget: inout Int) throws(GitError) -> Hunk
    {
        let fields = lines.next!.split(separator: " ")
        guard fields.count >= 4, fields[0] == "@@", fields[3] == "@@" else {
            throw .corrupted("malformed hunk header")
        }
        let (oldStart, oldCount) = try range(fields[1], sign: "-")
        let (newStart, newCount) = try range(fields[2], sign: "+")
        guard oldCount > 0 || newCount > 0 else { throw .corrupted("empty hunk") }
        lines.advance()
        var old = [UInt8](), new = [UInt8]()
        var left = oldCount, right = newCount
        var checkpoint = CancellationCheckpoint(every: 256)
        while left > 0 || right > 0 {
            try checkpoint.step()
            guard let line = lines.next else { throw .corrupted("truncated hunk") }
            let prefix = line.utf8.first ?? 32
            guard prefix == 32 || prefix == 43 || prefix == 45 else { throw .corrupted("invalid hunk line") }
            let content = line.utf8.dropFirst()
            if content.contains(0) { throw .unsupported("binary patch") }
            if content.starts(with: "Subproject commit ".utf8) { throw .unsupported("submodule") }
            lines.advance()
            let missing = lines.next == "\\ No newline at end of file"
            if missing { lines.advance() }
            if missing && content.isEmpty { throw .corrupted("empty unterminated line") }
            let size = content.count + (missing ? 0 : 1)
            if prefix != 43 {
                left -= 1
                guard left >= 0, !missing || left == 0 else { throw .corrupted("invalid old line count") }
                guard size <= oldBudget else { throw .unsupported("preimage too large") }
                oldBudget -= size
                old.append(contentsOf: content)
                if !missing { old.append(10) }
            }
            if prefix != 45 {
                right -= 1
                guard right >= 0, !missing || right == 0 else { throw .corrupted("invalid new line count") }
                guard size <= newBudget else { throw .unsupported("patched file too large") }
                newBudget -= size
                new.append(contentsOf: content)
                if !missing { new.append(10) }
            }
        }
        return Hunk(oldStart: oldStart, oldCount: oldCount, newStart: newStart, newCount: newCount, old: old, new: new)
    }

    private static func range(_ field: Substring, sign: Character) throws(GitError) -> (start: Int, count: Int) {
        guard field.first == sign else { throw .corrupted("malformed hunk range") }
        let body = field.dropFirst()
        let start: Int?
        let count: Int?
        if let comma = body.firstIndex(of: ",") {
            start = Int(body[..<comma])
            count = Int(body[body.index(after: comma)...])
        } else {
            start = Int(body)
            count = 1
        }
        guard let start, let count, start >= 0, count >= 0, start <= Int(Int32.max), count <= Int(Int32.max) - start,
            count == 0 || start >= 1
        else {
            throw .corrupted("malformed hunk range")
        }
        return (start, count)
    }
}

extension UnifiedPatch.File {
    /// Search only the unconsumed preimage. Emit unchanged spans and replacements once,
    /// so a later hunk cannot accidentally match text inserted by an earlier one.
    func apply(to current: [UInt8], maximumFileSize: Int) throws(GitError) -> (bytes: [UInt8], offsets: [Int]) {
        var checkpoint = CancellationCheckpoint(every: 256)
        var shift = 0, consumed = 0, previousEnd = 0
        var cursor = 0
        var offsets = [Int]()
        var result = [UInt8]()
        func append(_ bytes: ArraySlice<UInt8>) throws(GitError) {
            guard bytes.count <= maximumFileSize - result.count else { throw .unsupported("patched file too large") }
            result.append(contentsOf: bytes)
        }
        for hunk in hunks {
            try Cancellation.check()
            let start = hunk.oldCount == 0 ? hunk.oldStart : hunk.oldStart - 1
            guard start >= previousEnd else { throw .staleChange(path: path) }
            previousEnd = start + hunk.oldCount
            let stated = start + shift
            // Locate the center from the previous match, without allocating a line
            // table. Even a very distant coordinate stops at the actual end of file.
            func next(_ byte: Int) -> Int {
                current[byte...].firstIndex(of: 10).map { $0 + 1 } ?? current.count
            }
            var center = cursor, line = consumed
            while line < stated, center < current.count {
                try checkpoint.step()
                center = next(center)
                line += 1
            }
            // An insertion without any context has no evidence for relocation.
            // Do not silently append it or move it in front of an unterminated line.
            if hunk.oldCount == 0, line != stated || (center > 0 && current[center - 1] != 10) {
                throw .staleChange(path: path)
            }
            func matches(_ byte: Int) -> Bool {
                guard hunk.old.count <= current.count - byte else { return false }
                let end = byte + hunk.old.count
                if end < current.count {
                    if !hunk.old.isEmpty, hunk.old.last != 10 { return false }
                    if !hunk.new.isEmpty, hunk.new.last != 10 { return false }
                }
                if byte > 0, current[byte - 1] != 10 { return false }
                return current[byte..<end].elementsEqual(hunk.old)
            }
            var forward = center, backward = center, distance = 0
            var position = center, matchedLine = line
            while !matches(position) {
                try checkpoint.step()
                guard hunk.oldCount > 0, forward < current.count || backward > cursor else {
                    throw .staleChange(path: path)
                }
                distance += 1
                // Git searches forwards first on ties.
                if forward < current.count {
                    forward = next(forward)
                    if matches(forward) {
                        position = forward
                        matchedLine = line + distance
                        break
                    }
                }
                if backward > cursor {
                    backward = current[cursor..<(backward - 1)].lastIndex(of: 10).map { $0 + 1 } ?? cursor
                    position = backward
                    matchedLine = line - distance
                }
            }
            offsets.append(matchedLine - stated)
            shift = matchedLine - start
            try append(current[cursor..<position])
            try append(hunk.new[...])
            cursor = position + hunk.old.count
            consumed = matchedLine + hunk.oldCount
        }
        try append(current[cursor...])
        if isDeletion, !result.isEmpty { throw .staleChange(path: path) }
        return (result, offsets)
    }
}
