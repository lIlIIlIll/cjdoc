package oros.io

import oros.bytes.ByteView
import oros.time.Clock
import std.sync.{AtomicBool, Monitor}

/*
 * The write-ahead state machine of interfaces §6.5, shared by both front ends.
 * `pending` is exactly the accepted prefix not yet handed to the output; a
 * partial lower acceptance removes only that prefix, so a retry never replays
 * the bytes the output already took.
 *
 * `gate` only guards instant queries against the slot holder's mutations; it is
 * never held across a wait.
 */
class BufferedWriteCache {
    let capacity: Int64
    private let gate = Monitor()
    private var storage: Array<Byte>
    private var begin: Int64 = 0
    private var end: Int64 = 0

    init(capacity: Int64) {
        if (capacity <= 0) { throw IllegalArgumentException("Invalid buffer capacity") }
        this.capacity = capacity
        this.storage = Array<Byte>(capacity, repeat: 0)
    }

    /* Instant query: no slot and no I/O. */
    prop pending: Int64 {
        get() { synchronized(gate) { end - begin } }
    }

    /* Close, abort, and a finished write direction keep nothing back. */
    func discard(): Unit {
        synchronized(gate) {
            begin = 0
            end = 0
            storage = Array<Byte>()
        }
    }

    /* Only the submitted prefix leaves the buffer; the rest must be retried. */
    func skip(count: Int64): Unit {
        synchronized(gate) {
            begin += count
            if (begin == end) { begin = 0; end = 0 }
        }
    }

    /* A seek success drops the submitted prefix but keeps the allocated cache. */
    func reset(): Unit {
        synchronized(gate) {
            begin = 0
            end = 0
        }
    }

    func pendingView(): ByteView {
        synchronized(gate) { ByteView(storage).slice(begin, end - begin) }
    }

    /*
     * Space for at least one more byte, compacting an already-drained head once
     * instead of waiting for the whole buffer to empty. False means the caller
     * must drain before appending.
     */
    func prepareRoom(): Bool {
        synchronized(gate) {
            if (end < capacity) {
                if (begin > 0) {
                    storage.copyTo(storage, begin, 0, end - begin)
                    end -= begin
                    begin = 0
                }
                return true
            }
            false
        }
    }

    func append(source: ByteView, offset: Int64, count: Int64): Unit {
        synchronized(gate) {
            source.slice(offset, count).copyTo(storage, destinationOffset: end)
            end += count
        }
    }

    func appendByte(value: Byte): Unit {
        synchronized(gate) {
            storage[end] = value
            end += 1
        }
    }
}

func validateTransfer(count: Int64, limit: Int64, message: String): Int64 {
    if (count < 0 || count > limit) { throw IllegalStateException(message) }
    count
}

/*
 * Hands pending bytes to the output until the buffer is empty or a lower call
 * fails. The returned count is this call's own submission progress; a lower
 * failure keeps its original cause and adds the already submitted prefix.
 * Sealing is the caller's decision: a public write/flush seals, a close drain
 * leaves its classification to the terminal policy.
 */
func bufferedDrain(call: CompositeCall, cache: BufferedWriteCache, write: (ByteView) -> Int64): Int64 {
    var sent: Int64 = 0
    var pending = cache.pendingView()
    while (pending.size > 0) {
        call.check(transferred: sent)
        var accepted: Int64 = 0
        try {
            accepted = write(pending)
        } catch (error: IOException) {
            let local = validateTransfer(error.transferred, pending.size,
                "Writer reported an invalid transferred count")
            sent += local
            cache.skip(local)
            throw IOException(error.kind, error.message, transferred: sent, causes: [error])
        }
        validateTransfer(accepted, pending.size, "Writer returned an invalid byte count")
        if (accepted == 0) {
            throw IOException(IOErrorKind.WriteZero, "Writer made no progress", transferred: sent)
        }
        sent += accepted
        cache.skip(accepted)
        pending = cache.pendingView()
    }
    sent
}

/*
 * One buffered append that arbitrates with a latched stop before touching the
 * buffer: a stop that won leaves the cache unchanged and is reported with the
 * bytes this call already accepted, so a retry never duplicates a byte.
 */
func bufferedAppend(call: CompositeCall, cache: BufferedWriteCache, source: ByteView, offset: Int64, count: Int64,
    accepted: Int64): Unit {
    try {
        call.step { cache.append(source, offset, count) }
    } catch (error: IOException) {
        throw call.failure(error, accepted)
    }
}

