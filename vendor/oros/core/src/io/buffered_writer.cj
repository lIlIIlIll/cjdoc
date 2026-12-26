package oros.io

import oros.bytes.ByteView

/* Fixed-capacity write-ahead buffer for any synchronous Writer. */
public class BufferedWriter<W> <: ByteWriter & Flusher & Resource where W <: Writer {
    let output: W
    let capacity: Int64
    let leaveOpen: Bool
    var storage: Option<Array<Byte>> = None
    var begin: Int64 = 0
    var end: Int64 = 0
    var closed = false

    public init(output: W, capacity!: Int64 = 8192, leaveOpen!: Bool = true) {
        if (capacity <= 0) { throw IllegalArgumentException("Invalid buffer capacity") }
        this.output = output
        this.capacity = capacity
        this.leaveOpen = leaveOpen
        this.storage = Some(Array<Byte>(capacity, repeat: 0))
    }

    public prop bufferedBytes: Int64 {
        get() { if (closed) { 0 } else { end - begin } }
    }

    public func isClosed(): Bool { closed }

    public func write(source: ByteView): Int64 {
        ensureOpen()
        if (source.size == 0) { return 0 }
        ensureWriteRange(source.size)

        if (source.size >= capacity) {
            if (begin < end) {
                try {
                    drain()
                } catch (e: IOException) {
                    throw IOException(e.kind, e.message, transferred: 0, causes: [e])
                }
            }
            return writeDirect(source)
        }

        var accepted: Int64 = 0
        while (accepted < source.size) {
            if (end == capacity) {
                try {
                    drain()
                } catch (e: IOException) {
                    throw IOException(e.kind, e.message, transferred: accepted, causes: [e])
                }
            }
            let room = capacity - end
            let remaining = source.size - accepted
            let count = if (room < remaining) { room } else { remaining }
            let bytes = pendingStorage()
            for (i in 0..count) { bytes[end + i] = source[accepted + i] }
            end += count
            accepted += count
        }
        accepted
    }

    public func writeByte(value: Byte): Unit {
        ensureOpen()
        ensureWriteRange(1)
        if (end == capacity) {
            try {
                drain()
            } catch (e: IOException) {
                throw IOException(e.kind, e.message, transferred: 0, causes: [e])
            }
        }
        pendingStorage()[end] = value
        end++
    }

    public func flush(): Unit {
        ensureOpen()
        let transferred = drain()
        if (let Some(flusher) <- (output as Flusher)) {
            try {
                flusher.flush()
            } catch (e: IOException) {
                throw IOException(e.kind, e.message, transferred: transferred, causes: [e])
            }
        }
    }

    public func close(): Unit {
        if (closed) { return }
        var flushFailure: Option<IOException> = None
        var closeFailure: Option<IOException> = None
        var programFailure: Option<Exception> = None
        var errorFailure: Option<Error> = None

        try {
            flush()
        } catch (e: IOException) {
            flushFailure = Some(e)
        } catch (e: Exception) {
            programFailure = Some(e)
        } catch (e: Error) {
            errorFailure = Some(e)
        }

        closed = true
        begin = 0
        end = 0
        storage = None

        if (!leaveOpen) {
            try {
                match (output as Resource) {
                    case Some(resource) => resource.close()
                    case None => ()
                }
            } catch (e: IOException) {
                closeFailure = Some(e)
            } catch (e: Exception) {
                if (programFailure.isNone() && errorFailure.isNone()) {
                    programFailure = Some(e)
                }
            } catch (e: Error) {
                if (programFailure.isNone() && errorFailure.isNone()) {
                    errorFailure = Some(e)
                }
            }
        }

        if (let Some(e) <- programFailure) { throw e }
        if (let Some(e) <- errorFailure) { throw e }
        if (let Some(first) <- flushFailure) {
            if (let Some(second) <- closeFailure) {
                throw IOException(first.kind, first.message, transferred: 0, causes: [first, second])
            }
            throw IOException(first.kind, first.message, transferred: 0, causes: [first])
        }
        if (let Some(e) <- closeFailure) {
            throw IOException(e.kind, e.message, transferred: 0, causes: [e])
        }
    }
    private func ensureWriteRange(count: Int64): Unit {
        if (let Some(seekable) <- (output as Seekable)) {
            let base = seekable.position
            if (base < 0) { throw IOException(IOErrorKind.LimitExceeded, 0) }
            let pending = end - begin
            if (pending > Int64.Max - base) {
                throw IOException(IOErrorKind.LimitExceeded, 0)
            }
            let logicalPosition = base + pending
            if (count > Int64.Max - logicalPosition) {
                throw IOException(IOErrorKind.LimitExceeded, 0)
            }
        }
    }


