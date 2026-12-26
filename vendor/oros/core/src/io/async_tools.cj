package oros.io

import oros.bytes.{ByteBuffer, ByteView}
import oros.time.Clock

/*
 * Whole-transfer tools (async interfaces §4). Each public tool owns one
 * composition: the participating direction stays held for the whole call, every
 * child request inherits the same stop context, and the accounting loop is
 * written once. Async passes a closure that awaits the real child inside the
 * scoped continuation; Direct passes the inline call.
 */

/* A child count is either a short success or a program error, never negative. */
func requireToolCount(count: Int64, requested: Int64, side: String): Unit {
    if (count < 0 || count > requested) {
        throw IllegalStateException("${side} returned an invalid byte count")
    }
}

/* A failure's attached prefix must fit the request that produced it. */
func requireToolPrefix(transferred: Int64, requested: Int64, side: String): Unit {
    if (transferred < 0 || transferred > requested) {
        throw IllegalStateException("${side} reported an invalid byte count")
    }
}

/* Success is committed under the call gate; a latched stop keeps exact progress. */
func commitToolResult<T>(call: CompositeCall, transferred: Int64, value: T): T {
    try {
        return call.commit({ => value })
    } catch (error: IOException) {
        throw call.failure(error, transferred)
    }
}

func commitToolUnit(call: CompositeCall, transferred: Int64): Unit {
    try {
        call.commit({ => () })
    } catch (error: IOException) {
        throw call.failure(error, transferred)
    }
}

/*
 * Deadlines reach both endpoints, so a deadline needs one clock domain. This is
 * the composition preflight mirrored by the reader wrappers: it runs before any
 * composition state, so a foreign deadline changes no endpoint.
 */
func requireToolDomains(first: Clock, second: Clock, options: IOOptions): Unit {
    options.checkClock(first)
    options.checkClock(second)
}

/* ---- readExact ---- */

func runToolReadExact(call: CompositeCall, destination: Array<Byte>, read: (Array<Byte>) -> Int64): Unit {
    var done: Int64 = 0
    while (done < destination.size) {
        call.check(transferred: done)
        let target = destination[done..]
        let count = try {
            read(target)
        } catch (error: IOException) {
            requireToolPrefix(error.transferred, target.size, "Reader")
            throw call.settledChildFailure(error, done + error.transferred)
        }
        requireToolCount(count, target.size, "Reader")
        done += count
        if (count == 0) {
            throw call.failure(IOException(IOErrorKind.UnexpectedEof,
                "Source ended before the destination filled", transferred: done), done)
        }
    }
    commitToolUnit(call, done)
}

public func readExactAsync(from: AsyncReader, destination: Array<Byte>,
    options!: IOOptions = IOOptions()): Operation<Unit> {
    /* §4.2: an empty target is unconditional no-work success, no lower query. */
    if (destination.size == 0) { return Operation<Unit>.completed(()) }
    composeAsync(from.clock, options, { call =>
        runToolReadExact(call, destination, { target => from.read(target, options: call.options).await() })
    })
}

public func readExactDirect(from: DirectReader, destination: Array<Byte>,
    options!: IOOptions = IOOptions()): Unit {
    /* §4.2: an empty target is unconditional no-work success, no lower query. */
    if (destination.size == 0) { return }
    composeDirect(from.clock, options, { call =>
        runToolReadExact(call, destination, { target => from.read(target, options: call.options) })
    })
}

/* ---- writeAll ---- */

func runToolWriteAll(call: CompositeCall, source: ByteView, write: (ByteView) -> Int64): Unit {
    var done: Int64 = 0
    while (done < source.size) {
        call.check(transferred: done)
        let remaining = source.slice(done, source.size - done)
        let count = try {
            write(remaining)
        } catch (error: IOException) {
            requireToolPrefix(error.transferred, remaining.size, "Writer")
            throw call.settledChildFailure(error, done + error.transferred)
        }
        requireToolCount(count, remaining.size, "Writer")
        if (count == 0) {
            throw call.failure(IOException(IOErrorKind.WriteZero, "Target accepted no bytes",
                transferred: done), done)
        }
        done += count
    }
    commitToolUnit(call, done)
}

public func writeAllAsync(to: AsyncWriter, source: ByteView,
    options!: IOOptions = IOOptions()): Operation<Unit> {
    /* §4.3: an empty source is unconditional no-work success, no lower query. */
    if (source.size == 0) { return Operation<Unit>.completed(()) }
    composeAsync(to.clock, options, { call =>
        runToolWriteAll(call, source, { chunk => to.write(chunk, options: call.options).await() })
    })
}

public func writeAllDirect(to: DirectWriter, source: ByteView,
    options!: IOOptions = IOOptions()): Unit {
    /* §4.3: an empty source is unconditional no-work success, no lower query. */
    if (source.size == 0) { return }
    composeDirect(to.clock, options, { call =>
        runToolWriteAll(call, source, { chunk => to.write(chunk, options: call.options) })
    })
}