/*
 * One byte appended and the success sealed in the same gate: a stop that
 * latched first leaves the cache untouched at progress 0, and a byte that was
 * copied in cannot be turned into a cancellation afterwards.
 */
func bufferedCommitByte(call: CompositeCall, cache: BufferedWriteCache, value: Byte): Unit {
    try {
        call.commit { cache.appendByte(value) }
    } catch (error: IOException) {
        throw call.failure(error, 0)
    }
}

/* Success and a stop that latched first are arbitrated here, with progress. */
func bufferedCommit(call: CompositeCall, transferred: Int64): Unit {
    try {
        call.commit { () }
    } catch (error: IOException) {
        throw call.failure(error, transferred)
    }
}

/* §6.5: position is the lower cursor plus pending, without flushing. */
func bufferedWritePosition(call: CompositeCall, cache: BufferedWriteCache, physical: () -> Int64): Int64 {
    let base = physical()
    let pending = cache.pending
    call.commit { bufferedLogicalPosition(base, pending) }
}

private func bufferedLogicalPosition(base: Int64, pending: Int64): Int64 {
    if (base < 0 || pending > Int64.Max - base) { throw IOException(IOErrorKind.LimitExceeded, 0) }
    base + pending
}

/*
 * The seek order of §6.5: static checks, then a flush, then delegation. Only
 * statically decidable parameter errors promise no state change; the target of
 * Current is derived from the logical position before the flush, and an End
 * offset that turns out negative is reported after the flush already happened.
 */
func bufferedWriteSeek(call: CompositeCall, cache: BufferedWriteCache, from: SeekFrom, flushNow: () -> Int64,
    positionNow: () -> Int64, delegate: (SeekFrom) -> Int64): Int64 {
    match (from) {
        case Begin(_) =>
            flushNow()
            call.check()
            let result = delegate(from)
            cache.reset()
            call.seal()
            result
        case Current(offset) =>
            let base = positionNow()
            let pending = cache.pending
            if (base < 0 || pending > Int64.Max - base) { throw IOException(IOErrorKind.LimitExceeded, 0) }
            let logical = base + pending
            if (offset > 0 && logical > Int64.Max - offset) {
                throw IllegalArgumentException("Seek target exceeds the representable range")
            }
            if (offset < 0 && offset < -logical) {
                throw IllegalArgumentException("Negative seek target")
            }
            let target = logical + offset
            flushNow()
            call.check()
            let result = delegate(SeekFrom.Begin(target))
            cache.reset()
            call.seal()
            result
        case End(_) =>
            flushNow()
            call.check()
            let result = delegate(from)
            cache.reset()
            call.seal()
            result
    }
}

public class AsyncBufferedWriter<W> <: AsyncByteWriter & AsyncFlusher & AsyncResource where W <: AsyncWriter {
    let output: W
    let leaveOpen: Bool
    let cache: BufferedWriteCache
    let slot: CompositeResource
    /* Admission reads this before checking whether the finishing call still owns the slot. */
    private let finished = AtomicBool(false)
    /*
     * True once bytes were accepted below this layer and no later lower flush
     * confirmed them: submitted pending, or a large write passed straight
     * through. §8.3 drains "output this layer can still submit", which is
     * local pending or a lower layer holding unflushed bytes.
     */
    var lowerDirty = false

    public init(output: W, capacity!: Int64 = 8192, leaveOpen!: Bool = true) {
        this.output = output
        this.leaveOpen = leaveOpen
        this.cache = BufferedWriteCache(capacity)
        this.slot = CompositeResource(output.clock)
    }

    public prop clock: Clock {
        get() { output.clock }
    }

    public prop bufferedBytes: Int64 {
        get() { cache.pending }
    }

    public func isClosed(): Bool { slot.isClosed() }

    public func write(source: ByteView, options!: IOOptions = IOOptions()): Operation<Int64> {
        slot.start(options, if (source.size == 0) { Option<Int64>.Some(0) } else { Option<Int64>.None },
            { call => accept(call, source) }, admit: { => requireWritable() })
    }

    public func writeByte(value: Byte, options!: IOOptions = IOOptions()): Operation<Unit> {
        slot.start(options, Option<Unit>.None, { call =>
            ensureRange(call, 1)
            while (!cache.prepareRoom()) {
                drainInto(call, 0)
            }
            bufferedCommitByte(call, cache, value)
        }, admit: { => requireWritable() })
    }

