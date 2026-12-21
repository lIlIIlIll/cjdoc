package oros.io

import oros.bytes.ByteView

/* One fixed read-ahead buffer shared by read, peek, consume, and readByte. */
public class BufferedReader<R> <: BufferedRead & Resource where R <: Reader {
    let input: R
    let capacity: Int64
    let leaveOpen: Bool
    var buffer: Option<Array<Byte>> = None
    var begin: Int64 = 0
    var end: Int64 = 0
    var pendingError: Option<IOException> = None
    var closed = false

    public init(input: R, capacity!: Int64 = 8192, leaveOpen!: Bool = true) {
        if (capacity <= 0) { throw IllegalArgumentException("Invalid buffer capacity") }
        this.input = input
        this.capacity = capacity
        this.leaveOpen = leaveOpen
        this.buffer = Some(Array<Byte>(capacity, repeat: 0))
    }

    public prop bufferedBytes: Int64 {
        get() { end - begin }
    }

    public func isClosed(): Bool { closed }

    public func close(): Unit {
        if (closed) { return }
        closed = true
        clearReadState()
        buffer = None
        if (!leaveOpen) {
            match (input as Resource) {
                case Some(resource) => resource.close()
                case None => ()
            }
        }
    }

    public func read(destination: Array<Byte>): Int64 {
        ensureOpen()
        if (destination.size == 0) { return 0 }
        if (begin < end) { return copyBuffered(destination) }
        if (pendingError.isSome()) { reportPendingError() }
        if (destination.size >= capacity) {
            return validateReadCount(input.read(destination), destination.size)
        }
        fillBuffer()
        if (begin < end) { return copyBuffered(destination) }
        0
    }

    public func peek(): ByteView {
        ensureOpen()
        if (begin < end) { return ByteView(currentBuffer()).slice(begin, end - begin) }
        if (pendingError.isSome()) { reportPendingError() }
        fillBuffer()
        if (begin < end) { return ByteView(currentBuffer()).slice(begin, end - begin) }
        ByteView.empty
    }

    public func consume(count: Int64): Unit {
        ensureOpen()
        let available = end - begin
        if (count < 0 || count > available) {
            throw IllegalArgumentException("Consume past the exposed interval")
        }
        begin += count
        resetWhenEmpty()
    }

    public func readByte(): Option<Byte> {
        ensureOpen()
        if (begin >= end) {
            if (pendingError.isSome()) { reportPendingError() }
            fillBuffer()
            if (begin >= end) { return None }
        }
        let value = ByteView(currentBuffer()).byteAt(begin)
        begin++
        resetWhenEmpty()
        value
    }

    func ensureOpen(): Unit {
        if (closed) { throw IOException(IOErrorKind.Closed, 0) }
    }
    func currentBuffer(): Array<Byte> {
        if (let Some(storage) <- buffer) { return storage }
        throw IOException(IOErrorKind.Closed, 0)
    }

    func clearReadState(): Unit {
        begin = 0
        end = 0
        pendingError = None
    }

    func resetWhenEmpty(): Unit {
        if (begin == end) {
            begin = 0
            end = 0
        }
    }

    private func copyBuffered(destination: Array<Byte>): Int64 {
        let available = end - begin
        let count = if (destination.size < available) { destination.size } else { available }
        let storage = currentBuffer()
        for (i in 0..count) { destination[i] = storage[begin + i] }
        begin += count
        resetWhenEmpty()
        count
    }

    private func fillBuffer(): Unit {
        try {
            let storage = currentBuffer()
            end = validateReadCount(input.read(storage), capacity)
        } catch (e: IOException) {
            if (e.transferred == 0) { throw e }
            if (e.transferred < 0 || e.transferred > capacity) {
                throw IllegalStateException("Reader reported an invalid transferred count")
            }
            end = e.transferred
            pendingError = Some(e)
        }
    }

    private func validateReadCount(count: Int64, destinationSize: Int64): Int64 {
        if (count < 0 || count > destinationSize) {
            throw IllegalStateException("Reader returned an invalid byte count")
        }
        count
    }

    private func reportPendingError(): Unit {
        if (let Some(error) <- pendingError) {
            pendingError = None
            throw IOException(error.kind, error.message, transferred: 0, causes: [error])
        }
    }
}

extend<R> BufferedReader<R> <: Seekable where R <: Seekable {
    public prop position: Int64 {
        get() {
            ensureOpen()
            input.position - bufferedBytes
        }
    }

    public func seek(from: SeekFrom): Int64 {
        ensureOpen()
        let unread = bufferedBytes
        match (from) {
            case Begin(offset) =>
                let physical = input.position
                let logical = physical - unread
                if (offset >= logical && offset <= physical) {
                    begin += offset - logical
                    resetWhenEmpty()
                    pendingError = None
                    offset
                } else {
                    let result = input.seek(from)
                    clearReadState()
                    result
                }
            case Current(offset) =>
                let physical = input.position
                let logical = physical - unread
                if (offset >= 0 && offset <= unread) {
                    begin += offset
                    resetWhenEmpty()
                    pendingError = None
                    logical + offset
                } else {
                    if (offset < Int64.Min + unread) {
                        throw IllegalArgumentException("Seek target beyond the representable range")
                    }
                    let result = input.seek(SeekFrom.Current(offset - unread))
                    clearReadState()
                    result
                }
            case End(offset) =>
                let result = input.seek(from)
                clearReadState()
                result
        }
    }
}

extend<R> BufferedReader<R> <: Sized where R <: Sized {
    public prop length: Int64 {
        get() {
            ensureOpen()
            input.length
        }
    }
}
