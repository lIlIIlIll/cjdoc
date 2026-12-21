package oros.io

import oros.bytes.ByteView
import oros.time.Clock
import std.sync.{AtomicBool, Monitor}

/*
 * Text-layer failure state shared by the reader and writer (§6.10).
 *
 * `taken` is this public call's logical source consumption or accepted output.
 * A stop that arrives before any byte moved is retryable with a fresh token, so
 * it neither faults the layer nor keeps a hidden half result; once a byte moved
 * the category is reported with that exact progress and the layer is faulted.
 * Busy is refused admission, not a failure of a running text call.
 */
class TextFault {
    var taken: Int64 = 0
    /* The first real failure; later Faulted calls carry it as a cause. */
    private let gate = Monitor()
    private var original: Option<IOException> = None

    /* Checked after the resource's own lifecycle, before any slot is taken. */
    func admit(): Unit {
        if (let Some(error) <- synchronized(gate) { original }) {
            throw IOException(IOErrorKind.Faulted, "Text layer already failed", causes: [error])
        }
    }

    func reset(): Unit { taken = 0 }

    func failed(error: IOException, call: CompositeCall): IOException {
        let result = call.failure(error, taken)
        /* Classify the winner, not a later lower failure carried as a cause. */
        let retryable = result.transferred == 0 && (result.kind == IOErrorKind.Cancelled ||
            result.kind == IOErrorKind.TimedOut || result.kind == IOErrorKind.Busy)
        if (!retryable) {
            synchronized(gate) { if (original.isNone()) { original = Some(result) } }
        }
        result
    }
}

/* One code point encoded into the caller's four-byte scratch area. */
func encodeRuneInto(value: Rune, into: Array<Byte>): Int64 {
    let code = UInt32(value)
    if (code < 0x80) {
        into[0] = UInt8(code)
        return 1
    }
    if (code < 0x800) {
        into[0] = UInt8(0xc0 | (code >> 6))
        into[1] = UInt8(0x80 | (code & 0x3f))
        return 2
    }
    if (code < 0x10000) {
        into[0] = UInt8(0xe0 | (code >> 12))
        into[1] = UInt8(0x80 | ((code >> 6) & 0x3f))
        into[2] = UInt8(0x80 | (code & 0x3f))
        return 3
    }
    into[0] = UInt8(0xf0 | (code >> 18))
    into[1] = UInt8(0x80 | ((code >> 12) & 0x3f))
    into[2] = UInt8(0x80 | ((code >> 6) & 0x3f))
    into[3] = UInt8(0x80 | (code & 0x3f))
    4
}

/*
 * Text output over one Writer. The body writes the string's existing UTF-8
 * view, so nothing is copied first; a single rune uses four bytes of scratch.
 * There is no cross-call pending: every accepted byte belongs to the lower
 * layer when the call returns.
 *
 * Progress is this call's accepted bytes, so `writeLine` counts a body that
 * was accepted before the LF stopped. Faulted keeps `flush`/`close`/`abort`
 * available and never replays failed text.
 */
public class AsyncUtf8Writer<W> <: AsyncFlusher & AsyncResource where W <: AsyncWriter {
    let output: W
    let leaveOpen: Bool
    let clockValue: Clock
    let slot: CompositeResource
    let fault = TextFault()
    let scratch = Array<Byte>(4, repeat: 0)
    /* Set once the write direction ends; later writes are Closed(0). */
    let finished = AtomicBool(false)
    /* Set by accepted output, cleared by a successful lower flush. */
    var dirty = false

    public init(output: W, leaveOpen!: Bool = true) {
        this.output = output
        this.leaveOpen = leaveOpen
        this.clockValue = output.clock
        this.slot = CompositeResource(output.clock)
    }

    public prop clock: Clock {
        get() { clockValue }
    }

    public func isClosed(): Bool { slot.isClosed() }

    public func write(text: String, options!: IOOptions = IOOptions()): Operation<Unit> {
        slot.start(options, Option<Unit>.None, { call => writeBody(call, text) }, admit: { => admitWrite() })
    }

    public func writeRune(value: Rune, options!: IOOptions = IOOptions()): Operation<Unit> {
        slot.start(options, Option<Unit>.None, { call =>
            /* The scratch stays alive because this instance does. */
            let size = encodeRuneInto(value, scratch)
            writeBytes(call, ByteView(scratch).slice(0, size))
        }, admit: { => admitWrite() })
    }

    /* Body and LF are submitted separately under one call and one progress. */
    public func writeLine(text: String, options!: IOOptions = IOOptions()): Operation<Unit> {
        slot.start(options, Option<Unit>.None, { call => lineBody(call, text) }, admit: { => admitWrite() })
    }

    public func flush(options!: IOOptions = IOOptions()): Operation<Unit> {
        slot.start(options, Option<Unit>.None, { call =>
            if (finished.load()) {
                call.commit({ => () })
                return
            }
            call.check()
            fault.reset()
            if (let Some(lower) <- (output as AsyncFlusher)) {
                try {
                    lower.flush(options: call.options).await()
                } catch (error: IOException) {
                    throw fault.failed(error, call)
                }
                dirty = false
                call.commit({ => () })
                return
            }
            call.commit({ => () })
        }, admit: { => () })
    }

