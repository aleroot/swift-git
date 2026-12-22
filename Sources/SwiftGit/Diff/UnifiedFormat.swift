extension FilePatch {
    /// This file's patch in `git diff` format.
    public var unifiedText: String {
        var bytes: [UInt8] = []
        write(to: &bytes)
        return String(decoding: bytes, as: UTF8.self)
    }

    /// Appends the patch in `git diff` format, as UTF-8.
    func write(to output: inout [UInt8]) {
        let oldPath = change.oldPath ?? change.path
        let old = change.old, new = change.new
        if let old, let new, old.mode.kind != new.mode.kind {
            // git writes a change of file type as a deletion followed by an addition.
            let deletion = FileChange(kind: .deleted, path: change.path, old: old, new: nil)
            let addition = FileChange(kind: .added, path: change.path, old: nil, new: new)
            FilePatch(
                change: deletion, hunks: hunks.filter { $0.newCount == 0 }, isBinary: oldSideIsBinary ?? isBinary,
                oldAbbreviation: oldAbbreviation
            ).write(to: &output)
            FilePatch(
                change: addition, hunks: hunks.filter { $0.oldCount == 0 }, isBinary: newSideIsBinary ?? isBinary,
                newAbbreviation: newAbbreviation
            ).write(to: &output)
            return
        }
        output.append(contentsOf: "diff --git \(Self.quoted("a/" + oldPath)) \(Self.quoted("b/" + change.path))\n".utf8)

        switch (old, new) {
        case (nil, let new?): output.append(contentsOf: "new file mode \(new.mode)\n".utf8)
        case (let old?, nil): output.append(contentsOf: "deleted file mode \(old.mode)\n".utf8)
        case (let old?, let new?) where old.mode != new.mode:
            output.append(contentsOf: "old mode \(old.mode)\nnew mode \(new.mode)\n".utf8)
        default: break
        }
        if change.kind == .renamed {
            output.append(
                contentsOf:
                    "similarity index \(change.similarity ?? 100)%\nrename from \(Self.quoted(oldPath))\nrename to \(Self.quoted(change.path))\n"
                    .utf8)
        }

        // A missing side is the all-zero ID, so a deleted entry that recorded the all-zero ID
        // has no `index` line either.
        let byteCount = (old?.id ?? new?.id)?.byteCount ?? 20
        let oldID = old == nil ? ObjectID(zeroOfByteCount: byteCount) : old?.id
        let newID = new == nil ? ObjectID(zeroOfByteCount: byteCount) : new?.id
        if let oldID, oldID == newID {
            // A pure rename or mode change has no content section, and only a
            // submodule can differ (by being dirty) while naming the same object.
            if hunks.isEmpty { return }
        } else {
            let sharedMode = old?.mode == new?.mode ? old.map { " \($0.mode)" } ?? "" : ""
            let oldName = oldAbbreviation ?? Self.abbreviation(oldID)
            let newName = newAbbreviation ?? Self.abbreviation(newID)
            output.append(contentsOf: "index \(oldName)..\(newName)\(sharedMode)\n".utf8)
        }

        let oldName = old == nil ? "/dev/null" : Self.quoted("a/" + oldPath)
        let newName = new == nil ? "/dev/null" : Self.quoted("b/" + change.path)
        if isBinary {
            output.append(contentsOf: "Binary files \(oldName) and \(newName) differ\n".utf8)
        } else if !hunks.isEmpty {
            // Like git, a tab ends a name with a space in it, for tools that split at spaces.
            let oldEnd = oldName.contains(" ") ? "\t" : "", newEnd = newName.contains(" ") ? "\t" : ""
            output.append(contentsOf: "--- \(oldName)\(oldEnd)\n+++ \(newName)\(newEnd)\n".utf8)
            for hunk in hunks { hunk.write(to: &output) }
        }
    }

    /// A path as git writes it in patches with `core.quotePath=false`: as is, unless it
    /// contains a quote, a backslash or a control character, which a C-style string escapes.
    /// Other bytes, including UTF-8, are left alone, so names stay readable.
    static func quoted(_ path: String) -> String {
        let bytes = Array(path.utf8)
        guard bytes.contains(where: { $0 < 0x20 || $0 == 0x7F || $0 == UInt8(ascii: "\"") || $0 == UInt8(ascii: "\\") })
        else { return path }
        var quoted: [UInt8] = [UInt8(ascii: "\"")]
        for byte in bytes {
            let escape: Unicode.Scalar? =
                switch byte {
                case 0x07: "a"
                case 0x08: "b"
                case 0x09: "t"
                case 0x0A: "n"
                case 0x0B: "v"
                case 0x0C: "f"
                case 0x0D: "r"
                case UInt8(ascii: "\""): "\""
                case UInt8(ascii: "\\"): "\\"
                default: nil
                }
            if let escape {
                quoted += [UInt8(ascii: "\\"), UInt8(ascii: escape)]
            } else if byte < 0x20 || byte == 0x7F {
                quoted += [UInt8(ascii: "\\"), 0x30 + byte >> 6, 0x30 + (byte >> 3) & 7, 0x30 + byte & 7]
            } else {
                quoted.append(byte)
            }
        }
        quoted.append(UInt8(ascii: "\""))
        return String(decoding: quoted, as: UTF8.self)
    }

    private static func abbreviation(_ id: ObjectID?) -> String {
        id?.abbreviated() ?? "0000000"
    }
}

extension Hunk {
    /// The hunk header followed by its lines, each prefixed with ` `, `+` or `-`.
    public var unifiedText: String {
        var bytes: [UInt8] = []
        write(to: &bytes)
        return String(decoding: bytes, as: UTF8.self)
    }

    func write(to output: inout [UInt8]) {
        output.append(contentsOf: header.utf8)
        output.append(0x0A)
        for line in lines {
            switch line.kind {
            case .context: output.append(UInt8(ascii: " "))
            case .addition: output.append(UInt8(ascii: "+"))
            case .deletion: output.append(UInt8(ascii: "-"))
            }
            output.append(contentsOf: line.text.utf8)
            output.append(0x0A)
            if line.isMissingNewline { output.append(contentsOf: Self.missingNewline) }
        }
    }

    private static let missingNewline = Array("\\ No newline at end of file\n".utf8)
}

extension Diff {
    /// The diff in `git diff` format, suitable for display or as input to a model.
    public var unifiedText: String {
        // Each file is written on its own, on several cores when there are many.
        var parts = [[UInt8]](repeating: [], count: patches.count)
        parts.withUnsafeMutableBufferPointer { parts in
            // Each patch writes its own element.
            // Formatting is quick next to computing the diff: it is not worth stopping.
            Parallel.forEachToCompletion(patches.count, minimumPerWorker: 16) { _, item in
                patches[item].write(to: &parts[item])
            }
        }
        let count = parts.reduce(0) { $0 + $1.count }
        return String(unsafeUninitializedCapacity: count) { buffer in
            var offset = 0
            for part in parts {
                _ = UnsafeMutableBufferPointer(rebasing: buffer[offset...]).initialize(fromContentsOf: part)
                offset += part.count
            }
            return count
        }
    }
}
