package oros.io

import oros.bytes.ByteView

/*
 * Read-only cursor over a shared byte view. It copies nothing, so a caller that
 * mutates the original array changes what this reader returns. Its own cursor
 * may pass the end; reading then observes EOF.
 */
public class BytesReader <: BufferedRead & ReaderAt & Seekable & Sized {
    private let source: ByteView
    private var cursor: Int64 = 0

    public init(source: ByteView) { this.source = source }

    public prop position: Int64 {
        get() { cursor }
    }

    public prop length: Int64 {
        get() { source.size }
    }

    /* Empty when nothing remains; slicing at the end would be out of range. */
    public func peek(): ByteView {
        if (cursor >= source.size) { return ByteView.empty }
        source.slice(cursor, source.size - cursor)
    }

    public func consume(count: Int64): Unit {
        let available = if (cursor >= source.size) { 0 } else { source.size - cursor }
        if (count < 0 || count > available) {
            throw IllegalArgumentException("Consume past the exposed interval")
        }
        cursor += count
    }

    public func readByte(): Option<Byte> {
        let value = source.byteAt(cursor)
        if (let Some(_) <- value) { cursor++ }
        value
    }

    public func read(destination: Array<Byte>): Int64 {
        if (destination.size == 0 || cursor >= source.size) { return 0 }
        let available = source.size - cursor
        let count = if (destination.size < available) { destination.size } else { available }
        source.slice(cursor, count).copyTo(destination)
        cursor += count
        count
    }

    public func readAt(offset: Int64, destination: Array<Byte>): Int64 {
        if (offset < 0) { throw IllegalArgumentException("Negative read offset") }
        if (destination.size == 0 || offset >= source.size) { return 0 }
        let available = source.size - offset
        let count = if (destination.size < available) { destination.size } else { available }
        source.slice(offset, count).copyTo(destination)
        count
    }

    /* Subtraction-first so an extreme offset cannot overflow before rejection. */
    public func seek(from: SeekFrom): Int64 {
        let target = match (from) {
            case Begin(offset) => offset
            case Current(offset) =>
                if (offset > 0 && offset > Int64.Max - cursor) {
                    throw IllegalArgumentException("Seek target beyond the representable range")
                }
                if (offset < 0 && offset < -cursor) { throw IllegalArgumentException("Seek before the start") }
                cursor + offset
            case End(offset) =>
                if (offset > 0 && offset > Int64.Max - source.size) {
                    throw IllegalArgumentException("Seek target beyond the representable range")
                }
                if (offset < 0 && offset < -source.size) { throw IllegalArgumentException("Seek before the start") }
                source.size + offset
        }
        if (target < 0) { throw IllegalArgumentException("Seek before the start") }
        cursor = target
        target
    }
}