    public func close(options!: IOOptions = IOOptions()): Operation<Unit> {
        slot.closeAsync(options, { call => drain(call) }, { call, aborting => release(call, aborting) })
    }

    public func abort(): Operation<Unit> { slot.abortAsync({ call, aborting => release(call, aborting) }) }

    private func admitWrite(): Unit {
        if (finished.load()) { throw IOException(IOErrorKind.Closed, 0) }
        fault.admit()
    }

    private func writeBody(call: CompositeCall, text: String): Unit {
        writeBytes(call, ByteView(text))
    }

    private func writeBytes(call: CompositeCall, bytes: ByteView): Unit {
        fault.reset()
        try {
            push(call, bytes)
            /* A stop between the last acceptance and this commit is a failure of
             * this call, so it keeps the accepted prefix instead of reporting 0. */
            call.commit({ => () })
        } catch (error: IOException) {
            throw fault.failed(error, call)
        }
    }

    private func lineBody(call: CompositeCall, text: String): Unit {
        fault.reset()
        try {
            push(call, ByteView(text))
            /* A literal's raw data, so no concatenation copy and no allocation. */
            push(call, ByteView("\n"))
            call.commit({ => () })
        } catch (error: IOException) {
            throw fault.failed(error, call)
        }
    }

    /*
     * Whole-view submission. Each iteration takes the unsent suffix, so a
     * short acceptance is continued and a zero acceptance is WriteZero. A
     * failing child already carries its own prefix; adding it once keeps this
     * layer's progress exact without a second count.
     */
    private func push(call: CompositeCall, view: ByteView): Unit {
        var offset: Int64 = 0
        while (offset < view.size) {
            call.check(transferred: fault.taken)
            let piece = view.slice(offset, view.size - offset)
            let accepted = try {
                output.write(piece, options: call.options).await()
            } catch (error: IOException) {
                requireToolPrefix(error.transferred, piece.size, "Writer")
                if (error.transferred > 0) { dirty = true }
                fault.taken += error.transferred
                throw IOException(error.kind, "", transferred: fault.taken, causes: [error])
            }
            if (accepted < 0 || accepted > piece.size) {
                throw IllegalStateException("Writer returned an invalid byte count")
            }
            if (accepted == 0) {
                throw IOException(IOErrorKind.WriteZero, "Writer accepted no bytes", transferred: fault.taken)
            }
            fault.taken += accepted
            dirty = true
            offset += accepted
        }
    }

    private func drain(call: CompositeCall): Unit {
        /* No accepted output means no drain obligation (§8.3 step 3). */
        if (!dirty) { return }
        if (let Some(lower) <- (output as AsyncFlusher)) {
            lower.flush(options: call.options).await()
            dirty = false
        }
    }

    func release(call: CompositeCall, aborting: Bool): Unit {
        if (leaveOpen) { return }
        if (let Some(resource) <- (output as AsyncResource)) {
            if (aborting) {
                /* Abort never becomes a draining close. */
                resource.abort().await()
            } else {
                call.closeChildAsync(resource)
            }
        }
    }
}

public class DirectUtf8Writer<W> <: DirectFlusher & DirectResource where W <: DirectWriter {
    let output: W
    let leaveOpen: Bool
    let clockValue: Clock
    let slot: CompositeResource
    let fault = TextFault()
    let scratch = Array<Byte>(4, repeat: 0)
    let finished = AtomicBool(false)
    /* Set by accepted output, cleared by a successful lower flush. */
    var dirty = false

    public init(output: W, leaveOpen!: Bool = true) {
        this.output = output
        this.leaveOpen = leaveOpen
        this.clockValue = output.clock
        this.slot = CompositeResource(output.clock)
    }

    public prop clock: Clock {
        get() { clockValue }
    }

    public func isClosed(): Bool { slot.isClosed() }

    public func write(text: String, options!: IOOptions = IOOptions()): Unit {
        slot.run(options, Option<Unit>.None, { call => writeBody(call, text) }, admit: { => admitWrite() })
    }

    public func writeRune(value: Rune, options!: IOOptions = IOOptions()): Unit {
        slot.run(options, Option<Unit>.None, { call =>
            let size = encodeRuneInto(value, scratch)
            writeBytes(call, ByteView(scratch).slice(0, size))
        }, admit: { => admitWrite() })
    }

    public func writeLine(text: String, options!: IOOptions = IOOptions()): Unit {
        slot.run(options, Option<Unit>.None, { call => lineBody(call, text) }, admit: { => admitWrite() })
    }

