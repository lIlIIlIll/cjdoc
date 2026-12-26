package oros.io

import oros.bytes.ByteView
import oros.time.Clock

public class AsyncBytesReader <: AsyncBufferedRead & AsyncReaderAt & AsyncSeekable & AsyncSized {
    private let storage: BytesReader
    private let slot = ImmediateSlot()

    public init(source: ByteView) { storage = BytesReader(source) }
    public prop clock: Clock { get() { memoryIOClock } }

    public func read(destination: Array<Byte>, options!: IOOptions = IOOptions()): Operation<Int64> {
        if (destination.size == 0) { return emptyMemoryOperation(options) }
        slot.start(options, { => storage.read(destination) })
    }

    public func readAt(offset: Int64, destination: Array<Byte>, options!: IOOptions = IOOptions()): Operation<Int64> {
        validatePositionedRange(offset, destination.size)
        if (destination.size == 0) { return emptyMemoryOperation(options) }
        slot.start(options, { => storage.readAt(offset, destination) })
    }

    public func peek(options!: IOOptions = IOOptions()): Operation<ByteView> {
        slot.start(options, { => storage.peek() })
    }

    public func readByte(options!: IOOptions = IOOptions()): Operation<Option<Byte>> {
        slot.start(options, { => storage.readByte() })
    }

    public func consume(count: Int64): Unit {
        requireNonnegative(count, "consume")
        if (count != 0) { slot.exclusive({ => storage.consume(count) }) }
    }

    public func position(options!: IOOptions = IOOptions()): Operation<Int64> {
        slot.start(options, { => storage.position })
    }

    public func seek(from: SeekFrom, options!: IOOptions = IOOptions()): Operation<Int64> {
        validateAbsoluteSeek(from)
        slot.start(options, { => storage.seek(from) })
    }

    public func length(options!: IOOptions = IOOptions()): Operation<Int64> {
        slot.start(options, { => storage.length })
    }
}

public class DirectBytesReader <: DirectBufferedRead & DirectReaderAt & DirectSeekable & DirectSized {
    private let storage: BytesReader
    private let slot = ImmediateSlot()

    public init(source: ByteView) { storage = BytesReader(source) }
    public prop clock: Clock { get() { memoryIOClock } }

    public func read(destination: Array<Byte>, options!: IOOptions = IOOptions()): Int64 {
        if (destination.size == 0) { options.checkClock(clock); return 0 }
        slot.run(options, { => storage.read(destination) })
    }

    public func readAt(offset: Int64, destination: Array<Byte>, options!: IOOptions = IOOptions()): Int64 {
        validatePositionedRange(offset, destination.size)
        if (destination.size == 0) { options.checkClock(clock); return 0 }
        slot.run(options, { => storage.readAt(offset, destination) })
    }

    public func peek(options!: IOOptions = IOOptions()): ByteView {
        slot.run(options, { => storage.peek() })
    }

    public func readByte(options!: IOOptions = IOOptions()): Option<Byte> {
        slot.run(options, { => storage.readByte() })
    }

    public func consume(count: Int64): Unit {
        requireNonnegative(count, "consume")
        if (count != 0) { slot.exclusive({ => storage.consume(count) }) }
    }

    public func position(options!: IOOptions = IOOptions()): Int64 {
        slot.run(options, { => storage.position })
    }

    public func seek(from: SeekFrom, options!: IOOptions = IOOptions()): Int64 {
        validateAbsoluteSeek(from)
        slot.run(options, { => storage.seek(from) })
    }

    public func length(options!: IOOptions = IOOptions()): Int64 {
        slot.run(options, { => storage.length })
    }
}
