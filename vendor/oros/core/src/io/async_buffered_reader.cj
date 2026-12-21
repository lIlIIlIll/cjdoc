package oros.io

import oros.bytes.ByteView
import oros.time.Clock
import std.sync.Monitor

/*
 * The read-ahead state machine of interfaces §3.16/§6.4, shared verbatim by
 * both front ends. It owns the only copy of the n/E rules: data first, a
 * deferred failure reported once, a zero-progress failure reported at once,
 * and a stop that won the fill reported at once while the bytes it already
 * obtained stay cached for the next token.
 *
 * Every mutation happens while the owning call holds this wrapper's slot, so
 * `gate` only serialises the instant queries against them. It is never held
 * across a wait.
 */
class BufferedReadCache {
    let capacity: Int64
    private let gate = Monitor()
    private var storage: Array<Byte>
    private var begin: Int64 = 0
    private var end: Int64 = 0
    private var pending: Option<IOException> = None

    init(capacity: Int64) {
        if (capacity <= 0) { throw IllegalArgumentException("Invalid buffer capacity") }
        this.capacity = capacity
        this.storage = Array<Byte>(capacity, repeat: 0)
    }

    /* Instant query: no slot, no I/O, and 0 once the wrapper has no cache. */
    prop buffered: Int64 {
        get() { synchronized(gate) { end - begin } }
    }

    /* Close/abort: neither a byte nor a deferred failure outlives the wrapper. */
    func discard(): Unit {
        synchronized(gate) {
            begin = 0
            end = 0
            pending = None
            storage = Array<Byte>()
        }
    }

    /* A success inside the cache moves the cursor and clears the deferred failure. */
    func skip(delta: Int64): Unit {
        synchronized(gate) {
            begin += delta
            if (begin == end) { begin = 0; end = 0 }
            pending = None
        }
    }

    /* A delegated seek success owns the whole cache: bytes and failure go. */
    func clear(): Unit {
        synchronized(gate) {
            begin = 0
            end = 0
            pending = None
        }
    }

    /* Positive consume shares the read slot; the static range is all-or-nothing. */
    func consume(count: Int64): Unit {
        if (count == 0) { return }
        synchronized(gate) {
            if (count > end - begin) { throw IllegalArgumentException("Consume past the exposed interval") }
            begin += count
            if (begin == end) { begin = 0; end = 0 }
        }
    }

    /*
     * Non-empty read. The cache is delivered first and its delivery commits in
     * one short critical section; only an empty cache reaches the deferred
     * failure, the direct path, or a batch fill, in that order.
     */
    func read(call: CompositeCall, destination: Array<Byte>, fill: (Array<Byte>) -> Int64): Int64 {
        if (buffered > 0) { return deliver(call, destination) }
        if (pending.isSome()) { throw deferredError(call) }
        if (destination.size >= capacity) { return direct(call, destination, fill) }
        if (batch(call, fill) == 0) { return call.commit { 0 } }
        deliver(call, destination)
    }

    func peek(call: CompositeCall, fill: (Array<Byte>) -> Int64): ByteView {
        if (buffered > 0) { return call.commit { view() } }
        if (pending.isSome()) { throw deferredError(call) }
        if (batch(call, fill) == 0) { return call.commit { ByteView.empty } }
        call.commit { view() }
    }

    func readByte(call: CompositeCall, fill: (Array<Byte>) -> Int64): Option<Byte> {
        if (buffered == 0) {
            if (pending.isSome()) { throw deferredError(call) }
            if (batch(call, fill) == 0) {
                call.commit { () }
                return None
            }
        }
        call.commit {
            synchronized(gate) {
                let value = storage[begin]
                begin += 1
                if (begin == end) { begin = 0; end = 0 }
                Some(value)
            }
        }
    }

    private func view(): ByteView {
        synchronized(gate) { ByteView(storage).slice(begin, end - begin) }
    }

    private func deliver(call: CompositeCall, destination: Array<Byte>): Int64 {
        call.commit {
            synchronized(gate) {
                let available = end - begin
                let count = if (destination.size < available) { destination.size } else { available }
                ByteView(storage).slice(begin, count).copyTo(destination)
                begin += count
                if (begin == end) { begin = 0; end = 0 }
                count
            }
        }
    }

    /*
     * Cache-empty read straight into the caller's array. The child's own result
     * is the only transfer of this call, so its committed success stands and its
     * failure keeps the exact prefix it reported.
     */
    private func direct(call: CompositeCall, destination: Array<Byte>, fill: (Array<Byte>) -> Int64): Int64 {
        let count = try {
            fill(destination)
        } catch (error: IOException) {
            if (error.transferred < 0 || error.transferred > destination.size) {
                throw IllegalStateException("Reader reported an invalid transferred count")
            }
            throw call.failure(error, error.transferred)
        }
        let written = validate(count, destination.size)
        call.seal()
        written
    }

