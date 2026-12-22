/// Git's "offset" variable-length integer: big-endian base-128 where every
/// continuation adds one, used by `OFS_DELTA` entries and version 4 indexes.
/// - Parameter next: supplies the following byte, or `nil` at end of input.
func decodeOffsetVarint(_ next: () -> UInt8?) -> Int? {
    guard var byte = next() else { return nil }
    var value = Int(byte & 0x7F)
    while byte & 0x80 != 0 {
        guard value < 1 << 48, let following = next() else { return nil }
        byte = following
        value = ((value + 1) << 7) | Int(byte & 0x7F)
    }
    return value
}
