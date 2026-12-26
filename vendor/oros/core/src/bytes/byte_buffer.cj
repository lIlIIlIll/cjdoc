package oros.bytes

/*
 * Growable byte storage. It is deliberately not a stream: no position, no
 * close state, no reader/writer identity. Consumers such as the queue and the
 * memory stream in oros.io add those semantics on top.
 *
 * `view` is valid until the next mutation of this buffer. Ordinary writes and
 * clear retain capacity; takeArray transfers the backing store to the caller.
 */
public class ByteBuffer {
    private static let MinimumCapacity: Int64 = 8

    private var storage: Array<Byte>
    private var begin: Int64 = 0
    private var end: Int64 = 0

    public init(initialCapacity!: Int64 = 0) {
        if (initialCapacity < 0) { throw IllegalArgumentException("Negative buffer capacity") }
        storage = Array<Byte>(if (initialCapacity > 0) { initialCapacity } else { ByteBuffer.MinimumCapacity }, repeat: 0)
    }

    /* Number of stored bytes, independent of capacity. */
    public prop length: Int64 {
        get() { end - begin }
    }

    public prop capacity: Int64 {
        get() { storage.size }
    }

    public prop isEmpty: Bool {
        get() { end == begin }
    }

    /*
     * Appends the whole view. Growth is geometric so repeated small appends do
     * not reallocate per byte; a failed allocation propagates unchanged.
     */
    public func append(source: ByteView): Unit {
        if (source.size == 0) { return }
        let required = length + source.size
        /*
         * Only compaction mutates this buffer's existing array in place, and only
         * that can corrupt an input view that aliases it. Growth copies into a new
         * array and leaves the old one untouched, so an aliased source stays
         * readable there and needs no snapshot.
         */
        if (required > storage.size - begin && required <= storage.size) {
            if (source.sharesStorageWith(storage)) {
                appendCopy(source.toArray())
                return
            }
        }
        reserve(required)
        for (i in 0..source.size) { storage[end + i] = source[i] }
        end += source.size
    }

    private func appendCopy(bytes: Array<Byte>): Unit {
        reserve(length + bytes.size)
        for (i in 0..bytes.size) { storage[end + i] = bytes[i] }
        end += bytes.size
    }

    public func append(value: Byte): Unit {
        reserve(length + 1)
        storage[end] = value
        end++
    }

    /*
     * Read-only range of currently stored bytes. `start` is relative to the
     * first stored byte. Fails without side effects on an invalid range.
     */
    public func view(start!: Int64 = 0, length!: Int64 = -1): ByteView {
        let stored = end - begin
        /* Validate the offset before deriving the default length from it. */
        if (start < 0 || start > stored) { throw IndexOutOfBoundsException("ByteBuffer view out of bounds") }
        let count = if (length < 0) { stored - start } else { length }
        if (count < 0 || count > stored - start) { throw IndexOutOfBoundsException("ByteBuffer view out of bounds") }
        ByteView(storage, begin + start, count)
    }

    /*
     * Drops `count` stored bytes from the front. Nothing is copied; the freed
     * prefix is reused by later appends.
     */
    public func consume(count: Int64): Unit {
        if (count < 0 || count > length) { throw IndexOutOfBoundsException("ByteBuffer consume out of bounds") }
        begin += count
        if (begin == end) { begin = 0; end = 0 }
    }

    /* Releases logical content. Capacity is retained. */
    public func clear(): Unit {
        begin = 0
        end = 0
    }

    /* Independent copy of the stored bytes. */
    public func toArray(): Array<Byte> { view().toArray() }

    /* Move the live range without cloning. The empty buffer is reusable and
     * no longer aliases the returned bytes; earlier views may still alias them. */
    public func takeArray(): Array<Byte> {
        let result = storage.slice(begin, length)
        storage = Array<Byte>()
        clear()
        result
    }

    /*
     * Ensures room for `required` stored bytes. Compaction reuses a consumed
     * prefix only when that avoids growth; growing copies the live range into a
     * fresh array and leaves the old one untouched, so views of it stay valid.
     */
    public func reserve(required: Int64): Unit {
        if (required < 0) { throw IllegalArgumentException("Negative required capacity") }
        if (required <= storage.size - begin) { return }
        if (required <= storage.size) {
            compact()
            return
        }
        var next = if (storage.size == 0) { ByteBuffer.MinimumCapacity } else { storage.size }
        while (next < required) {
            if (next > Int64.Max / 2) { next = required; break }
            next *= 2
        }
        let grown = Array<Byte>(next, repeat: 0)
        storage.copyTo(grown, begin, 0, end - begin)
        storage = grown
        end -= begin
        begin = 0
    }

    private func compact(): Unit {
        if (begin == 0) { return }
        storage.copyTo(storage, begin, 0, end - begin)
        end -= begin
        begin = 0
    }
}

/* Diagnostic byte ordering; equal content is EQ regardless of storage. */
public func compare(left: ByteView, right: ByteView): Ordering {
    let shared = if (left.size < right.size) { left.size } else { right.size }
    for (i in 0..shared) {
        let a = left[i]
        let b = right[i]
        if (a != b) { return if (a < b) { LT } else { GT } }
    }
    if (left.size == right.size) { return EQ }
    if (left.size < right.size) { return LT } else { return GT }
}

/*
 * First offset at or after `from` where `needle` occurs, or None. An empty
 * needle matches at `from` when that is inside the haystack, like a substring
 * search. Fails without reading outside either view.
 */
public func indexOf(haystack: ByteView, needle: ByteView, from!: Int64 = 0): Option<Int64> {
    if (from < 0 || from > haystack.size) { throw IndexOutOfBoundsException("Search start out of bounds") }
    if (needle.size == 0) { return Some(from) }
    if (needle.size > haystack.size - from) { return None }
    let last = haystack.size - needle.size
    var start = from
    while (start <= last) {
        var i: Int64 = 0
        while (i < needle.size && haystack[start + i] == needle[i]) { i++ }
        if (i == needle.size) { return Some(start) }
        start++
    }
    None
}

/// Last match whose starting byte is at most `from` (inclusive, 0..=haystack.size).
/// An empty needle matches at `from`. Invalid offsets throw IndexOutOfBoundsException.
/// Borrows both views for the call; no copies, O(n*m) worst-case time.
public func lastIndexOf(haystack: ByteView, needle: ByteView, from!: Int64): Option<Int64> {
    if (from < 0 || from > haystack.size) { throw IndexOutOfBoundsException("Search start out of bounds") }
    if (needle.size == 0) { return Some(from) }
    let last = haystack.size - needle.size
    var start = if (from < last) { from } else { last }
    while (start >= 0) {
        if (startsWith(haystack.slice(start, needle.size), needle)) { return Some(start) }
        start--
    }
    None
}

public func startsWith(value: ByteView, prefix: ByteView): Bool {
    if (prefix.size > value.size) { return false }
    for (i in 0..prefix.size) {
        if (value[i] != prefix[i]) { return false }
    }
    true
}

public func endsWith(value: ByteView, suffix: ByteView): Bool {
    if (suffix.size > value.size) { return false }
    let offset = value.size - suffix.size
    for (i in 0..suffix.size) {
        if (value[offset + i] != suffix[i]) { return false }
    }
    true
}
