package oros.bytes

/// A read-only, zero-copy view of a byte range. Other array aliases can mutate it.
public struct ByteView {
    private let bytes: Array<Byte>
    private let start: Int64
    private let length: Int64

    public init(data: Array<Byte>) {
        bytes = data
        start = 0
        length = data.size
    }

    public init(text: String) {
        // Only the array descriptor is retained. No writable alias is exported.
        bytes = unsafe { text.rawData() }
        start = 0
        length = bytes.size
    }

    /* Package-internal: storage identity check for aliased buffer appends. */
    internal func sharesStorageWith(other: Array<Byte>): Bool {
        unsafe {
            let mine = acquireArrayRawData(bytes)
            let theirs = acquireArrayRawData(other)
            let same = mine.pointer.toUIntNative() == theirs.pointer.toUIntNative()
            releaseArrayRawData(mine)
            releaseArrayRawData(theirs)
            same
        }
    }

    /* Package-internal: lets other oros.bytes storage expose a view. */
    internal init(bytes: Array<Byte>, start: Int64, length: Int64) {
        this.bytes = bytes
        this.start = start
        this.length = length
    }

    /* The empty view, for call sites that must name one without allocating. */
    public static let empty = ByteView(Array<Byte>())

    public prop size: Int64 {
        get() { length }
    }

    public operator func [](index: Int64): Byte {
        if (index < 0 || index >= length) {
            throw IndexOutOfBoundsException("ByteView index out of bounds")
        }
        bytes[start + index]
    }

    /// Returns None outside this view; a present zero byte is Some(0).
    public func byteAt(index: Int64): Option<Byte> {
        if (index < 0 || index >= length) { return None }
        // Array's generic subscript boxes UInt8 on the supported Daily.
        unsafe {
            let pin = acquireArrayRawData(bytes)
            try { Some(pin.pointer.read(start + index)) }
            finally { releaseArrayRawData(pin) }
        }
    }

    public func slice(start: Int64, length: Int64): ByteView {
        if (start < 0 || start > this.length || length < 0 || length > this.length - start) {
            throw IndexOutOfBoundsException("ByteView slice out of bounds")
        }
        ByteView(bytes, this.start + start, length)
    }

    public func copyTo(destination: Array<Byte>, destinationOffset!: Int64 = 0): Unit {
        if (destinationOffset < 0 || destinationOffset > destination.size || length > destination.size - destinationOffset) {
            throw IndexOutOfBoundsException("ByteView destination out of bounds")
        }
        if (length == 0) { return }
        /*
         * At or below this bound one Array.copyTo is a single memmove, so the
         * common path keeps a single call and no address inspection.
         */
        if (length <= ByteView.CopyChunk) {
            bytes.copyTo(destination, start, destinationOffset, length)
            return
        }
        /*
         * The compiler lowers a longer dynamic copy as ascending chunks of
         * 0x7FFFFFF8 bytes, which is not memmove when the destination is ahead
         * of the source: a later chunk would read bytes the previous one
         * overwrote. Chunk below that limit and walk such an overlap backwards.
         */
        if (destinationAhead(bytes, start, destination, destinationOffset, length)) {
            var offset = length
            while (offset > 0) {
                let count = if (offset > ByteView.CopyChunk) { ByteView.CopyChunk } else { offset }
                offset -= count
                bytes.copyTo(destination, start + offset, destinationOffset + offset, count)
            }
        } else {
            var offset: Int64 = 0
            while (offset < length) {
                let count = if (length - offset > ByteView.CopyChunk) { ByteView.CopyChunk } else { length - offset }
                bytes.copyTo(destination, start + offset, destinationOffset + offset, count)
                offset += count
            }
        }
    }

    /*
     * Bytes accepted by one Array.copyTo before its own chunking starts. The
     * pinned code generator splits a dynamic length into segments of
     * 0x7FFFFFF8 bytes, so matching that value keeps every emitted call a
     * single memmove.
     */
    private static let CopyChunk: Int64 = 2147483640

    /*
     * True when both ranges live in the same storage and the destination starts
     * after the source. Distinct live allocations cannot overlap, so intersecting
     * addresses imply one storage. Only address reads happen while the arrays are
     * acquired.
     */
    private static func destinationAhead(source: Array<Byte>, sourceStart: Int64, destination: Array<Byte>,
        destinationStart: Int64, count: Int64): Bool {
        unsafe {
            let sourceHandle = acquireArrayRawData(source)
            let destinationHandle = acquireArrayRawData(destination)
            let sourceBase = sourceHandle.pointer.toUIntNative()
            let destinationBase = destinationHandle.pointer.toUIntNative()
            releaseArrayRawData(sourceHandle)
            releaseArrayRawData(destinationHandle)
            let from = sourceBase + UIntNative(sourceStart)
            let to = destinationBase + UIntNative(destinationStart)
            from < to && to - from < UIntNative(count)
        }
    }

    public func toArray(): Array<Byte> { bytes.slice(start, length).clone() }
}
