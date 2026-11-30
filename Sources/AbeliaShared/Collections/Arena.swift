import Foundation

class Arena {
    let buffer: UnsafeMutableRawBufferPointer
    var currentOffset = 0
    init(size: Int = 10 * 1024 * 1024) {
        buffer = .allocate(byteCount: size, alignment: 64)
    }

    struct Handle<T> {
        let arena: Arena
        let offset: Int
        var pointer: UnsafeMutablePointer<T> {
            arena.buffer.baseAddress!.advanced(by: offset)
        }
        var pointee: T {
            borrow { pointer.pointee }
            mutate { &pointer.pointee }
        }
    }

    func allocate<T: BitwiseCopyable>(type: T.Type, count: Int = 1) -> Handle<T> {
        let alignment = MemoryLayout<T>.alignment
        var pad = currentOffset % alignment
        if pad != 0 { pad = alignment - pad }
        currentOffset += pad

        let allocationSize = MemoryLayout<T>.stride * count
        if currentOffset + allocationSize >= buffer.count {
            fatalError("[Arena] Out of memory")
        }

        defer { currentOffset += allocationSize }
        return Handle(arena: self, offset: currentOffset)
    }

    func put<T: BitwiseCopyable>(_ value: consuming T) -> Handle<T> {
        let handle = allocate(type: T.self)
        handle.pointer.initialize(to: value)
        return handle
    }

    func reset() {
        currentOffset = 0
    }
}
