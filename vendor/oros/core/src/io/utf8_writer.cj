package oros.io

import oros.bytes.ByteView

/*
 * Writes text to any `Writer` as UTF-8. It keeps no byte buffer of its own: the
 * string's existing UTF-8 representation goes to `writeAll`, and a single Rune
 * uses at most four bytes of per-instance scratch space.
 *
 * I/O failures fault the instance; `flush` still runs so accepted bytes are not
 * abandoned. Closing is valid in every state.
 */
public class Utf8Writer <: Flusher & Resource {
    private let output: Writer
    private let lowerFlusher: Option<Flusher>
    private let lowerResource: Option<Resource>

    private let leaveOpen: Bool
    private let scratch = Array<Byte>(4, repeat: 0)
    private var closed = false
    private var faulted = false

    public init(output: Writer, leaveOpen!: Bool = true) {
        this.output = output
        /* `as` yields Option; `as?` would nest a second Option. */
        this.lowerFlusher = match (output as Flusher) {
            case Some(lower) => Some(lower)
            case None => None
        }
        this.lowerResource = match (output as Resource) {
            case Some(lower) => Some(lower)
            case None => None
        }
        this.leaveOpen = leaveOpen
    }

    public func isClosed(): Bool { closed }

    public func close(): Unit {
        if (closed) { return }
        var flushFailure: Option<IOException> = None
        var releaseFailure: Option<IOException> = None
        var programFailure: Option<Exception> = None
        var fatalFailure: Option<Error> = None

        try { flush() }
        catch (error: IOException) { flushFailure = Some(error) }
        catch (error: Exception) { programFailure = Some(error) }
        catch (error: Error) { fatalFailure = Some(error) }

        closed = true
        if (!leaveOpen) {
            if (let Some(resource) <- lowerResource) {
                try { resource.close() }
                catch (error: IOException) { releaseFailure = Some(error) }
                catch (error: Exception) {
                    if (programFailure.isNone() && fatalFailure.isNone()) { programFailure = Some(error) }
                }
                catch (error: Error) {
                    if (programFailure.isNone() && fatalFailure.isNone()) { fatalFailure = Some(error) }
                }
            }
        }

        if (let Some(error) <- programFailure) { throw error }
        if (let Some(error) <- fatalFailure) { throw error }
        if (let Some(error) <- flushFailure) {
            if (let Some(release) <- releaseFailure) {
                throw IOException(error.kind, 0, nativeStatus: error.nativeStatus, causes: [error, release])
            }
            throw IOException(error.kind, 0, nativeStatus: error.nativeStatus, causes: [error])
        }
        if (let Some(error) <- releaseFailure) {
            throw IOException(error.kind, 0, nativeStatus: error.nativeStatus, causes: [error])
        }
    }

    /* Valid while faulted: accepted bytes still belong to the lower layer. */
    public func flush(): Unit {
        if (closed) { throw IOException(IOErrorKind.Closed, "Text writer is closed") }
        if (let Some(lower) <- lowerFlusher) {
            try { lower.flush() } catch (error: IOException) {
                faulted = true
                throw IOException(error.kind, 0, nativeStatus: error.nativeStatus, causes: [error])
            }
        }
    }

    public func write(text: String): Unit { writeBytes(ByteView(text)) }

    public func writeRune(value: Rune): Unit {
        let size = encodeRuneInto(value, scratch)
        writeBytes(ByteView(scratch).slice(0, size))
    }

    public func writeLine(text: String): Unit {
        let body = ByteView(text)
        writeBytes(body)
        try { writeBytes(ByteView("\n")) } catch (error: IOException) {
            if (body.size == 0) { throw error }
            throw IOException(error.kind, body.size + error.transferred,
                nativeStatus: error.nativeStatus, causes: [error])
        }
    }

    /*
     * Whole-text write. On failure the error keeps the bytes this call already
     * accepted; the body-then-LF case in `writeLine` relies on the same counting.
     */
    private func writeBytes(bytes: ByteView): Unit {
        if (closed) { throw IOException(IOErrorKind.Closed, "Text writer is closed") }
        if (faulted) { throw IOException(IOErrorKind.Faulted, "Text writer already failed") }
        try {
            writeAll(bytes, to: output)
        } catch (e: IOException) {
            faulted = true
            throw e
        }
    }
}
