/// A growable block of plain values with exactly one owner.
///
/// The type cannot be copied, only moved or borrowed, so the compiler guarantees what manual
/// memory management leaves to care: the block is freed once, on every path out of a scope,
/// and nobody else writes to it. Unlike an array it has no reference count and no
/// copy-on-write check, and its address stays put until it grows. Positions are checked in
/// optimised builds too.
struct OwnedBuffer<Element: BitwiseCopyable>: ~Copyable {
    private var start: UnsafeMutablePointer<Element>
    private var capacity: Int
    private(set) var count: Int

    init(minimumCapacity: Int = 0) {
        capacity = max(minimumCapacity, 1)
        start = .allocate(capacity: capacity)
        count = 0
    }

    init(repeating value: Element, count: Int) {
        self.init(minimumCapacity: count)
        start.initialize(repeating: value, count: count)
        self.count = count
    }

    deinit {
        start.deallocate()
    }

    subscript(position: Int) -> Element {
        @inline(__always) get {
            precondition(UInt(bitPattern: position) < UInt(bitPattern: count), "position out of range")
            return start[position]
        }
        @inline(__always) set {
            precondition(UInt(bitPattern: position) < UInt(bitPattern: count), "position out of range")
            start[position] = newValue
        }
    }

    /// Like the plain subscript, checked in debug builds only: for loops where the check was
    /// measured to matter and the position is known to be valid.
    subscript(unchecked position: Int) -> Element {
        @inline(__always) get {
            assert(position >= 0 && position < count, "position out of range")
            return start[position]
        }
        @inline(__always) set {
            assert(position >= 0 && position < count, "position out of range")
            start[position] = newValue
        }
    }

    /// The elements in `range`, in place: valid until the buffer grows or goes away.
    @inline(__always)
    func pointer(to range: Range<Int>) -> UnsafeBufferPointer<Element> {
        precondition(range.lowerBound >= 0 && range.upperBound <= count, "range out of bounds")
        return UnsafeBufferPointer(start: start + range.lowerBound, count: range.count)
    }

    mutating func append(_ element: Element) {
        reserve(1)
        start[count] = element
        count += 1
    }

    /// Appends `elements`, which must not be part of this buffer, and returns where they are now.
    @discardableResult
    mutating func append(contentsOf elements: UnsafeBufferPointer<Element>) -> Range<Int> {
        reserve(elements.count)
        if let source = elements.baseAddress { (start + count).initialize(from: source, count: elements.count) }
        defer { count += elements.count }
        return count..<(count + elements.count)
    }

    /// Appends a copy of the elements the buffer already has in `range`.
    mutating func append(copyOf range: Range<Int>) {
        precondition(range.lowerBound >= 0 && range.upperBound <= count, "range out of bounds")
        reserve(range.count)
        (start + count).initialize(from: start + range.lowerBound, count: range.count)
        count += range.count
    }

    /// Forgets the elements and keeps the memory.
    mutating func removeAll() {
        count = 0
    }

    private mutating func reserve(_ additional: Int) {
        guard count + additional > capacity else { return }
        capacity = max(capacity * 2, count + additional)
        let grown = UnsafeMutablePointer<Element>.allocate(capacity: capacity)
        grown.moveInitialize(from: start, count: count)
        start.deallocate()
        start = grown
    }
}

/// `@unchecked`: with a single owner, sharing or sending the buffer is sharing or sending its elements.
extension OwnedBuffer: @unchecked Sendable where Element: Sendable {}