    public func flush(options!: IOOptions = IOOptions()): Operation<Unit> {
        slot.start(options, Option<Unit>.None, { call => flushInto(call) })
    }

    public func close(options!: IOOptions = IOOptions()): Operation<Unit> {
        slot.closeAsync(options, { call => drainOnly(call) }, { call, aborting => release(call, aborting) })
    }

    public func abort(): Operation<Unit> {
        slot.abortAsync({ call, aborting => release(call, aborting) })
    }

    /*
     * Endpoint of both shutdownWrite and close: only the write direction ends,
     * and any failure — including a program error — still ends it.
     */
    func endWrite(): Unit {
        lowerDirty = false
        cache.discard()
        finished.store(true)
    }

    /* Submit pending, then hand the lower half-close the same inherited context. */
    func shutdownInto(call: CompositeCall): Unit {
        if (finished.load()) {
            call.seal()
            return
        }
        var failure: Option<IOException> = None
        try {
            bufferedDrain(call, cache, { pending => output.write(pending, options: call.options).await() })
            /* A latched stop forbids starting the lower half-close (§2.5). */
            call.check()
            if (let Some(lower) <- (output as AsyncWriteShutdown)) {
                lower.shutdownWrite(options: call.options).await()
            }
        } catch (error: IOException) {
            failure = Some(error)
        } catch (error: Exception) {
            endWrite()
            throw error
        } catch (error: Error) {
            endWrite()
            throw error
        }
        /* Top-level progress is 0; a lower drain count only appears in causes. */
        endWrite()
        if (let Some(error) <- failure) {
            throw call.failure(IOException(error.kind, 0, causes: [error]), 0)
        }
        call.commit({ => () })
    }

    /* Small writes copy in; a full cache is drained first, nothing is replayed. */
    private func accept(call: CompositeCall, source: ByteView): Int64 {
        ensureRange(call, source.size)
        if (source.size >= cache.capacity) {
            if (cache.pending > 0) { drainInto(call, 0) }
            return writeDirect(call, source)
        }
        var accepted: Int64 = 0
        while (accepted < source.size) {
            if (!cache.prepareRoom()) { drainInto(call, accepted) }
            let room = cache.capacity - cache.pending
            let remaining = source.size - accepted
            let count = if (room < remaining) { room } else { remaining }
            bufferedAppend(call, cache, source, accepted, count, accepted)
            accepted += count
        }
        bufferedCommit(call, accepted)
        accepted
    }

    private func writeDirect(call: CompositeCall, source: ByteView): Int64 {
        call.check()
        let count = try {
            output.write(source, options: call.options).await()
        } catch (error: IOException) {
            if (error.transferred > 0 && error.transferred <= source.size) { lowerDirty = true }
            throw call.failure(error, validateTransfer(error.transferred, source.size,
                "Writer reported an invalid transferred count"))
        }
        let written = validateTransfer(count, source.size, "Writer returned an invalid byte count")
        if (written == 0) {
            throw call.failure(IOException(IOErrorKind.WriteZero, "Writer made no progress", transferred: 0), 0)
        }
        lowerDirty = true
        call.seal()
        written
    }

    /* A drain needed to make room reports only the new input as its progress. */
    private func drainInto(call: CompositeCall, accepted: Int64): Unit {
        try {
            bufferedDrain(call, cache, { pending => output.write(pending, options: call.options).await() })
        } catch (error: IOException) {
            if (error.transferred > 0) { lowerDirty = true }
            throw call.failure(error, accepted)
        }
        lowerDirty = true
    }

    private func flushInto(call: CompositeCall): Unit {
        if (finished.load()) {
            call.seal()
            return
        }
        let sent = try {
            bufferedDrain(call, cache, { pending => output.write(pending, options: call.options).await() })
        } catch (error: IOException) {
            if (error.transferred > 0) { lowerDirty = true }
            throw call.failure(error, error.transferred)
        }
        if (sent > 0) { lowerDirty = true }
        try {
            flushLower(call, sent)
        } catch (error: IOException) {
            throw call.failure(error, error.transferred)
        }
        bufferedCommit(call, sent)
    }

