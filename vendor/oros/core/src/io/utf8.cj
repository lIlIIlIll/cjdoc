package oros.io

import oros.bytes.{ByteBuffer, ByteView}

/* Strict UTF-8 over BufferedRead; keep at most one rune in scratch. */
public class Utf8Reader <: Resource {
    private let input: BufferedRead
    private let leaveOpen: Bool
    private var closed = false
    private var failure: Option<IOException> = None
    private let scratch = Array<Byte>(4, repeat: 0)
    private var width: Int64 = 0
    private var taken: Int64 = 0

    public init(input: BufferedRead, leaveOpen!: Bool = true) {
        this.input = input
        this.leaveOpen = leaveOpen
    }

    public func isClosed(): Bool { closed }

    /* Close is valid in every state; it does not reset Faulted. */
    public func close(): Unit {
        if (closed) { return }
        closed = true
        if (!leaveOpen) {
            /* `as` yields Option here; `as?` would nest a second one. */
            match (input as Resource) {
                case Some(resource) => resource.close()
                case None => ()
            }
        }
    }

    private func readText<T>(body: () -> T): T {
        if (closed) { throw IOException(IOErrorKind.Closed, "Text reader is closed") }
        if (let Some(error) <- failure) {
            throw IOException(IOErrorKind.Faulted, 0, causes: [error])
        }
        taken = 0
        try { body() }
        catch (error: IOException) {
            failure = Some(error)
            throw error
        }
    }

    private func take(): Option<Byte> {
        let byte = try { input.readByte() } catch (error: IOException) {
            throw IOException(error.kind, taken + error.transferred, nativeStatus: error.nativeStatus, causes: [error])
        }
        if (byte.isSome()) { taken++ }
        byte
    }

    private func readUnit(): Option<Rune> {
        let first = match (take()) {
            case Some(byte) => byte
            case None => return None
        }
        width = utf8LeadWidth(first)
        if (width == 0) {
            throw IOException(IOErrorKind.InvalidData, "Invalid UTF-8 lead byte", transferred: taken)
        }
        scratch[0] = first
        for (index in 1..width) {
            let next = match (take()) {
                case Some(byte) => byte
                case None => throw IOException(IOErrorKind.InvalidData, "Truncated UTF-8 sequence", transferred: taken)
            }
            if (!isValidContinuation(first, index, next)) {
                throw IOException(IOErrorKind.InvalidData, "Invalid UTF-8 continuation", transferred: taken)
            }
            scratch[index] = next
        }
        let code: UInt32 = match (width) {
            case 1 => UInt32(first)
            case 2 => (UInt32(first & 0x1f) << 6) | UInt32(scratch[1] & 0x3f)
            case 3 => (UInt32(first & 0x0f) << 12) | (UInt32(scratch[1] & 0x3f) << 6) | UInt32(scratch[2] & 0x3f)
            case _ => (UInt32(first & 0x07) << 18) | (UInt32(scratch[1] & 0x3f) << 12) |
                (UInt32(scratch[2] & 0x3f) << 6) | UInt32(scratch[3] & 0x3f)
        }
        Some(Rune(code))
    }

    private func skipOptionalLineFeed(): Unit {
        try {
            let following = input.peek()
            if (following.size > 0 && following[0] == 0x0a) {
                input.consume(1)
                taken++
            }
        } catch (error: IOException) {
            throw IOException(error.kind, taken, nativeStatus: error.nativeStatus, causes: [error])
        }
    }

    public func readRune(): Option<Rune> { readText({ => readUnit() }) }

    /* LF, CRLF and a lone CR all end one line; the terminator is removed once. */
    public func readLine(maxBytes!: Int64): Option<String> {
        requireTextLimit(maxBytes)
        readText({ => lineBody(maxBytes) })
    }

    private func lineBody(maxBytes: Int64): Option<String> {
        let out = ByteBuffer()
        while (true) {
            let rune = match (readUnit()) {
                case Some(value) => value
                case None => return if (out.length != 0) { Some(textOf(out)) } else { None }
            }
            if (rune == Rune(0x0a)) { return Some(textOf(out)) }
            if (rune == Rune(0x0d)) {
                skipOptionalLineFeed()
                return Some(textOf(out))
            }
            appendWithin(out, maxBytes, "Line exceeds the requested limit")
        }
        None
    }

    public func readUntil(delimiter: Rune, maxBytes!: Int64, includeDelimiter!: Bool = true): Option<String> {
        requireTextLimit(maxBytes)
        readText({ => untilBody(delimiter, maxBytes, includeDelimiter) })
    }

    private func untilBody(delimiter: Rune, maxBytes: Int64, includeDelimiter: Bool): Option<String> {
        let out = ByteBuffer()
        while (true) {
            let rune = match (readUnit()) {
                case Some(value) => value
                case None => return if (out.length != 0) { Some(textOf(out)) } else { None }
            }
            if (rune != delimiter || includeDelimiter) {
                appendWithin(out, maxBytes, "Delimited text exceeds the requested limit")
            }
            if (rune == delimiter) { return Some(textOf(out)) }
        }
        None
    }

    /* Invalid data is reported before the limit, so corruption is not masked. */
    public func readToEnd(maxBytes!: Int64): String {
        requireTextLimit(maxBytes)
        readText({ => endBody(maxBytes) })
    }

    private func endBody(maxBytes: Int64): String {
        let out = ByteBuffer()
        while (readUnit().isSome()) {
            appendWithin(out, maxBytes, "Text exceeds the requested limit")
        }
        textOf(out)
    }

    private func appendWithin(out: ByteBuffer, maxBytes: Int64, message: String): Unit {
        if (width > maxBytes - out.length) {
            throw IOException(IOErrorKind.LimitExceeded, message, transferred: taken)
        }
        out.append(ByteView(scratch).slice(0, width))
    }

    public func runes(): Iterator<Rune> { RuneIterator(this) }

    public func lines(maxBytes!: Int64): Iterator<String> {
        requireTextLimit(maxBytes)
        LineIterator(this, maxBytes)
    }

    private func textOf(bytes: ByteBuffer): String { String.fromUtf8(bytes.takeArray()) }
}

class RuneIterator <: Iterator<Rune> {
    private let reader: Utf8Reader
    private var finished = false

    init(reader: Utf8Reader) { this.reader = reader }

    public func next(): Option<Rune> {
        if (finished) { return None }
        match (reader.readRune()) {
            case Some(rune) => Some(rune)
            case None => finished = true; None
        }
    }
}

class LineIterator <: Iterator<String> {
    private let owner: Utf8Reader
    private let maxBytes: Int64
    private var finished = false

    init(owner: Utf8Reader, maxBytes: Int64) {
        this.owner = owner
        this.maxBytes = maxBytes
    }

    public func next(): Option<String> {
        if (finished) { return None }
        match (owner.readLine(maxBytes: maxBytes)) {
            case Some(text) => Some(text)
            case None => finished = true; None
        }
    }
}