    func ensureOpen(): Unit {
        if (closed) { throw IOException(IOErrorKind.Closed, 0) }
    }

    private func pendingStorage(): Array<Byte> {
        if (let Some(bytes) <- storage) { return bytes }
        throw IOException(IOErrorKind.Closed, 0)
    }

    private func writeDirect(source: ByteView): Int64 {
        try {
            let written = output.write(source)
            if (written < 0 || written > source.size) {
                throw IllegalStateException("Writer returned an invalid byte count")
            }
            written
        } catch (e: IOException) {
            if (e.transferred < 0 || e.transferred > source.size) {
                throw IllegalStateException("Writer reported an invalid transferred count")
            }
            throw e
        }
    }

    private func drain(): Int64 {
        let initialBegin = begin
        while (begin < end) {
            let remaining = end - begin
            var written: Int64 = 0
            try {
                written = output.write(ByteView(pendingStorage()).slice(begin, remaining))
            } catch (e: IOException) {
                if (e.transferred < 0 || e.transferred > remaining) {
                    throw IllegalStateException("Writer reported an invalid transferred count")
                }
                let transferred = begin - initialBegin + e.transferred
                begin += e.transferred
                if (begin == end) {
                    begin = 0
                    end = 0
                }
                throw IOException(e.kind, e.message, transferred: transferred, causes: [e])
            }
            if (written < 0 || written > remaining) {
                throw IllegalStateException("Writer returned an invalid byte count")
            }
            if (written == 0) {
                throw IOException(IOErrorKind.WriteZero, "Writer made no progress",
                    transferred: begin - initialBegin)
            }
            begin += written
        }
        let transferred = end - initialBegin
        begin = 0
        end = 0
        transferred
    }
}

extend<W> BufferedWriter<W> <: Seekable where W <: Seekable {
    public prop position: Int64 {
        get() {
            ensureOpen()
            let base = output.position
            let pending = bufferedBytes
            if (base < 0 || pending > Int64.Max - base) {
                throw IOException(IOErrorKind.LimitExceeded, 0)
            }
            base + pending
        }
    }

    public func seek(from: SeekFrom): Int64 {
        ensureOpen()
        match (from) {
            case Begin(offset) =>
                flush()
                output.seek(SeekFrom.Begin(offset))
            case Current(offset) =>
                let base = position
                if (offset > 0 && base > Int64.Max - offset) {
                    throw IllegalArgumentException("Seek target exceeds the representable range")
                }
                if (offset < 0 && offset < -base) {
                    throw IllegalArgumentException("Negative seek target")
                }
                let target = base + offset
                if (target < 0) { throw IllegalArgumentException("Negative seek target") }
                flush()
                output.seek(SeekFrom.Begin(target))
            case End(offset) =>
                flush()
                output.seek(SeekFrom.End(offset))
        }
    }
}

extend<W> BufferedWriter<W> <: Sized where W <: Seekable & Sized {
    public prop length: Int64 {
        get() {
            ensureOpen()
            let physicalLength = output.length
            let pending = bufferedBytes
            if (pending == 0) { return physicalLength }
            let logicalPosition = position
            if (logicalPosition > physicalLength) { logicalPosition } else { physicalLength }
        }
    }
}
