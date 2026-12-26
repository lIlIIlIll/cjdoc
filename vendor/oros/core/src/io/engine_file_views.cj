package oros.io

import oros.bytes.ByteView
import oros.time.Clock

public struct FileViews {
    public let async: AsyncFile
    public let direct: DirectFile

    init(state: FileState) {
        this.async = AsyncFile(state)
        this.direct = DirectFile(this.async)
    }
}

public class AsyncFile <: AsyncReader & AsyncWriter & AsyncSeekable & AsyncSized & AsyncReaderAt &
    AsyncWriterAt & AsyncResource & AsyncFlusher {
    private let state: FileState

    public prop clock: Clock { get() { state.engine.clockSource() } }

    init(state: FileState) { this.state = state }

    private func run(request: OperationRequest, options: IOOptions, empty!: Bool = false): Operation<Int64> {
        state.engine.start(state, request, options, empty, { n => n })
    }

    private func checkOffset(offset: Int64, size: Int64): Unit {
        if (offset < 0 || size > Int64.Max - offset) { throw IllegalArgumentException("Invalid positioned range") }
    }

    private func bounded(size: Int64): Int64 {
        let capacity = state.capabilities.maxPayloadBytes
        if (size <= capacity) { size } else { capacity }
    }

    public func read(destination: Array<Byte>, options!: IOOptions = IOOptions()): Operation<Int64> {
        run(OperationRequest.ReadSeq(destination, bounded(destination.size)), options, empty: destination.size == 0)
    }

    public func readAt(offset: Int64, destination: Array<Byte>, options!: IOOptions = IOOptions()): Operation<Int64> {
        checkOffset(offset, destination.size)
        run(OperationRequest.ReadAt(offset, destination, bounded(destination.size)), options, empty: destination.size == 0)
    }

    public func write(source: ByteView, options!: IOOptions = IOOptions()): Operation<Int64> {
        run(OperationRequest.WriteSeq(source.slice(0, bounded(source.size))), options, empty: source.size == 0)
    }

    public func writeAt(offset: Int64, source: ByteView, options!: IOOptions = IOOptions()): Operation<Int64> {
        checkOffset(offset, source.size)
        run(OperationRequest.WriteAt(offset, source.slice(0, bounded(source.size))), options, empty: source.size == 0)
    }

    public func seek(from: SeekFrom, options!: IOOptions = IOOptions()): Operation<Int64> {
        if (let SeekFrom.Begin(offset) <- from) {
            if (offset < 0) { throw IllegalArgumentException("Negative absolute position") }
        }
        run(OperationRequest.Seek(from), options)
    }

    public func position(options!: IOOptions = IOOptions()): Operation<Int64> { run(OperationRequest.Position, options) }

    public func length(options!: IOOptions = IOOptions()): Operation<Int64> { run(OperationRequest.Length, options) }

    public func flush(options!: IOOptions = IOOptions()): Operation<Unit> {
        state.engine.start(state, OperationRequest.Flush, options, false, { _ => () })
    }

    public func close(options!: IOOptions = IOOptions()): Operation<Unit> { state.engine.terminal(state, options, false) }

    public func abort(): Operation<Unit> { state.engine.terminal(state, IOOptions(), true) }

    public func isClosed(): Bool { state.engine.isClosed(state) }
}

public class DirectFile <: DirectReader & DirectWriter & DirectSeekable & DirectSized & DirectReaderAt &
    DirectWriterAt & DirectResource & DirectFlusher {
    private let file: AsyncFile

    public prop clock: Clock { get() { file.clock } }

    init(file: AsyncFile) { this.file = file }

    public func read(destination: Array<Byte>, options!: IOOptions = IOOptions()): Int64 {
        file.read(destination, options: options).await()
    }

    public func readAt(offset: Int64, destination: Array<Byte>, options!: IOOptions = IOOptions()): Int64 {
        file.readAt(offset, destination, options: options).await()
    }

    public func write(source: ByteView, options!: IOOptions = IOOptions()): Int64 { file.write(source, options: options).await() }

    public func writeAt(offset: Int64, source: ByteView, options!: IOOptions = IOOptions()): Int64 {
        file.writeAt(offset, source, options: options).await()
    }

    public func seek(from: SeekFrom, options!: IOOptions = IOOptions()): Int64 { file.seek(from, options: options).await() }

    public func position(options!: IOOptions = IOOptions()): Int64 { file.position(options: options).await() }

    public func length(options!: IOOptions = IOOptions()): Int64 { file.length(options: options).await() }

    public func flush(options!: IOOptions = IOOptions()): Unit { file.flush(options: options).await() }

    public func close(options!: IOOptions = IOOptions()): Unit { file.close(options: options).await() }

    public func abort(): Unit { file.abort().await() }

    public func isClosed(): Bool { file.isClosed() }
}
