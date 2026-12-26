package oros.io

import oros.bytes.ByteView
import oros.time.Clock
import std.sync.AtomicInt64

class ImmediateByteQueue {
    let slot = ImmediateSlot()
    let storage: ByteQueue
    private let allocated: AtomicInt64
    private let queued = AtomicInt64(0)

    init(capacity: Int64) {
        storage = ByteQueue(capacity: capacity)
        allocated = AtomicInt64(capacity)
    }

    prop size: Int64 { get() { queued.load() } }
    prop capacity: Int64 { get() { allocated.load() } }

    func read(destination: Array<Byte>): Int64 {
        let count = storage.read(destination)
        if (count != 0) { queued.store(storage.size) }
        count
    }

    func readByte(): Option<Byte> {
        let byte = storage.readByte()
        if (byte.isSome()) { queued.store(storage.size) }
        byte
    }

    func consume(count: Int64): Unit {
        requireNonnegative(count, "consume")
        if (count == 0) { return }
        slot.exclusive({ =>
            storage.consume(count)
            queued.store(storage.size)
        })
    }

    func write(source: ByteView): Int64 {
        let count = storage.write(source)
        publishWrite()
        count
    }

    func writeByte(value: Byte): Unit {
        storage.writeByte(value)
        publishWrite()
    }

    private func publishWrite(): Unit {
        allocated.store(storage.capacity)
        queued.store(storage.size)
    }

    func reserve(additional: Int64): Unit {
        requireNonnegative(additional, "reservation")
        slot.exclusive({ =>
            storage.reserve(additional)
            allocated.store(storage.capacity)
        })
    }

    func clear(): Unit {
        slot.exclusive({ =>
            storage.clear()
            queued.store(0)
        })
    }

    func takeBytes(): Array<Byte> {
        slot.exclusive({ =>
            let content = storage.takeBytes()
            queued.store(0)
            allocated.store(0)
            content
        })
    }
}

public class AsyncByteQueue <: AsyncBufferedRead & AsyncByteWriter {
    private let state: ImmediateByteQueue

    public init(capacity!: Int64 = 0) { state = ImmediateByteQueue(capacity) }
    public prop clock: Clock { get() { memoryIOClock } }
    public prop size: Int64 { get() { state.size } }
    public prop capacity: Int64 { get() { state.capacity } }
    public func reserve(additional: Int64): Unit { state.reserve(additional) }
    public func clear(): Unit { state.clear() }
    public func toArray(): Array<Byte> { state.slot.exclusive({ => state.storage.toArray() }) }
    public func takeBytes(): Array<Byte> { state.takeBytes() }

    @When[test]
    func holdSlotForTest(body: () -> Unit): Unit { state.slot.exclusive(body) }

    public func read(destination: Array<Byte>, options!: IOOptions = IOOptions()): Operation<Int64> {
        if (destination.size == 0) { return emptyMemoryOperation(options) }
        state.slot.start(options, { => state.read(destination) })
    }

    public func readByte(options!: IOOptions = IOOptions()): Operation<Option<Byte>> {
        state.slot.start(options, { => state.readByte() })
    }

    public func peek(options!: IOOptions = IOOptions()): Operation<ByteView> {
        state.slot.start(options, { => state.storage.peek() })
    }

    public func consume(count: Int64): Unit { state.consume(count) }

    public func write(source: ByteView, options!: IOOptions = IOOptions()): Operation<Int64> {
        if (source.size == 0) { return emptyMemoryOperation(options) }
        state.slot.start(options, { => state.write(source) })
    }

    public func writeByte(value: Byte, options!: IOOptions = IOOptions()): Operation<Unit> {
        state.slot.start(options, { => state.writeByte(value) })
    }
}

public class DirectByteQueue <: DirectBufferedRead & DirectByteWriter {
    private let state: ImmediateByteQueue

    public init(capacity!: Int64 = 0) { state = ImmediateByteQueue(capacity) }
    public prop clock: Clock { get() { memoryIOClock } }
    public prop size: Int64 { get() { state.size } }
    public prop capacity: Int64 { get() { state.capacity } }
    public func reserve(additional: Int64): Unit { state.reserve(additional) }
    public func clear(): Unit { state.clear() }
    public func toArray(): Array<Byte> { state.slot.exclusive({ => state.storage.toArray() }) }
    public func takeBytes(): Array<Byte> { state.takeBytes() }

    @When[test]
    func holdSlotForTest(body: () -> Unit): Unit { state.slot.exclusive(body) }

    public func read(destination: Array<Byte>, options!: IOOptions = IOOptions()): Int64 {
        if (destination.size == 0) { options.checkClock(clock); return 0 }
        state.slot.run(options, { => state.read(destination) })
    }

    public func readByte(options!: IOOptions = IOOptions()): Option<Byte> {
        state.slot.run(options, { => state.readByte() })
    }

    public func peek(options!: IOOptions = IOOptions()): ByteView {
        state.slot.run(options, { => state.storage.peek() })
    }

    public func consume(count: Int64): Unit { state.consume(count) }

    public func write(source: ByteView, options!: IOOptions = IOOptions()): Int64 {
        if (source.size == 0) { options.checkClock(clock); return 0 }
        state.slot.run(options, { => state.write(source) })
    }

    public func writeByte(value: Byte, options!: IOOptions = IOOptions()): Unit {
        state.slot.run(options, { => state.writeByte(value) })
    }
}
