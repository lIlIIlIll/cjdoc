package oros.io

import oros.bytes.ByteView

/*
 * Writable, seekable memory storage. The instance owns its bytes: a shared
 * input array is copied on construction, so external writes cannot corrupt the
 * stream's state machine.
 *
 * Position and length move independently. Writing past `length` zero-fills the
 * hole, and truncating never re-exposes bytes that were dropped.
 */
public class MemoryStream <: Reader & Writer & ByteWriter & Seekable & Sized & Resizable & Flusher
    & ReaderAt & WriterAt & BufferedRead {
    private var bytes: Array<Byte>
    private var used: Int64 = 0
    private var cursor: Int64 = 0

    public init(capacity!: Int64 = 0) {
        if (capacity < 0) { throw IllegalArgumentException("Negative capacity") }
        bytes = Array<Byte>(capacity, repeat: 0)
    }

    /* Copies once; the new stream shares nothing with the source view. */
    public static func fromBytes(source: ByteView): MemoryStream {
        let stream = MemoryStream(capacity: source.size)
        stream.used = source.size
        stream.copyInto(source)
        stream
    }

    public prop capacity: Int64 {
        get() { bytes.size }
    }

    /* Absolute lower bound on capacity; never changes length or position. */
    public func ensureCapacity(minimum: Int64): Unit {
        if (minimum < 0) { throw IllegalArgumentException("Negative minimum capacity") }
        if (minimum > bytes.size) { grow(minimum) }
    }

    /* Whole logical content, not the suffix from the cursor. */
    public func toArray(): Array<Byte> {
        let copy = Array<Byte>(used, repeat: 0)
        for (i in 0..used) { copy[i] = bytes[i] }
        copy
    }

    /* Transfers content and resets the stream, keeping no reference to it. */
    public func takeBytes(): Array<Byte> {
        let empty = Array<Byte>()
        let content = if (used == 0) {
            empty
        } else if (used == bytes.size) {
            bytes
        } else {
            bytes.slice(0, used)
        }
        bytes = empty
        used = 0
        cursor = 0
        content
    }

    @When[test]
    func takeBytesBackingForTest(): Array<Byte> { bytes }

    public func clone(): MemoryStream {
        let copy = MemoryStream(capacity: used)
        copy.used = used
        for (i in 0..used) { copy.bytes[i] = bytes[i] }
        copy.cursor = cursor
        copy
    }

    private func copyInto(source: ByteView): Unit {
        for (i in 0..source.size) { bytes[i] = source[i] }
    }

    public prop position: Int64 {
        get() { cursor }
    }

    public prop length: Int64 {
        get() { used }
    }

    /*
     * Stored bytes from `position` to the end. The view shares this stream's
     * storage, so a later write may change what it reads.
     */
    /*
     * An empty view whenever nothing remains. Slicing at a cursor beyond the
     * backing array's capacity would fail, so the empty case is returned
     * directly instead of being derived from a zero length.
     */
    public func peek(): ByteView {
        if (cursor >= used) { return ByteView.empty }
        ByteView(bytes).slice(cursor, used - cursor)
    }

    public func consume(count: Int64): Unit {
        let available = if (cursor >= used) { 0 } else { used - cursor }
        if (count < 0 || count > available) {
            throw IllegalArgumentException("Consume past the stored length")
        }
        cursor += count
    }

    public func readByte(): Option<Byte> {
        if (cursor >= used) { return None }
        let value = ByteView(bytes).byteAt(cursor)
        cursor++
        value
    }

    public func read(destination: Array<Byte>): Int64 {
        if (destination.size == 0) { return 0 }
        let available = used - cursor
        if (available <= 0) { return 0 }
        let count = if (destination.size < available) { destination.size } else { available }
        ByteView(bytes).slice(cursor, count).copyTo(destination)
        cursor += count
        count
    }

    public func readAt(offset: Int64, destination: Array<Byte>): Int64 {
        if (offset < 0) { throw IllegalArgumentException("Negative read offset") }
        if (destination.size == 0 || offset >= used) { return 0 }
        let available = used - offset
        let count = if (destination.size < available) { destination.size } else { available }
        ByteView(bytes).slice(offset, count).copyTo(destination)
        count
    }

    /* Writes at the cursor, zero-filling any gap before it. */
    public func write(source: ByteView): Int64 {
        if (source.size == 0) { return 0 }
        cursor = writeAtOffset(cursor, source)
        source.size
    }

    /* Writes at `offset` without disturbing the cursor. */
    public func writeAt(offset: Int64, source: ByteView): Int64 {
        if (offset < 0) { throw IllegalArgumentException("Negative write offset") }
        if (source.size == 0) { return 0 }
        writeAtOffset(offset, source)
        source.size
    }

    public func writeByte(value: Byte): Unit {
        let end = prepareWrite(cursor, 1)
        bytes[cursor] = value
        if (end > used) { used = end }
        cursor = end
    }

    /*
     * Validates relative offsets by subtraction so an extreme offset cannot
     * overflow before the range check. A failed seek leaves the cursor alone.
     */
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
                if (offset > 0 && offset > Int64.Max - used) {
                    throw IllegalArgumentException("Seek target beyond the representable range")
                }
                if (offset < 0 && offset < -used) { throw IllegalArgumentException("Seek before the start") }
                used + offset
        }
        if (target < 0) { throw IllegalArgumentException("Seek before the start") }
        cursor = target
        target
    }

    /* Shortening drops the suffix; growing exposes a zero-filled hole. */
    public func setLength(length: Int64): Unit {
        if (length < 0) { throw IllegalArgumentException("Negative length") }
        if (length > bytes.size) { grow(length) }
        if (length > used) {
            for (i in used..length) { bytes[i] = 0 }
        }
        /* Truncation changes only the length; the logical cursor is untouched. */
        used = length
    }

    /* Memory has no downstream, so there is nothing to hand over. */
    public func flush(): Unit {}

    private func writeAtOffset(offset: Int64, source: ByteView): Int64 {
        let end = prepareWrite(offset, source.size)
        source.copyTo(bytes, destinationOffset: offset)
        if (end > used) { used = end }
        end
    }

    private func prepareWrite(offset: Int64, size: Int64): Int64 {
        if (size > Int64.Max - offset) {
            throw IOException(IOErrorKind.LimitExceeded, "Write endpoint beyond the representable range")
        }
        let end = offset + size
        if (end > bytes.size) { grow(end) }
        /* A hole between the stored end and the write offset becomes zeros. */
        for (i in used..offset) { bytes[i] = 0 }
        end
    }

    private func grow(required: Int64): Unit {
        var next = if (bytes.size == 0) { 1 } else { bytes.size }
        while (next < required) {
            if (next > Int64.Max / 2) { next = required; break }
            next *= 2
        }
        let grown = Array<Byte>(next, repeat: 0)
        for (i in 0..used) { grown[i] = bytes[i] }
        bytes = grown
    }
}
