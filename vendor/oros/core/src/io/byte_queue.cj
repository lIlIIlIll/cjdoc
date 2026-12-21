package oros.io

import oros.bytes.ByteView

/*
 * Single-consumer FIFO over a ring array. Writes append at the tail, reads and
 * consumes advance the head and reuse freed space. It deliberately has no
 * `Seekable`, `Sized` or `Resizable`: a queue is not random-access storage, so
 * it exposes `size` rather than `length`.
 *
 * This type is not thread-safe; one consumer and one producer must coordinate
 * externally.
 */
public class ByteQueue <: BufferedRead & ByteWriter {
    private var storage: Array<Byte>
    private var head: Int64 = 0
    private var count: Int64 = 0

    public init(capacity!: Int64 = 0) {
        if (capacity < 0) { throw IllegalArgumentException("Negative capacity") }
        storage = Array<Byte>(capacity, repeat: 0)
    }

    public prop size: Int64 {
        get() { count }
    }

    public prop capacity: Int64 {
        get() { storage.size }
    }

    /* Free space is at least `additional` more than the current size. */
    public func reserve(additional: Int64): Unit {
        if (additional < 0) { throw IllegalArgumentException("Negative reservation") }
        if (additional > Int64.Max - count) {
            throw IOException(IOErrorKind.LimitExceeded, "Reservation beyond the representable range")
        }
        ensure(count + additional)
    }

    public func clear(): Unit {
        head = 0
        count = 0
    }

    /* Snapshot in FIFO order; independent of the queue storage. */
    public func toArray(): Array<Byte> {
        let copy = Array<Byte>(count, repeat: 0)
        for (i in 0..count) { copy[i] = storage[(head + i) % storage.size] }
        copy
    }

    public func takeBytes(): Array<Byte> {
        let empty = Array<Byte>()
        let content = if (count == 0) {
            empty
        } else if (count == storage.size && head == 0) {
            storage
        } else if (count <= storage.size - head) {
            storage.slice(head, count)
        } else {
            toArray()
        }
        storage = empty
        head = 0
        count = 0
        content
    }

    @When[test]
    func takeBytesBackingForTest(): Array<Byte> { storage }

    public func peek(): ByteView {
        if (count == 0) { return ByteView.empty }
        /* Only the contiguous run up to the array end is exposed. */
        let at = head
        let run = storage.size - at
        ByteView(storage).slice(at, if (count < run) { count } else { run })
    }

    public func consume(amount: Int64): Unit {
        if (amount < 0 || amount > count || amount > storage.size - head) {
            throw IllegalArgumentException("Consume past the queued bytes")
        }
        advance(amount)
    }

    private func advance(amount: Int64): Unit {
        if (amount == 0) { return }
        head = (head + amount) % storage.size
        count -= amount
        if (count == 0) { head = 0 }
    }

    public func readByte(): Option<Byte> {
        if (count == 0) { return None }
        let value = ByteView(storage).byteAt(head)
        advance(1)
        value
    }

    public func read(destination: Array<Byte>): Int64 {
        if (destination.size == 0) { return 0 }
        let amount = if (destination.size < count) { destination.size } else { count }
        for (i in 0..amount) { destination[i] = storage[(head + i) % storage.size] }
        advance(amount)
        amount
    }

    public func write(source: ByteView): Int64 {
        if (source.size == 0) { return 0 }
        if (source.size > Int64.Max - count) {
            throw IOException(IOErrorKind.LimitExceeded, "Queue length beyond the representable range")
        }
        ensure(count + source.size)
        var tail = (head + count) % storage.size
        for (i in 0..source.size) {
            storage[tail] = source[i]
            tail = (tail + 1) % storage.size
        }
        count += source.size
        source.size
    }

    public func writeByte(value: Byte) {
        if (count == Int64.Max) {
            throw IOException(IOErrorKind.LimitExceeded, "Queue length beyond the representable range")
        }
        ensure(count + 1)
        let tail = (head + count) % storage.size
        storage[tail] = value
        count++
    }

    /*
     * Grows geometrically and re-lays the live range at offset zero, so later
     * contiguous runs are as long as possible.
     */
    private func ensure(required: Int64): Unit {
        if (required <= storage.size) { return }
        var next = if (storage.size == 0) { 1 } else { storage.size }
        while (next < required) {
            if (next > Int64.Max / 2) { next = required; break }
            next *= 2
        }
        let grown = Array<Byte>(next, repeat: 0)
        for (i in 0..count) { grown[i] = storage[(head + i) % storage.size] }
        storage = grown
        head = 0
    }
}