    public func flush(options!: IOOptions = IOOptions()): Unit {
        slot.run(options, Option<Unit>.None, { call =>
            if (finished.load()) {
                call.commit({ => () })
                return
            }
            call.check()
            fault.reset()
            if (let Some(lower) <- (output as DirectFlusher)) {
                try {
                    lower.flush(options: call.options)
                } catch (error: IOException) {
                    throw fault.failed(error, call)
                }
                dirty = false
            }
            call.commit({ => () })
        }, admit: { => () })
    }

    public func close(options!: IOOptions = IOOptions()): Unit {
        slot.closeDirect(options, { call => drain(call) }, { call, aborting => release(call, aborting) })
    }

    public func abort(): Unit { slot.abortDirect({ call, aborting => release(call, aborting) }) }

    private func admitWrite(): Unit {
        if (finished.load()) { throw IOException(IOErrorKind.Closed, 0) }
        fault.admit()
    }

    private func writeBody(call: CompositeCall, text: String): Unit {
        writeBytes(call, ByteView(text))
    }

    private func writeBytes(call: CompositeCall, bytes: ByteView): Unit {
        fault.reset()
        try {
            push(call, bytes)
            /* A stop between the last acceptance and this commit is a failure of
             * this call, so it keeps the accepted prefix instead of reporting 0. */
            call.commit({ => () })
        } catch (error: IOException) {
            throw fault.failed(error, call)
        }
    }

    private func lineBody(call: CompositeCall, text: String): Unit {
        fault.reset()
        try {
            push(call, ByteView(text))
            push(call, ByteView("\n"))
            /* Sealing inside this try keeps an accepted body's count on failure. */
            call.commit({ => () })
        } catch (error: IOException) {
            throw fault.failed(error, call)
        }
    }

    private func push(call: CompositeCall, view: ByteView): Unit {
        var offset: Int64 = 0
        while (offset < view.size) {
            call.check(transferred: fault.taken)
            let piece = view.slice(offset, view.size - offset)
            let accepted = try {
                output.write(piece, options: call.options)
            } catch (error: IOException) {
                requireToolPrefix(error.transferred, piece.size, "Writer")
                if (error.transferred > 0) { dirty = true }
                fault.taken += error.transferred
                throw IOException(error.kind, "", transferred: fault.taken, causes: [error])
            }
            if (accepted < 0 || accepted > piece.size) {
                throw IllegalStateException("Writer returned an invalid byte count")
            }
            if (accepted == 0) {
                throw IOException(IOErrorKind.WriteZero, "Writer accepted no bytes", transferred: fault.taken)
            }
            fault.taken += accepted
            dirty = true
            offset += accepted
        }
    }

    private func drain(call: CompositeCall): Unit {
        if (!dirty) { return }
        if (let Some(lower) <- (output as DirectFlusher)) {
            lower.flush(options: call.options)
            dirty = false
        }
    }

    func release(call: CompositeCall, aborting: Bool): Unit {
        if (leaveOpen) { return }
        if (let Some(resource) <- (output as DirectResource)) {
            if (aborting) {
                resource.abort()
            } else {
                call.closeChildDirect(resource)
            }
        }
    }
}

/*
 * Half-closing text output exists only when the lower writer can do it. The
 * text layer has no pending, so the top-level progress is 0 and the lower
 * layer's drain progress stays in `causes`; a failed attempt still ends this
 * direction instead of reopening it.
 */
extend<W> AsyncUtf8Writer<W> <: AsyncWriteShutdown where W <: AsyncWriteShutdown {
    public func shutdownWrite(options!: IOOptions = IOOptions()): Operation<Unit> {
        slot.start(options, Option<Unit>.None, { call =>
            if (finished.load()) {
                call.commit({ => () })
                return
            }
            call.check()
            try {
                if (let Some(lower) <- (output as AsyncWriteShutdown)) {
                    /* The lower layer owns the real drain of already accepted bytes. */
                    lower.shutdownWrite(options: call.options).await()
                }
            } catch (error: IOException) {
                /* A stop or child failure still ends this direction, at 0 progress. */
                finished.store(true)
                throw call.failure(error, 0)
            } catch (error: Exception) {
                finished.store(true)
                throw error
            } catch (error: Error) {
                finished.store(true)
                throw error
            }
            finished.store(true)
            call.commit({ => () })
        }, admit: { => () })
    }
}

extend<W> DirectUtf8Writer<W> <: DirectWriteShutdown where W <: DirectWriteShutdown {
    public func shutdownWrite(options!: IOOptions = IOOptions()): Unit {
        slot.run(options, Option<Unit>.None, { call =>
            if (finished.load()) {
                call.commit({ => () })
                return
            }
            call.check()
            try {
                if (let Some(lower) <- (output as DirectWriteShutdown)) {
                    lower.shutdownWrite(options: call.options)
                }
            } catch (error: IOException) {
                finished.store(true)
                throw call.failure(error, 0)
            } catch (error: Exception) {
                finished.store(true)
                throw error
            } catch (error: Error) {
                finished.store(true)
                throw error
            }
            finished.store(true)
            call.commit({ => () })
        }, admit: { => () })
    }
}