/* ---- readToEnd ---- */

func readToEndRequestSize(call: CompositeCall, accumulated: Int64, remaining: Int64, chunkSize: Int64): Int64 {
    let want = boundedReadToEndSize(accumulated, remaining, chunkSize)
    if (want != 0) { return want }
    throw call.failure(IOException(IOErrorKind.LimitExceeded, "Source exceeds the requested limit",
        transferred: accumulated), accumulated)
}

func runToolReadToEnd(call: CompositeCall, maxBytes: Int64, read: (Array<Byte>) -> Int64): Array<Byte> {
    let out = ByteBuffer()
    let chunk = Array<Byte>(8192, repeat: 0)
    while (true) {
        let remaining = maxBytes - out.length
        let want = readToEndRequestSize(call, out.length, remaining, chunk.size)
        call.check(transferred: out.length)
        let target = chunk.slice(0, want)
        let count = try {
            read(target)
        } catch (error: IOException) {
            requireToolPrefix(error.transferred, want, "Reader")
            throw call.settledChildFailure(error, out.length + error.transferred)
        }
        requireToolCount(count, want, "Reader")
        if (count == 0) {
            return commitToolResult(call, out.length, out.takeArray())
        }
        if (count > remaining) {
            throw call.failure(IOException(IOErrorKind.LimitExceeded, "Source exceeds the requested limit",
                transferred: out.length + count), out.length + count)
        }
        out.append(ByteView(chunk).slice(0, count))
    }
    throw IllegalStateException("Unreachable readToEnd loop exit")
}

public func readToEndAsync(from: AsyncReader, maxBytes: Int64,
    options!: IOOptions = IOOptions()): Operation<Array<Byte>> {
    if (maxBytes < 0) { throw IllegalArgumentException("Negative limit") }
    composeAsync(from.clock, options, { call =>
        runToolReadToEnd(call, maxBytes, { target => from.read(target, options: call.options).await() })
    })
}

public func readToEndDirect(from: DirectReader, maxBytes: Int64,
    options!: IOOptions = IOOptions()): Array<Byte> {
    if (maxBytes < 0) { throw IllegalArgumentException("Negative limit") }
    composeDirect(from.clock, options, { call =>
        runToolReadToEnd(call, maxBytes, { target => from.read(target, options: call.options) })
    })
}

/* ---- copy ---- */

/*
 * The pending view is independent storage for a caller-owned buffer: the tool
 * copies the unaccepted suffix once and never touches that storage again. With
 * the default workspace the exception holds the tool's own array directly.
 */
func copyPendingView(buffer: Array<Byte>, start: Int64, end: Int64, callerOwned: Bool): ByteView {
    if (start >= end) { return ByteView(Array<Byte>()) }
    let view = ByteView(buffer).slice(start, end - start)
    if (callerOwned) { return ByteView(view.toArray()) }
    view
}

func copyFailureOf(call: CompositeCall, error: IOException, readBytes: Int64, writtenBytes: Int64,
    pending: ByteView): CopyException {
    let resolved = call.failure(error, writtenBytes)
    CopyException(resolved.kind, "Copy failed", readBytes: readBytes, writtenBytes: writtenBytes,
        pending: pending, causes: [resolved])
}

/* A stop seen by the tool itself: nothing is read-and-unwritten at that point. */
func copyStopOf(call: CompositeCall, code: Int32, written: Int64): CopyException {
    let kind = IOErrorKind.fromStatusCode(code)
    call.failure(IOException(kind, written), written)
    CopyException(kind, "Copy stopped", readBytes: written, writtenBytes: written,
        pending: ByteView(Array<Byte>()))
}

/* Reserve only the representable part of the next read, before touching the source. */
func copyReadTarget(call: CompositeCall, buffer: Array<Byte>, written: Int64): Array<Byte> {
    let room = Int64.Max - written
    if (room == 0) {
        throw copyFailureOf(call, IOException(IOErrorKind.LimitExceeded,
            "Copy progress cannot be represented"), Int64.Max, Int64.Max, ByteView.empty)
    }
    let want = if (buffer.size <= room) { buffer.size } else { room }
    buffer.slice(0, want)
}

