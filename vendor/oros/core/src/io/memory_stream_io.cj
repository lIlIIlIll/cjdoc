package oros.io

import oros.bytes.ByteView
import oros.time.Clock
import std.sync.AtomicInt64

/* The slot owns mutable storage. Capacity is a non-blocking snapshot. */
class ImmediateMemoryStream {
    let slot = ImmediateSlot()
    let storage: MemoryStream
    private let allocated: AtomicInt64

    init(storage: MemoryStream) {
        this.storage = storage
        this.allocated = AtomicInt64(storage.capacity)
    }

    prop capacity: Int64 { get() { allocated.load() } }

    func write(source: ByteView): Int64 {
        let count = storage.write(source)
        allocated.store(storage.capacity)
        count
    }

    func writeAt(offset: Int64, source: ByteView): Int64 {
        let count = storage.writeAt(offset, source)
        allocated.store(storage.capacity)
        count
    }

    func writeByte(value: Byte): Unit {
        storage.writeByte(value)
        allocated.store(storage.capacity)
    }

    func setLength(length: Int64): Unit {
        storage.setLength(length)
        allocated.store(storage.capacity)
    }

    func ensureCapacity(minimum: Int64): Unit {
        requireNonnegative(minimum, "minimum capacity")
        slot.exclusive({ =>
            storage.ensureCapacity(minimum)
            allocated.store(storage.capacity)
        })
    }

    func takeBytes(): Array<Byte> {
        slot.exclusive({ =>
            let content = storage.takeBytes()
            allocated.store(0)
            content
        })
    }
}

public class AsyncMemoryStream <: AsyncBufferedRead & AsyncByteWriter & AsyncReaderAt & AsyncWriterAt &
    AsyncSeekable & AsyncResizable {
    private let state: ImmediateMemoryStream

    public init(capacity!: Int64 = 0) { this(MemoryStream(capacity: capacity)) }
    private init(storage: MemoryStream) { state = ImmediateMemoryStream(storage) }

    public static func fromBytes(source: ByteView): AsyncMemoryStream { AsyncMemoryStream(MemoryStream.fromBytes(source)) }
    public prop clock: Clock { get() { memoryIOClock } }
    public prop capacity: Int64 { get() { state.capacity } }
    public func ensureCapacity(minimum: Int64): Unit { state.ensureCapacity(minimum) }
    public func toArray(): Array<Byte> { state.slot.exclusive({ => state.storage.toArray() }) }
    public func takeBytes(): Array<Byte> { state.takeBytes() }
    public func clone(): AsyncMemoryStream { state.slot.exclusive({ => AsyncMemoryStream(state.storage.clone()) }) }

    public func read(destination: Array<Byte>, options!: IOOptions = IOOptions()): Operation<Int64> {
        if (destination.size == 0) { return emptyMemoryOperation(options) }
        state.slot.start(options, { => state.storage.read(destination) })
    }

    public func readAt(offset: Int64, destination: Array<Byte>, options!: IOOptions = IOOptions()): Operation<Int64> {
        validatePositionedRange(offset, destination.size)
        if (destination.size == 0) { return emptyMemoryOperation(options) }
        state.slot.start(options, { => state.storage.readAt(offset, destination) })
    }

    public func peek(options!: IOOptions = IOOptions()): Operation<ByteView> {
        state.slot.start(options, { => state.storage.peek() })
    }

    public func readByte(options!: IOOptions = IOOptions()): Operation<Option<Byte>> {
        state.slot.start(options, { => state.storage.readByte() })
    }

    public func consume(count: Int64): Unit {
        requireNonnegative(count, "consume")
        if (count != 0) { state.slot.exclusive({ => state.storage.consume(count) }) }
    }

    public func write(source: ByteView, options!: IOOptions = IOOptions()): Operation<Int64> {
        if (source.size == 0) { return emptyMemoryOperation(options) }
        state.slot.start(options, { => state.write(source) })
    }

    public func writeAt(offset: Int64, source: ByteView, options!: IOOptions = IOOptions()): Operation<Int64> {
        validatePositionedRange(offset, source.size)
        if (source.size == 0) { return emptyMemoryOperation(options) }
        state.slot.start(options, { => state.writeAt(offset, source) })
    }

    public func writeByte(value: Byte, options!: IOOptions = IOOptions()): Operation<Unit> {
        state.slot.start(options, { => state.writeByte(value) })
    }

    public func seek(from: SeekFrom, options!: IOOptions = IOOptions()): Operation<Int64> {
        validateAbsoluteSeek(from)
        state.slot.start(options, { => state.storage.seek(from) })
    }

    public func position(options!: IOOptions = IOOptions()): Operation<Int64> {
        state.slot.start(options, { => state.storage.position })
    }

    public func length(options!: IOOptions = IOOptions()): Operation<Int64> {
        state.slot.start(options, { => state.storage.length })
    }

    public func setLength(length: Int64, options!: IOOptions = IOOptions()): Operation<Unit> {
        requireNonnegative(length, "length")
        state.slot.start(options, { => state.setLength(length) })
    }
}

