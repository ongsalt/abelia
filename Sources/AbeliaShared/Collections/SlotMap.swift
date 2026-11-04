// Target: O(1) insertion, O(1) deletion, O(1) access, no ordering

public struct SlotMap<Element: ~Copyable>: ~Copyable {
    public struct Key: Hashable {
        var generation: UInt32
        var index: UInt32
    }

    private var values: UnsafeMutableBufferPointer<Element> = .init(start: nil, count: 0)
    private var metadata: [SlotMetadata] = []

    private(set) public var count: Int = 0
    var nextEmptySlot: UInt32 = 0

    public var capacity: Int { values.count }
    public var isEmpty: Bool { count == 0 }

    public init() {}

    deinit {
        for i in metadata.indices where metadata[i].isOccupied {
            values.deinitializeElement(at: i)
        }
        values.deallocate()
    }

    public mutating func insert(_ value: consuming Element) -> Key {
        let index = Int(nextEmptySlot)

        // nextEmptySlot must be at most metadata.count
        if index == metadata.count {
            if index == values.count { grow() }
            metadata.append(SlotMetadata(nextEmptySlot: nextEmptySlot + 1))
        }

        values.initializeElement(at: index, to: value)
        metadata[index].generation &+= 1
        nextEmptySlot = metadata[index].nextEmptySlot
        count += 1

        return Key(generation: metadata[index].generation, index: UInt32(index))
    }

    // a stale key drops `value`
    public mutating func set(_ key: Key, to value: consuming Element) {
        guard let i = slotIndex(key) else { return }
        values[i] = value
    }

    public func contains(_ key: Key) -> Bool {
        slotIndex(key) != nil
    }

    // stale key is a fatal error
    public subscript(key: Key) -> Element {
        @_unsafeSelfDependentResult
        borrow { values[checkedIndex(key)] }

        @_unsafeSelfDependentResult
        mutate { &values[checkedIndex(key)] }
    }

    @_lifetime(borrow self)
    public func ref(_ key: Key) -> Ref<Element>? {
        guard let i = slotIndex(key) else { return nil }
        return Ref(unsafeAddress: UnsafePointer(values.baseAddress! + i), borrowing: self)
    }

    @_lifetime(&self)
    public mutating func mutableRef(_ key: Key) -> MutableRef<Element>? {
        guard let i = slotIndex(key) else { return nil }
        return MutableRef(unsafeAddress: values.baseAddress! + i, mutating: &self)
    }

    @discardableResult
    public mutating func remove(_ key: Key) -> Element? {
        guard let i = slotIndex(key) else { return nil }

        // wrapping, we only care about equality 
        metadata[i].generation &+= 1
        metadata[i].nextEmptySlot = nextEmptySlot
        nextEmptySlot = UInt32(i)
        count -= 1

        return values.moveElement(from: i)
    }

    public func forEach<E: Error>(_ body: (Key, borrowing Element) throws(E) -> Void)
        throws(E)
    {
        for i in metadata.indices where metadata[i].isOccupied {
            try body(Key(generation: metadata[i].generation, index: UInt32(i)), values[i])
        }
    }

    // generations are odd while occupied, and keys only ever carry odd ones,
    // so a matching generation also means the slot holds a value
    private func slotIndex(_ key: Key) -> Int? {
        let i = Int(key.index)
        guard i < metadata.count, metadata[i].generation == key.generation else { return nil }
        return i
    }

    private func checkedIndex(_ key: Key) -> Int {
        guard let i = slotIndex(key) else { fatalError("SlotMap: stale key") }
        return i
    }

    private mutating func grow() {
        let newValues = UnsafeMutableBufferPointer<Element>
            .allocate(capacity: Swift.max(4, values.count * 2))
        // only occupied slots are initialized, so move them one by one
        for i in metadata.indices where metadata[i].isOccupied {
            newValues.initializeElement(at: i, to: values.moveElement(from: i))
        }
        values.deallocate()
        values = newValues
    }

}

extension SlotMap where Element: Copyable {
    public func get(_ key: Key) -> Element? {
        guard let i = slotIndex(key) else { return nil }
        return values[i]
    }
}

extension SlotMap: Iterable where Element: ~Copyable {
    public struct BorrowingIterator: BorrowingIteratorProtocol, ~Escapable {
        private let values: UnsafeMutableBufferPointer<Element>
        private let metadata: [SlotMetadata]
        private var position = 0

        fileprivate init(_ map: borrowing SlotMap<Element>) {
            values = map.values
            metadata = map.metadata
        }

        @_lifetime(&self)
        public mutating func nextSpan(maxCount: Int) -> Span<Element> {
            while position < metadata.count, !metadata[position].isOccupied { position += 1 }

            let start = position
            while position < metadata.count, position - start < maxCount,
                metadata[position].isOccupied
            {
                position += 1
            }

            let span = Span(_unsafeElements: values.extracting(start..<position))
            return _overrideLifetime(span, copying: self)
        }
    }

    @_lifetime(borrow self)
    public func makeBorrowingIterator() -> BorrowingIterator {
        BorrowingIterator(self)
    }

    public var underestimatedCount: Int { count }
}

struct SlotMetadata {
    var generation: UInt32 = 0
    // only meaningful while the slot is empty
    var nextEmptySlot: UInt32 = 0

    // generation is odd while occupied
    var isOccupied: Bool { generation & 1 == 1 }
}