    /*
     * One batch fill. `k > 0` keeps the bytes and, for an ordinary failure,
     * defers the failure; a stop class is reported now and sets nothing, so the
     * bytes are delivered under the next token. `k == 0` fails this call.
     */
    private func batch(call: CompositeCall, fill: (Array<Byte>) -> Int64): Int64 {
        let target = synchronized(gate) { storage }
        try {
            let count = fill(target)
            let accepted = validate(count, capacity)
            synchronized(gate) {
                begin = 0
                end = accepted
            }
            accepted
        } catch (error: IOException) {
            let count = error.transferred
            if (count < 0 || count > capacity) {
                throw IllegalStateException("Reader reported an invalid transferred count")
            }
            if (count == 0) { throw call.failure(error, 0) }
            let stopped = error.kind == IOErrorKind.Cancelled || error.kind == IOErrorKind.TimedOut
            synchronized(gate) {
                begin = 0
                end = count
                pending = if (stopped) { None } else { Some(error) }
            }
            if (stopped) { throw call.failure(error, 0) }
            count
        }
    }

    private func validate(count: Int64, limit: Int64): Int64 {
        if (count < 0 || count > limit) { throw IllegalStateException("Reader returned an invalid byte count") }
        count
    }

    /*
     * `E` is reported exactly once, with top-level progress 0 and its original
     * cause. The stop test and the pop share one gate: a stop that latched
     * first must fail this call while leaving `E` for the next token, and a pop
     * that won must not be turned into a cancellation afterwards.
     */
    private func deferredError(call: CompositeCall): IOException {
        try {
            call.commit {
                synchronized(gate) {
                    let error = pending.getOrThrow()
                    let reported = IOException(error.kind, 0, causes: [error])
                    pending = None
                    reported
                }
            }
        } catch (error: IOException) {
            throw call.failure(error, 0)
        }
    }
}

/*
 * §6.4 seek shared by both front ends, including the §3.6 arbitration: the
 * lower seek owns the outcome once issued, so a stop that latched while it was
 * pending cannot turn the child's committed success into a failure. What this
 * layer must change (empty cache, no deferred failure) is then applied without
 * waiting, allocating or failing.
 */
func bufferedSeek(call: CompositeCall, cache: BufferedReadCache, from: SeekFrom,
    physical: () -> Int64, delegate: (SeekFrom) -> Int64): Int64 {
    call.check()
    match (from) {
        case Begin(offset) =>
            let unread = cache.buffered
            let base = physical()
            let logical = base - unread
            if (offset >= logical && offset <= base) {
                return call.commit {
                    cache.skip(offset - logical)
                    offset
                }
            }
            call.check()
            let result = delegate(from)
            cache.clear()
            call.seal()
            result
        case Current(offset) =>
            let unread = cache.buffered
            let base = physical()
            let logical = base - unread
            if (offset >= 0 && offset <= unread) {
                return call.commit {
                    cache.skip(offset)
                    logical + offset
                }
            }
            if (offset < Int64.Min + unread) {
                throw IllegalArgumentException("Seek target beyond the representable range")
            }
            call.check()
            let result = delegate(SeekFrom.Current(offset - unread))
            cache.clear()
            call.seal()
            result
        case End(_) =>
            call.check()
            let result = delegate(from)
            cache.clear()
            call.seal()
            result
    }
}

/* `position` reports the shared cursor without consuming or emptying the cache. */
func bufferedPosition(call: CompositeCall, cache: BufferedReadCache, physical: () -> Int64): Int64 {
    call.check()
    let base = physical()
    call.commit { base - cache.buffered }
}

public class AsyncBufferedReader<R> <: AsyncBufferedRead & AsyncResource where R <: AsyncReader {
    let input: R
    private let leaveOpen: Bool
    let cache: BufferedReadCache
    let slot: CompositeResource

    public init(input: R, capacity!: Int64 = 8192, leaveOpen!: Bool = true) {
        this.input = input
        this.leaveOpen = leaveOpen
        this.cache = BufferedReadCache(capacity)
        this.slot = CompositeResource(input.clock)
    }

    public prop clock: Clock {
        get() { input.clock }
    }

    public prop bufferedBytes: Int64 {
        get() { cache.buffered }
    }

    public func isClosed(): Bool { slot.isClosed() }

    public func read(destination: Array<Byte>, options!: IOOptions = IOOptions()): Operation<Int64> {
        slot.start(options, if (destination.size == 0) { Option<Int64>.Some(0) } else { Option<Int64>.None },
            { call => cache.read(call, destination, { target => input.read(target, options: call.options).await() }) })
    }

    public func peek(options!: IOOptions = IOOptions()): Operation<ByteView> {
        slot.start(options, Option<ByteView>.None,
            { call => cache.peek(call, { target => input.read(target, options: call.options).await() }) })
    }

    public func readByte(options!: IOOptions = IOOptions()): Operation<Option<Byte>> {
        slot.start(options, Option<Option<Byte>>.None,
            { call => cache.readByte(call, { target => input.read(target, options: call.options).await() }) })
    }

    /* Closed and the parameter check come first; only a positive count takes the slot. */
    public func consume(count: Int64): Unit {
        requireNonnegative(count, "consume")
        if (count == 0) {
            slot.immediate(Option<Unit>.Some(()), { => () })
            return
        }
        slot.immediate(Option<Unit>.None, { => cache.consume(count) })
    }