    /*
     * Close with drain permission. It submits only what this layer can still
     * hand over — local pending, or bytes a lower layer holds unflushed — so a
     * wrapper whose output is already clean does not flush the same sink twice.
     */
    private func drainOnly(call: CompositeCall): Unit {
        if (finished.load()) { return }
        let sent = if (cache.pending > 0) {
            let accepted = bufferedDrain(call, cache, { pending => output.write(pending, options: call.options).await() })
            lowerDirty = true
            accepted
        } else { Int64(0) }
        if (lowerDirty) { flushLower(call, sent) }
    }

    private func release(call: CompositeCall, aborting: Bool): Unit {
        endWrite()
        if (leaveOpen) { return }
        if (let Some(resource) <- (output as AsyncResource)) {
            if (aborting) {
                resource.abort().await()
            } else {
                call.closeChildAsync(resource)
            }
        }
    }

    private func requireWritable(): Unit {
        if (finished.load()) { throw IOException(IOErrorKind.Closed, 0) }
    }

    /*
     * Physical position plus pending must stay representable before a write is
     * accepted; only a seekable output can tell us the physical part.
     */
    private func ensureRange(call: CompositeCall, count: Int64): Unit {
        if (let Some(lower) <- (output as AsyncSeekable)) {
            call.check()
            let base = lower.position(options: call.options).await()
            let pending = cache.pending
            if (base < 0 || pending > Int64.Max - base || count > Int64.Max - (base + pending)) {
                throw call.failure(IOException(IOErrorKind.LimitExceeded, 0), 0)
            }
        }
    }

    /*
     * §6.5 flush order: submit this layer's pending, then propagate to a lower
     * flusher. A lower failure reports this layer's submission as progress and
     * keeps the lower cause; the caller decides whether that seals.
     */
    func flushLower(call: CompositeCall, sent: Int64): Unit {
        if (let Some(lower) <- (output as AsyncFlusher)) {
            call.check(transferred: sent)
            try {
                lower.flush(options: call.options).await()
            } catch (error: IOException) {
                /* Terminal drains still have to arbitrate a later abort. */
                throw IOException(error.kind, sent, nativeStatus: error.nativeStatus, causes: [error])
            }
        }
        lowerDirty = false
    }

    /* §6.5 seek: a flush failure leaves the cursor alone and reports 0 progress. */
    func drainForSeek(call: CompositeCall): Int64 {
        let sent = try {
            bufferedDrain(call, cache, { pending => output.write(pending, options: call.options).await() })
        } catch (error: IOException) {
            if (error.transferred > 0) { lowerDirty = true }
            throw call.failure(error, 0)
        }
        if (sent > 0) { lowerDirty = true }
        try {
            flushLower(call, sent)
        } catch (error: IOException) {
            throw call.failure(error, 0)
        }
        sent
    }
}

extend<W> AsyncBufferedWriter<W> <: AsyncSeekable where W <: AsyncSeekable {
    public func position(options!: IOOptions = IOOptions()): Operation<Int64> {
        slot.start(options, Option<Int64>.None, { call =>
            bufferedWritePosition(call, cache, { => output.position(options: call.options).await() })
        })
    }

    public func seek(from: SeekFrom, options!: IOOptions = IOOptions()): Operation<Int64> {
        validateAbsoluteSeek(from)
        slot.start(options, Option<Int64>.None, { call =>
            bufferedWriteSeek(call, cache, from,
                { => drainForSeek(call) },
                { =>
                    let base = output.position(options: call.options).await()
                    call.check()
                    base
                },
                { target => output.seek(target, options: call.options).await() })
        })
    }
}

extend<W> AsyncBufferedWriter<W> <: AsyncSized where W <: AsyncSeekable & AsyncSized {
    public func length(options!: IOOptions = IOOptions()): Operation<Int64> {
        slot.start(options, Option<Int64>.None, { call =>
            let physical = output.length(options: call.options).await()
            if (cache.pending == 0) {
                call.commit { physical }
            } else {
                let base = output.position(options: call.options).await()
                call.commit {
                    let logical = bufferedLogicalPosition(base, cache.pending)
                    if (logical > physical) { logical } else { physical }
                }
            }
        })
    }
}

/* Half-close exists only when the lower writer can end its own direction. */
extend<W> AsyncBufferedWriter<W> <: AsyncWriteShutdown where W <: AsyncWriteShutdown {
    public func shutdownWrite(options!: IOOptions = IOOptions()): Operation<Unit> {
        slot.start(options, Option<Unit>.None, { call => shutdownInto(call) }, admit: { => () })
    }
}

