// The types that own memory and files, and the code whose safety or result rests on arithmetic:
// each is compared with a plain implementation on random input.

import Foundation
import Testing

@testable import SwiftGit

@Suite struct MemorySafetyTests {
    @Test func ownedBufferKeepsItsElementsAsItGrows() {
        var buffer = OwnedBuffer<UInt8>()
        var expected: [UInt8] = []
        for round in 0..<200 {
            let piece = [UInt8](repeating: UInt8(truncatingIfNeeded: round), count: round % 7)
            let stored = piece.withUnsafeBufferPointer { buffer.append(contentsOf: $0) }
            #expect(stored == expected.count..<(expected.count + piece.count))
            expected += piece
            buffer.append(1)
            expected.append(1)
            // From its own storage, which moves when it grows.
            let copied = (expected.count / 2)..<min(expected.count, expected.count / 2 + 9)
            buffer.append(copyOf: copied)
            expected += Array(expected[copied])
        }
        #expect(Array(buffer.pointer(to: 0..<buffer.count)) == expected)
        buffer.removeAll()
        #expect(buffer.count == 0)
    }

    @Test func closesFilesAndSaysWhyOneDidNotOpen() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        try fixture.write("file", "content")
        let missing = FileDescriptor(opening: fixture.path + "/missing") == nil
        #expect(missing && errno == ENOENT)
        #expect(try FileSystem.contents(of: fixture.path + "/missing") == nil)
        #expect(try FileSystem.contents(of: fixture.path) == nil)
        // Far more files than a process may have open at once.
        for _ in 0..<20_000 { _ = try FileSystem.contents(of: fixture.path + "/file", limit: 1) }
    }

    @Test func fillsArraysAndReportsFailures() throws {
        let filled = try [UInt8](capacity: 8) { buffer in
            buffer[0] = 7
            return 1
        }
        #expect(filled == [7])
        let empty = try [UInt8](capacity: 0) { $0.count }
        #expect(empty.isEmpty)
        #expect(throws: GitError.bareRepository) {
            try [UInt8](capacity: 8, filledBy: { (_) throws(GitError) in throw .bareRepository })
        }
    }

    @Test func deltasFillTheirResultExactly() throws {
        func apply(_ delta: [UInt8]) throws -> [UInt8] {
            try delta.withSpan { (delta) throws(GitError) in try Delta.apply(delta, to: Array("base".utf8)) }
        }
        // Sizes 4 and 6: copy 2 bytes from offset 1, then insert 4.
        #expect(try apply([4, 6, 0x91, 1, 2, 4] + Array("wxyz".utf8)) == Array("aswxyz".utf8))
        #expect(try apply([4, 0]).isEmpty)
        for malformed: [UInt8] in [
            [4, 0, 1, 65], [4, 2, 1, 65], [4, 1, 2, 65, 66], [4, 2, 0x91, 3, 2], [4, 2, 0x91], [4, 2, 3, 65],
            [4, 1, 0],
            [5, 1, 1, 65], [4], [],
        ] {
            #expect(throws: GitError.self, "\(malformed)") { try apply(malformed) }
        }
    }

    @Test func budgetLeavesOutWhatAPlainSumDoes() {
        var generator = SeededGenerator(state: 5)
        for _ in 0..<500 {
            let sizes = (0..<Int.random(in: 0...12, using: &generator)).map { _ in
                Int.random(in: 0...9, using: &generator)
            }
            let limit = Int.random(in: 0...40, using: &generator)
            let budget = DiffBudget(limit: limit, count: sizes.count)
            var done = [Int](repeating: 0, count: sizes.count)
            for item in sizes.indices.shuffled(using: &generator) {
                let isSpent = done[..<item].reduce(0, +) > limit
                #expect(budget.isSpent(before: item) == isSpent)
                if isSpent { continue }
                budget.spend(sizes[item], on: item)
                done[item] = sizes[item]
            }
            var sum = 0
            let expected = sizes.firstIndex { size in
                sum += size
                return sum > limit
            }
            #expect(budget.firstOmitted == expected ?? sizes.count)
        }
    }

    @Test func similarityIsWhatAPlainLookupFinds() {
        var generator = SeededGenerator(state: 6)
        var lines = RenameDetector.LineSizes()
        func fingerprint() -> [UInt64] {
            let hashes = Set(
                (0..<Int.random(in: 0...30, using: &generator)).map { _ in
                    UInt64.random(in: 0...40, using: &generator)
                })
            return hashes.sorted().map { $0 << 32 | UInt64.random(in: 1...64, using: &generator) }
        }
        for _ in 0..<1000 {
            let source = fingerprint(), target = fingerprint()
            lines.replace(with: target)
            let sizes = Dictionary(uniqueKeysWithValues: target.map { ($0 >> 32, $0 & 0xFFFF_FFFF) })
            let shared = source.reduce(0) { $0 + Int(min($1 & 0xFFFF_FFFF, sizes[$1 >> 32] ?? 0)) }
            #expect(lines.sharedBytes(with: source) == shared)
        }
    }

    /// Files that resemble each other about equally: which of them git pairs up depends on the
    /// order it ranked them in, poor matches included.
    @Test(arguments: 1...6)
    func pairsLookAlikesTheWayGitDoes(seed: UInt64) throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        var generator = SeededGenerator(state: seed)
        func lookAlike() -> String {
            (0..<12).map { "line \($0) reads \(Int.random(in: 0...2, using: &generator))\n" }.joined()
        }
        for number in 0..<25 { try fixture.write("old/\(number)", lookAlike()) }
        let old = try fixture.commit("old")
        for number in 0..<25 {
            try fixture.remove("old/\(number)")
            try fixture.write("new/n\(number)", lookAlike())
        }
        let new = try fixture.commit("new")
        let repository = try fixture.openIsolated()
        let changes = try repository.changes(.between(repository.resolve(old), repository.resolve(new)))
        let renames = changes.filter { $0.kind == .renamed }
            .map { "R\(String(format: "%03d", $0.similarity ?? 0))\t\($0.oldPath ?? "")\t\($0.path)" }
        let expected = try fixture.git("diff", "--name-status", "-M", old, new).lines.filter { $0.hasPrefix("R") }
        #expect(!expected.isEmpty)
        #expect(renames.sorted() == expected.sorted())
    }

    /// Past the exact search too, what is kept of both sides is the same sequence.
    @Test func whatADiffKeepsIsTheSameOnBothSides() {
        var generator = SeededGenerator(state: 7)
        for round in 0..<300 {
            let alphabet = UInt32.random(in: 1...20, using: &generator)
            let length = round % 50 == 0 ? 3000 : 60
            func sequence() -> [UInt32] {
                (0..<Int.random(in: 0...length, using: &generator)).map { _ in
                    UInt32.random(in: 0..<alphabet, using: &generator)
                }
            }
            let old = sequence(), new = sequence()
            let changed = MyersDiff.changes(old: old, new: new, identifierCount: Int(alphabet))
            let oldKept = zip(old, changed.old).filter { !$0.1 }.map(\.0)
            let newKept = zip(new, changed.new).filter { !$0.1 }.map(\.0)
            #expect(oldKept == newKept)
        }
    }

    /// A commit whose packed copy is damaged is read from its loose copy, in walks and by header.
    @Test(arguments: [0, 2])
    func walksAroundADamagedPackedCommit(damagedByte: Int) throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let root = try #require(ObjectID(hex: try fixture.commit("root")))
        // Long enough for a walk to read only its start, and between the commits asked about,
        // which are read whole.
        try fixture.commit(String(repeating: "a long message ", count: 60))
        let id = try fixture.git("rev-parse", "HEAD")
        let loose = URL(fileURLWithPath: fixture.path + "/.git/objects/\(id.prefix(2))/\(id.dropFirst(2))")
        let copy = try Data(contentsOf: loose)
        let child = try #require(ObjectID(hex: try fixture.commit("child")))
        // Without deltas: reading the child as one would already fetch the other copy.
        try fixture.git("repack", "-a", "-d", "-q", "--window=0")

        let directory = fixture.path + "/.git/objects/pack/"
        let pack = try #require(
            try FileManager.default.contentsOfDirectory(atPath: directory).first { $0.hasSuffix(".pack") })
        let entry = try #require(
            try fixture.git("verify-pack", "-v", directory + pack).lines.first { $0.hasPrefix(id) })
        let offset = try #require(Int(entry.split(separator: " ")[4]))
        var bytes = try Data(contentsOf: URL(fileURLWithPath: directory + pack))
        // Byte 0 of the entry holds its type; its compressed data starts at byte 2.
        bytes[offset + damagedByte] = damagedByte == 0 ? bytes[offset] & 0x8F | 0x50 : 0xFF
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: directory + pack)
        try bytes.write(to: URL(fileURLWithPath: directory + pack))
        #expect(throws: GitError.self) { try fixture.openIsolated().log() }

        try FileManager.default.createDirectory(
            at: loose.deletingLastPathComponent(), withIntermediateDirectories: true)
        try copy.write(to: loose)
        let repository = try fixture.openIsolated()
        let commit = try #require(ObjectID(hex: id))
        #expect(try repository.aheadBehind(local: child, upstream: root) == (ahead: 2, behind: 0))
        #expect(try repository.log().map(\.id) == [child, commit, root])
        #expect(try fixture.openIsolated().objects.header(commit)?.type == .commit)
    }

    /// Two packs, each with a delta against an object only the other has: no such objects can
    /// exist, but a crafted repository can claim them.
    @Test func refusesDeltasThatDependOnEachOther() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let ids = [String(repeating: "11", count: 20), String(repeating: "22", count: 20)]
            .compactMap { ObjectID(hex: $0) }
        for (own, base) in [(ids[0], ids[1]), (ids[1], ids[0])] {
            func word(_ value: Int) -> [UInt8] { (0..<4).map { UInt8(truncatingIfNeeded: value >> (24 - 8 * $0)) } }
            // A delta of four bytes, stored uncompressed: sizes 1 and 1, insert "x".
            let delta: [UInt8] = [1, 1, 1, 0x78]
            let checksum = delta.reduce((1, 0)) { (($0.0 + Int($1)) % 65521, ($0.1 + $0.0 + Int($1)) % 65521) }
            let stream = [0x78, 0x01, 0x01, 4, 0, 0xFB, 0xFF] + delta + word(checksum.1 << 16 | checksum.0)
            let trailer = [UInt8](repeating: 0, count: 20)
            let pack = Array("PACK".utf8) + word(2) + word(1) + [0x74] + base.bytes + stream + trailer
            let fanout = (0..<256).flatMap { word($0 >= Int(own.bytes[0]) ? 1 : 0) }
            let index =
                [0xFF, 0x74, 0x4F, 0x63] + word(2) + fanout + own.bytes + word(0) + word(12) + trailer + trailer
            let name = fixture.path + "/.git/objects/pack/pack-\(own.hex)"
            try Data(pack).write(to: URL(fileURLWithPath: name + ".pack"))
            try Data(index).write(to: URL(fileURLWithPath: name + ".idx"))
        }
        let repository = try fixture.openIsolated()
        #expect(throws: GitError.self) { try repository.blob(ids[0]) }
        #expect(throws: GitError.self) { try repository.objects.header(ids[0]) }
    }
}
