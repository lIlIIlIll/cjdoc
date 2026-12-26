package oros.io

import oros.bytes.ByteView
import oros.time.{Clock, SystemClock}

/*
 * Fixed-capacity in-memory pipe endpoints. Each factory creates one shared
 * state and returns thin endpoints over it. Capacity is exact: a full pipe
 * makes a non-empty write wait, and an open empty pipe makes a read wait.
 * Normal write shutdown lets readers drain then observe EOF; an abnormal
 * writer end makes pending and future reads BrokenPipe.
 */
public class AsyncPipeReader <: AsyncBufferedRead & AsyncResource {
    private let state: PipeState

    public prop clock: Clock { get() { state.clockSource() } }

    init(state: PipeState) { this.state = state }

    public func read(destination: Array<Byte>, options!: IOOptions = IOOptions()): Operation<Int64> {
        state.submitRead(destination, options)
    }

    public func peek(options!: IOOptions = IOOptions()): Operation<ByteView> { state.submitPeek(options) }

    public func readByte(options!: IOOptions = IOOptions()): Operation<Option<Byte>> {
        state.submitReadByte(options)
    }

    public func consume(count: Int64): Unit { state.consume(count) }

    public func close(options!: IOOptions = IOOptions()): Operation<Unit> { state.closeReader(options) }

    public func abort(): Operation<Unit> { state.abortReader() }

    public func isClosed(): Bool { state.readerIsClosed() }
}

public class AsyncPipeWriter <: AsyncByteWriter & AsyncFlusher & AsyncWriteShutdown & AsyncResource {
    private let state: PipeState

    public prop clock: Clock { get() { state.clockSource() } }

    init(state: PipeState) { this.state = state }

    public func write(source: ByteView, options!: IOOptions = IOOptions()): Operation<Int64> {
        state.submitWrite(source, options)
    }

    public func writeByte(value: Byte, options!: IOOptions = IOOptions()): Operation<Unit> {
        state.submitWriteByte(value, options)
    }

    public func flush(options!: IOOptions = IOOptions()): Operation<Unit> { state.submitFlush(options) }

    public func shutdownWrite(options!: IOOptions = IOOptions()): Operation<Unit> {
        state.shutdownWrite(options)
    }

    public func close(options!: IOOptions = IOOptions()): Operation<Unit> { state.closeWriter(options) }

    public func abort(): Operation<Unit> { state.abortWriter() }

    public func isClosed(): Bool { state.writerIsClosed() }
}

/*
 * Direct endpoints are the same state machine without a public Operation: each
 * call blocks the calling task on the committed result. Options reach the same
 * core, so a Direct caller can cancel or time out a waiting transfer.
 */
public class DirectPipeReader <: DirectBufferedRead & DirectResource {
    private let state: PipeState

    public prop clock: Clock { get() { state.clockSource() } }

    init(state: PipeState) { this.state = state }

    public func read(destination: Array<Byte>, options!: IOOptions = IOOptions()): Int64 {
        state.submitRead(destination, options).await()
    }

    public func peek(options!: IOOptions = IOOptions()): ByteView { state.submitPeek(options).await() }

    public func readByte(options!: IOOptions = IOOptions()): Option<Byte> { state.submitReadByte(options).await() }

    public func consume(count: Int64): Unit { state.consume(count) }

    public func close(options!: IOOptions = IOOptions()): Unit { state.closeReader(options, waiting: true).await() }

    public func abort(): Unit { state.abortReader(waiting: true).await() }

    public func isClosed(): Bool { state.readerIsClosed() }
}

public class DirectPipeWriter <: DirectByteWriter & DirectFlusher & DirectWriteShutdown & DirectResource {
    private let state: PipeState

    public prop clock: Clock { get() { state.clockSource() } }

    init(state: PipeState) { this.state = state }

    /** Current unread bytes; an empty snapshot does not prove consumption. */
    public prop queuedBytes: Int64 { get() { state.queuedBytes() } }

    /** Waits for the currently published bytes to be consumed by the reader.
     * Uses the ordinary write slot, including after `shutdownWrite`. */
    public func awaitConsumed(options!: IOOptions = IOOptions()): Unit { state.submitConsumption(options).await() }

    public func write(source: ByteView, options!: IOOptions = IOOptions()): Int64 {
        state.submitWrite(source, options).await()
    }

    public func writeByte(value: Byte, options!: IOOptions = IOOptions()): Unit {
        state.submitWriteByte(value, options).await()
    }

    public func flush(options!: IOOptions = IOOptions()): Unit { state.submitFlush(options).await() }

    public func shutdownWrite(options!: IOOptions = IOOptions()): Unit { state.shutdownWrite(options).await() }

    public func close(options!: IOOptions = IOOptions()): Unit { state.closeWriter(options, waiting: true).await() }

    public func abort(): Unit { state.abortWriter(waiting: true).await() }

    public func isClosed(): Bool { state.writerIsClosed() }
}

/* Creates one pipe pair; the two endpoints share this state and nothing else. */
public func pipeAsync(capacity: Int64): (AsyncPipeReader, AsyncPipeWriter) {
    let state = PipeState(capacity, SystemClock())
    (AsyncPipeReader(state), AsyncPipeWriter(state))
}

public func pipeDirect(capacity: Int64): (DirectPipeReader, DirectPipeWriter) {
    let state = PipeState(capacity, SystemClock())
    (DirectPipeReader(state), DirectPipeWriter(state))
}

/** Explicit clock binding for Direct composition; the ring and scope rules
 * are the same as `pipeDirect`. Deadlines must belong to this clock. */
public func pipeDirectOnClock(capacity: Int64, clock: Clock): (DirectPipeReader, DirectPipeWriter) {
    let state = PipeState(capacity, clock, bindClock: true)
    (DirectPipeReader(state), DirectPipeWriter(state))
}