func runToolCopy(call: CompositeCall, buffer: Array<Byte>, callerOwned: Bool,
    read: (Array<Byte>) -> Int64, write: (ByteView) -> Int64): Int64 {
    var written: Int64 = 0
    while (true) {
        let stopped = call.stopKind()
        if (stopped != 0) { throw copyStopOf(call, stopped, written) }
        let target = copyReadTarget(call, buffer, written)
        let want = target.size
        let count = try {
            read(target)
        } catch (error: IOException) {
            requireToolPrefix(error.transferred, want, "Reader")
            /*
             * A failing source read may still deliver a valid prefix. Those
             * bytes are read but unwritten; copy keeps them as pending and does
             * not write them itself.
             */
            throw copyFailureOf(call, error, written + error.transferred, written,
                copyPendingView(buffer, 0, error.transferred, callerOwned))
        }
        requireToolCount(count, want, "Reader")
        if (count == 0) {
            let completed = written
            try {
                return call.commit({ => completed })
            } catch (error: IOException) {
                throw copyFailureOf(call, error, completed, completed, ByteView(Array<Byte>()))
            }
        }
        var offset: Int64 = 0
        while (offset < count) {
            let stopped = call.stopKind()
            if (stopped != 0) {
                throw copyFailureOf(call, IOException(IOErrorKind.fromStatusCode(stopped), 0), written + count, written + offset,
                    copyPendingView(buffer, offset, count, callerOwned))
            }
            let accepted = try {
                write(ByteView(buffer).slice(offset, count - offset))
            } catch (error: IOException) {
                requireToolPrefix(error.transferred, count - offset, "Writer")
                throw copyFailureOf(call, error, written + count, written + offset + error.transferred,
                    copyPendingView(buffer, offset + error.transferred, count, callerOwned))
            }
            requireToolCount(accepted, count - offset, "Writer")
            if (accepted == 0) {
                throw copyFailureOf(call, IOException(IOErrorKind.WriteZero, "Target accepted no bytes"),
                    written + count, written + offset, copyPendingView(buffer, offset, count, callerOwned))
            }
            offset += accepted
        }
        written += count
    }
    throw IllegalStateException("Unreachable copy loop exit")
}

public func copyAsync(from: AsyncReader, to: AsyncWriter,
    options!: IOOptions = IOOptions()): Operation<Int64> {
    requireToolDomains(from.clock, to.clock, options)
    composeAsync(from.clock, options, { call =>
        let kind = call.stopKind()
        if (kind != 0) { throw copyStopOf(call, kind, 0) }
        runToolCopy(call, Array<Byte>(8192, repeat: 0), false,
            { target => from.read(target, options: call.options).await() },
            { chunk => to.write(chunk, options: call.options).await() })
    }, checkEntry: false)
}

public func copyAsync(from: AsyncReader, to: AsyncWriter, buffer!: Array<Byte>,
    options!: IOOptions = IOOptions()): Operation<Int64> {
    if (buffer.size == 0) { throw IllegalArgumentException("Copy buffer must not be empty") }
    requireToolDomains(from.clock, to.clock, options)
    composeAsync(from.clock, options, { call =>
        runToolCopy(call, buffer, true,
            { target => from.read(target, options: call.options).await() },
            { chunk => to.write(chunk, options: call.options).await() })
    }, checkEntry: false)
}

public func copyDirect(from: DirectReader, to: DirectWriter,
    options!: IOOptions = IOOptions()): Int64 {
    requireToolDomains(from.clock, to.clock, options)
    composeDirect(from.clock, options, { call =>
        let kind = call.stopKind()
        if (kind != 0) { throw copyStopOf(call, kind, 0) }
        runToolCopy(call, Array<Byte>(8192, repeat: 0), false,
            { target => from.read(target, options: call.options) },
            { chunk => to.write(chunk, options: call.options) })
    }, checkEntry: false)
}

public func copyDirect(from: DirectReader, to: DirectWriter, buffer!: Array<Byte>,
    options!: IOOptions = IOOptions()): Int64 {
    if (buffer.size == 0) { throw IllegalArgumentException("Copy buffer must not be empty") }
    requireToolDomains(from.clock, to.clock, options)
    composeDirect(from.clock, options, { call =>
        runToolCopy(call, buffer, true,
            { target => from.read(target, options: call.options) },
            { chunk => to.write(chunk, options: call.options) })
    }, checkEntry: false)
}

/* ---- remaining ---- */

func runToolRemaining(call: CompositeCall, length: () -> Int64, position: () -> Int64): Int64 {
    call.check()
    let total = try {
        length()
    } catch (error: IOException) {
        throw call.failure(error, 0)
    }
    call.check()
    let current = try {
        position()
    } catch (error: IOException) {
        throw call.failure(error, 0)
    }
    let value = if (total > current) { total - current } else { Int64(0) }
    commitToolResult(call, 0, value)
}

public func remainingAsync<R>(from: R, options!: IOOptions = IOOptions()): Operation<Int64>
    where R <: AsyncReader & AsyncSeekable & AsyncSized {
    composeAsync(from.clock, options, { call =>
        runToolRemaining(call,
            { => from.length(options: call.options).await() },
            { => from.position(options: call.options).await() })
    })
}

public func remainingDirect<R>(from: R, options!: IOOptions = IOOptions()): Int64
    where R <: DirectReader & DirectSeekable & DirectSized {
    composeDirect(from.clock, options, { call =>
        runToolRemaining(call,
            { => from.length(options: call.options) },
            { => from.position(options: call.options) })
    })
}