    public func close(options!: IOOptions = IOOptions()): Operation<Unit> {
        slot.closeAsync(options, { _ => () }, { call, aborting => release(call, aborting) })
    }

    public func abort(): Operation<Unit> {
        slot.abortAsync({ call, aborting => release(call, aborting) })
    }

    /* An owned input is released once; the cache never outlives the wrapper. */
    private func release(call: CompositeCall, aborting: Bool): Unit {
        try {
            if (!leaveOpen) {
                if (let Some(resource) <- (input as AsyncResource)) {
                    if (aborting) {
                        resource.abort().await()
                    } else {
                        call.closeChildAsync(resource)
                    }
                }
            }
        } finally {
            cache.discard()
        }
    }
}

extend<R> AsyncBufferedReader<R> <: AsyncSeekable where R <: AsyncSeekable {
    public func position(options!: IOOptions = IOOptions()): Operation<Int64> {
        slot.start(options, Option<Int64>.None, { call =>
            bufferedPosition(call, cache, { => input.position(options: call.options).await() })
        })
    }

    public func seek(from: SeekFrom, options!: IOOptions = IOOptions()): Operation<Int64> {
        validateAbsoluteSeek(from)
        slot.start(options, Option<Int64>.None, { call =>
            bufferedSeek(call, cache, from, { => input.position(options: call.options).await() },
                { target => input.seek(target, options: call.options).await() })
        })
    }
}

extend<R> AsyncBufferedReader<R> <: AsyncSized where R <: AsyncSized {
    public func length(options!: IOOptions = IOOptions()): Operation<Int64> {
        slot.start(options, Option<Int64>.None, { call =>
            let value = input.length(options: call.options).await()
            call.commit { value }
        })
    }
}

public class DirectBufferedReader<R> <: DirectBufferedRead & DirectResource where R <: DirectReader {
    let input: R
    private let leaveOpen: Bool
    let cache: BufferedReadCache
    let slot: CompositeResource

    public init(input: R, capacity!: Int64 = 8192, leaveOpen!: Bool = true) {
        this.input = input
        this.leaveOpen = leaveOpen
        this.cache = BufferedReadCache(capacity)
        this.slot = CompositeResource(input.clock)
    }

    public prop clock: Clock {
        get() { input.clock }
    }

    public prop bufferedBytes: Int64 {
        get() { cache.buffered }
    }

    public func isClosed(): Bool { slot.isClosed() }

    public func read(destination: Array<Byte>, options!: IOOptions = IOOptions()): Int64 {
        slot.run(options, if (destination.size == 0) { Option<Int64>.Some(0) } else { Option<Int64>.None },
            { call => cache.read(call, destination, { target => input.read(target, options: call.options) }) })
    }

    public func peek(options!: IOOptions = IOOptions()): ByteView {
        slot.run(options, Option<ByteView>.None,
            { call => cache.peek(call, { target => input.read(target, options: call.options) }) })
    }

    public func readByte(options!: IOOptions = IOOptions()): Option<Byte> {
        slot.run(options, Option<Option<Byte>>.None,
            { call => cache.readByte(call, { target => input.read(target, options: call.options) }) })
    }

    public func consume(count: Int64): Unit {
        requireNonnegative(count, "consume")
        if (count == 0) {
            slot.immediate(Option<Unit>.Some(()), { => () })
            return
        }
        slot.immediate(Option<Unit>.None, { => cache.consume(count) })
    }

    public func close(options!: IOOptions = IOOptions()): Unit {
        slot.closeDirect(options, { _ => () }, { call, aborting => release(call, aborting) })
    }

    public func abort(): Unit {
        slot.abortDirect({ call, aborting => release(call, aborting) })
    }

    private func release(call: CompositeCall, aborting: Bool): Unit {
        try {
            if (!leaveOpen) {
                if (let Some(resource) <- (input as DirectResource)) {
                    if (aborting) {
                        resource.abort()
                    } else {
                        call.closeChildDirect(resource)
                    }
                }
            }
        } finally {
            cache.discard()
        }
    }
}

extend<R> DirectBufferedReader<R> <: DirectSeekable where R <: DirectSeekable {
    public func position(options!: IOOptions = IOOptions()): Int64 {
        slot.run(options, Option<Int64>.None, { call =>
            bufferedPosition(call, cache, { => input.position(options: call.options) })
        })
    }

    public func seek(from: SeekFrom, options!: IOOptions = IOOptions()): Int64 {
        validateAbsoluteSeek(from)
        slot.run(options, Option<Int64>.None, { call =>
            bufferedSeek(call, cache, from, { => input.position(options: call.options) },
                { target => input.seek(target, options: call.options) })
        })
    }
}

extend<R> DirectBufferedReader<R> <: DirectSized where R <: DirectSized {
    public func length(options!: IOOptions = IOOptions()): Int64 {
        slot.run(options, Option<Int64>.None, { call =>
            let value = input.length(options: call.options)
            call.commit { value }
        })
    }
}