public class DirectBufferedWriter<W> <: DirectByteWriter & DirectFlusher & DirectResource where W <: DirectWriter {
    let output: W
    let leaveOpen: Bool
    let cache: BufferedWriteCache
    let slot: CompositeResource
    private let finished = AtomicBool(false)
    /* Same meaning as the async model: accepted below, not yet flushed below. */
    var lowerDirty = false

    public init(output: W, capacity!: Int64 = 8192, leaveOpen!: Bool = true) {
        this.output = output
        this.leaveOpen = leaveOpen
        this.cache = BufferedWriteCache(capacity)
        this.slot = CompositeResource(output.clock)
    }

    public prop clock: Clock {
        get() { output.clock }
    }

    public prop bufferedBytes: Int64 {
        get() { cache.pending }
    }

    public func isClosed(): Bool { slot.isClosed() }

    public func write(source: ByteView, options!: IOOptions = IOOptions()): Int64 {
        slot.run(options, if (source.size == 0) { Option<Int64>.Some(0) } else { Option<Int64>.None },
            { call => accept(call, source) }, admit: { => requireWritable() })
    }

    public func writeByte(value: Byte, options!: IOOptions = IOOptions()): Unit {
        slot.run(options, Option<Unit>.None, { call =>
            ensureRange(call, 1)
            while (!cache.prepareRoom()) {
                drainInto(call, 0)
            }
            bufferedCommitByte(call, cache, value)
        }, admit: { => requireWritable() })
    }

    public func flush(options!: IOOptions = IOOptions()): Unit {
        slot.run(options, Option<Unit>.None, { call => flushInto(call) })
    }

    public func close(options!: IOOptions = IOOptions()): Unit {
        slot.closeDirect(options, { call => drainOnly(call) }, { call, aborting => release(call, aborting) })
    }

    public func abort(): Unit {
        slot.abortDirect({ call, aborting => release(call, aborting) })
    }

    func endWrite(): Unit {
        lowerDirty = false
        cache.discard()
        finished.store(true)
    }

    func shutdownInto(call: CompositeCall): Unit {
        if (finished.load()) {
            call.seal()
            return
        }
        var failure: Option<IOException> = None
        try {
            bufferedDrain(call, cache, { pending => output.write(pending, options: call.options) })
            call.check()
            if (let Some(lower) <- (output as DirectWriteShutdown)) {
                lower.shutdownWrite(options: call.options)
            }
        } catch (error: IOException) {
            failure = Some(error)
        } catch (error: Exception) {
            endWrite()
            throw error
        } catch (error: Error) {
            endWrite()
            throw error
        }
        endWrite()
        if (let Some(error) <- failure) {
            throw call.failure(IOException(error.kind, 0, causes: [error]), 0)
        }
        call.commit({ => () })
    }

    private func accept(call: CompositeCall, source: ByteView): Int64 {
        ensureRange(call, source.size)
        if (source.size >= cache.capacity) {
            if (cache.pending > 0) { drainInto(call, 0) }
            return writeDirect(call, source)
        }
        var accepted: Int64 = 0
        while (accepted < source.size) {
            if (!cache.prepareRoom()) { drainInto(call, accepted) }
            let room = cache.capacity - cache.pending
            let remaining = source.size - accepted
            let count = if (room < remaining) { room } else { remaining }
            bufferedAppend(call, cache, source, accepted, count, accepted)
            accepted += count
        }
        bufferedCommit(call, accepted)
        accepted
    }

    private func writeDirect(call: CompositeCall, source: ByteView): Int64 {
        call.check()
        let count = try {
            output.write(source, options: call.options)
        } catch (error: IOException) {
            if (error.transferred > 0 && error.transferred <= source.size) { lowerDirty = true }
            throw call.failure(error, validateTransfer(error.transferred, source.size,
                "Writer reported an invalid transferred count"))
        }
        let written = validateTransfer(count, source.size, "Writer returned an invalid byte count")
        if (written == 0) {
            throw call.failure(IOException(IOErrorKind.WriteZero, "Writer made no progress", transferred: 0), 0)
        }
        lowerDirty = true
        call.seal()
        written
    }

    private func drainInto(call: CompositeCall, accepted: Int64): Unit {
        try {
            bufferedDrain(call, cache, { pending => output.write(pending, options: call.options) })
        } catch (error: IOException) {
            if (error.transferred > 0) { lowerDirty = true }
            throw call.failure(error, accepted)
        }
        lowerDirty = true
    }