public class DirectMemoryStream <: DirectBufferedRead & DirectByteWriter & DirectReaderAt & DirectWriterAt &
    DirectSeekable & DirectResizable {
    private let state: ImmediateMemoryStream

    public init(capacity!: Int64 = 0) { this(MemoryStream(capacity: capacity)) }
    private init(storage: MemoryStream) { state = ImmediateMemoryStream(storage) }

    public static func fromBytes(source: ByteView): DirectMemoryStream { DirectMemoryStream(MemoryStream.fromBytes(source)) }
    public prop clock: Clock { get() { memoryIOClock } }
    public prop capacity: Int64 { get() { state.capacity } }
    public func ensureCapacity(minimum: Int64): Unit { state.ensureCapacity(minimum) }
    public func toArray(): Array<Byte> { state.slot.exclusive({ => state.storage.toArray() }) }
    public func takeBytes(): Array<Byte> { state.takeBytes() }
    public func clone(): DirectMemoryStream { state.slot.exclusive({ => DirectMemoryStream(state.storage.clone()) }) }

    public func read(destination: Array<Byte>, options!: IOOptions = IOOptions()): Int64 {
        if (destination.size == 0) { options.checkClock(clock); return 0 }
        state.slot.run(options, { => state.storage.read(destination) })
    }

    public func readAt(offset: Int64, destination: Array<Byte>, options!: IOOptions = IOOptions()): Int64 {
        validatePositionedRange(offset, destination.size)
        if (destination.size == 0) { options.checkClock(clock); return 0 }
        state.slot.run(options, { => state.storage.readAt(offset, destination) })
    }

    public func peek(options!: IOOptions = IOOptions()): ByteView {
        state.slot.run(options, { => state.storage.peek() })
    }

    public func readByte(options!: IOOptions = IOOptions()): Option<Byte> {
        state.slot.run(options, { => state.storage.readByte() })
    }

    public func consume(count: Int64): Unit {
        requireNonnegative(count, "consume")
        if (count != 0) { state.slot.exclusive({ => state.storage.consume(count) }) }
    }

    public func write(source: ByteView, options!: IOOptions = IOOptions()): Int64 {
        if (source.size == 0) { options.checkClock(clock); return 0 }
        state.slot.run(options, { => state.write(source) })
    }

    public func writeAt(offset: Int64, source: ByteView, options!: IOOptions = IOOptions()): Int64 {
        validatePositionedRange(offset, source.size)
        if (source.size == 0) { options.checkClock(clock); return 0 }
        state.slot.run(options, { => state.writeAt(offset, source) })
    }

    public func writeByte(value: Byte, options!: IOOptions = IOOptions()): Unit {
        state.slot.run(options, { => state.writeByte(value) })
    }

    public func seek(from: SeekFrom, options!: IOOptions = IOOptions()): Int64 {
        validateAbsoluteSeek(from)
        state.slot.run(options, { => state.storage.seek(from) })
    }

    public func position(options!: IOOptions = IOOptions()): Int64 {
        state.slot.run(options, { => state.storage.position })
    }

    public func length(options!: IOOptions = IOOptions()): Int64 {
        state.slot.run(options, { => state.storage.length })
    }

    public func setLength(length: Int64, options!: IOOptions = IOOptions()): Unit {
        requireNonnegative(length, "length")
        state.slot.run(options, { => state.setLength(length) })
    }
}