    func flushLower(call: CompositeCall, sent: Int64): Unit {
        if (let Some(lower) <- (output as DirectFlusher)) {
            call.check(transferred: sent)
            try {
                lower.flush(options: call.options)
            } catch (error: IOException) {
                /* Terminal drains still have to arbitrate a later abort. */
                throw IOException(error.kind, sent, nativeStatus: error.nativeStatus, causes: [error])
            }
        }
        lowerDirty = false
    }

    private func flushInto(call: CompositeCall): Unit {
        if (finished.load()) {
            call.seal()
            return
        }
        let sent = try {
            bufferedDrain(call, cache, { pending => output.write(pending, options: call.options) })
        } catch (error: IOException) {
            if (error.transferred > 0) { lowerDirty = true }
            throw call.failure(error, error.transferred)
        }
        if (sent > 0) { lowerDirty = true }
        try {
            flushLower(call, sent)
        } catch (error: IOException) {
            throw call.failure(error, error.transferred)
        }
        bufferedCommit(call, sent)
    }

    private func drainOnly(call: CompositeCall): Unit {
        if (finished.load()) { return }
        let sent = if (cache.pending > 0) {
            let accepted = bufferedDrain(call, cache, { pending => output.write(pending, options: call.options) })
            lowerDirty = true
            accepted
        } else { Int64(0) }
        if (lowerDirty) { flushLower(call, sent) }
    }

    private func release(call: CompositeCall, aborting: Bool): Unit {
        endWrite()
        if (leaveOpen) { return }
        if (let Some(resource) <- (output as DirectResource)) {
            if (aborting) {
                resource.abort()
            } else {
                call.closeChildDirect(resource)
            }
        }
    }

    private func requireWritable(): Unit {
        if (finished.load()) { throw IOException(IOErrorKind.Closed, 0) }
    }

    private func ensureRange(call: CompositeCall, count: Int64): Unit {
        if (let Some(lower) <- (output as DirectSeekable)) {
            call.check()
            let base = lower.position(options: call.options)
            let pending = cache.pending
            if (base < 0 || pending > Int64.Max - base || count > Int64.Max - (base + pending)) {
                throw call.failure(IOException(IOErrorKind.LimitExceeded, 0), 0)
            }
        }
    }

    func drainForSeek(call: CompositeCall): Int64 {
        let sent = try {
            bufferedDrain(call, cache, { pending => output.write(pending, options: call.options) })
        } catch (error: IOException) {
            if (error.transferred > 0) { lowerDirty = true }
            throw call.failure(error, 0)
        }
        if (sent > 0) { lowerDirty = true }
        try {
            flushLower(call, sent)
        } catch (error: IOException) {
            throw call.failure(error, 0)
        }
        sent
    }
}

extend<W> DirectBufferedWriter<W> <: DirectSeekable where W <: DirectSeekable {
    public func position(options!: IOOptions = IOOptions()): Int64 {
        slot.run(options, Option<Int64>.None, { call =>
            bufferedWritePosition(call, cache, { => output.position(options: call.options) })
        })
    }

    public func seek(from: SeekFrom, options!: IOOptions = IOOptions()): Int64 {
        validateAbsoluteSeek(from)
        slot.run(options, Option<Int64>.None, { call =>
            bufferedWriteSeek(call, cache, from,
                { => drainForSeek(call) },
                { =>
                    let base = output.position(options: call.options)
                    call.check()
                    base
                },
                { target => output.seek(target, options: call.options) })
        })
    }
}

extend<W> DirectBufferedWriter<W> <: DirectSized where W <: DirectSeekable & DirectSized {
    public func length(options!: IOOptions = IOOptions()): Int64 {
        slot.run(options, Option<Int64>.None, { call =>
            let physical = output.length(options: call.options)
            if (cache.pending == 0) {
                call.commit { physical }
            } else {
                let base = output.position(options: call.options)
                call.commit {
                    let logical = bufferedLogicalPosition(base, cache.pending)
                    if (logical > physical) { logical } else { physical }
                }
            }
        })
    }
}

extend<W> DirectBufferedWriter<W> <: DirectWriteShutdown where W <: DirectWriteShutdown {
    public func shutdownWrite(options!: IOOptions = IOOptions()): Unit {
        slot.run(options, Option<Unit>.None, { call => shutdownInto(call) }, admit: { => () })
    }
}
