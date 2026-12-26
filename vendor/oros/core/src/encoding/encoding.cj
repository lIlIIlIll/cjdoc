package oros.encoding

import oros.text.{asciiHexValue, asciiUpper}
import oros.bytes.{ByteView, ByteBuffer}
import std.collection.ArrayList

/*
 * Encodings are pure byte transforms. Nothing here reads a stream implicitly:
 * a caller passes an exact view and gets an exact array, so a size cap or a
 * cancellation decision stays with the caller.
 */

/* Raised for malformed input; `position` is the byte offset of the problem. */
public class EncodingError <: Exception {
    public let position: Int64

    public init(message: String, position: Int64) {
        super("${message} at ${position}")
        this.position = position
    }
}

func hexDigit(value: Byte): Byte {
    if (value < 10) { return value + 0x30 }
    value - 10 + 0x61
}

/* Lowercase hex, two digits per byte. */
public func hexEncode(source: ByteView): String {
    let out = Array<Byte>(source.size * 2, repeat: 0)
    for (i in 0..source.size) {
        let byte = source[i]
        out[i * 2] = hexDigit(byte >> 4)
        out[i * 2 + 1] = hexDigit(byte & 0x0F)
    }
    String.fromUtf8(out)
}

/* Accepts either case. An odd length is an error, not implicit zero padding. */
public func hexDecode(text: String): Array<Byte> {
    if (text.size % 2 != 0) { throw EncodingError("odd hex length", text.size - 1) }
    let out = Array<Byte>(text.size / 2, repeat: 0)
    var index: Int64 = 0
    while (index < text.size) {
        let high = asciiHexValue(text[index]) ?? -1
        if (high < 0) { throw EncodingError("invalid hex digit", index) }
        let low = asciiHexValue(text[index + 1]) ?? -1
        if (low < 0) { throw EncodingError("invalid hex digit", index + 1) }
        out[index / 2] = UInt8((high << 4) | low)
        index += 2
    }
    out
}

/*
 * RFC 4648 alphabet index <-> byte, by arithmetic rather than a table: the
 * ranges are contiguous, so no global state is needed at all.
 */
func alphabetByte(value: Byte): Byte {
    let index = Int64(value)
    if (index < 26) { return UInt8(0x41 + index) }
    if (index < 52) { return UInt8(0x61 + index - 26) }
    if (index < 62) { return UInt8(0x30 + index - 52) }
    if (index == 62) { return 0x2B }
    0x2F
}

func alphabetValue(byte: Byte): Int64 {
    if (byte >= 0x41 && byte <= 0x5A) { return Int64(byte - 0x41) }
    if (byte >= 0x61 && byte <= 0x7A) { return Int64(byte - 0x61) + 26 }
    if (byte >= 0x30 && byte <= 0x39) { return Int64(byte - 0x30) + 52 }
    if (byte == 0x2B) { return 62 }
    if (byte == 0x2F) { return 63 }
    -1
}

// The last significant sextet has four unused bits for two pads and two for one.
func canonicalTail(sextet: Byte, padding: Int64): Bool {
    (sextet & (if (padding == 2) { 0x0Fu8 } else { 0x03u8 })) == 0
}

/// Strict RFC 4648 standard alphabet and required padding. Empty input is valid.
/// Scans the original string in place; no decoded array or error object is built.
public func isCanonicalBase64(text: String): Bool {
    if (text.isEmpty()) { return true }
    if (text.size % 4 != 0) { return false }
    var end = text.size
    if (text[end - 1] == b'=') {
        end--
        if (text[end - 1] == b'=') { end-- }
    }
    for (i in 0..(end - 1)) {
        if (alphabetValue(text[i]) < 0) { return false }
    }
    let last = alphabetValue(text[end - 1])
    last >= 0 && (end == text.size || canonicalTail(UInt8(last), text.size - end))
}

/* Pads with `=` to a multiple of four, as RFC 4648 requires. */
public func base64Encode(source: ByteView): String {
    let out = ArrayList<Byte>()
    var index: Int64 = 0
    while (index + 3 <= source.size) {
        let a = source[index]
        let b = source[index + 1]
        let c = source[index + 2]
        out.add(alphabetByte((a >> 2) & 0x3F))
        out.add(alphabetByte(((a & 0x03) << 4) | ((b >> 4) & 0x0F)))
        out.add(alphabetByte(((b & 0x0F) << 2) | ((c >> 6) & 0x03)))
        out.add(alphabetByte(c & 0x3F))
        index += 3
    }
    let remaining = source.size - index
    if (remaining == 1) {
        let a = source[index]
        out.add(alphabetByte((a >> 2) & 0x3F))
        out.add(alphabetByte((a & 0x03) << 4))
        out.add(0x3D)
        out.add(0x3D)
    } else if (remaining == 2) {
        let a = source[index]
        let b = source[index + 1]
        out.add(alphabetByte((a >> 2) & 0x3F))
        out.add(alphabetByte(((a & 0x03) << 4) | ((b >> 4) & 0x0F)))
        out.add(alphabetByte((b & 0x0F) << 2))
        out.add(0x3D)
    }
    String.fromUtf8(out.toArray())
}

/*
 * Strict decoding: length must be a multiple of four, padding may appear only
 * at the end, and non-canonical trailing bits are rejected. Lenient decoding
 * would let two distinct strings decode to the same bytes.
 */
public func base64Decode(text: String): Array<Byte> {
    if (text.size % 4 != 0) { throw EncodingError("base64 length not a multiple of four", text.size) }
    let out = ArrayList<Byte>()
    var index: Int64 = 0
    while (index < text.size) {
        let last = index + 4 >= text.size
        let a = readBase64(text, index)
        let b = readBase64(text, index + 1)
        let cIsPad = text[index + 2] == 0x3D
        let dIsPad = text[index + 3] == 0x3D
        if (cIsPad && !dIsPad) { throw EncodingError("padding must be trailing", index + 2) }
        if ((cIsPad || dIsPad) && !last) {
            throw EncodingError("padding before the end", if (cIsPad) { index + 2 } else { index + 3 })
        }
        if (cIsPad && !canonicalTail(b, 2)) { throw EncodingError("non-canonical trailing bits", index + 1) }
        let c = if (cIsPad) { 0u8 } else { readBase64(text, index + 2) }
        let d = if (dIsPad) { 0u8 } else { readBase64(text, index + 3) }
        if (dIsPad && !canonicalTail(c, 1)) { throw EncodingError("non-canonical trailing bits", index + 2) }
        out.add((a << 2) | ((b >> 4) & 0x03))
        if (!cIsPad) { out.add(((b & 0x0F) << 4) | ((c >> 2) & 0x0F)) }
        if (!dIsPad) { out.add(((c & 0x03) << 6) | d) }
        index += 4
    }
    out.toArray()
}

/* Decodes one non-padding character to its six-bit value. */
func readBase64(text: String, index: Int64): Byte {
    let byte = text[index]
    if (byte == 0x3D) { throw EncodingError("unexpected padding", index) }
    let value = alphabetValue(byte)
    if (value < 0) { throw EncodingError("invalid base64 character", index) }
    UInt8(value)
}

/* ---- URL / form encoding ---- */

func isUnreserved(byte: Byte): Bool {
    if (byte >= 0x30 && byte <= 0x39) { return true }
    if (byte >= 0x41 && byte <= 0x5A) { return true }
    if (byte >= 0x61 && byte <= 0x7A) { return true }
    byte == 0x2D || byte == 0x2E || byte == 0x5F || byte == 0x7E
}

/* Percent-encodes everything outside the unreserved set, uppercase hex. */
public func percentEncode(source: ByteView): String {
    let out = ArrayList<Byte>()
    for (i in 0..source.size) {
        let byte = source[i]
        if (isUnreserved(byte)) {
            out.add(byte)
        } else {
            out.add(0x25)
            out.add(asciiUpper(hexDigit(byte >> 4)))
            out.add(asciiUpper(hexDigit(byte & 0x0F)))
        }
    }
    String.fromUtf8(out.toArray())
}

/* Accepts `%XX` in either case; a bare or truncated `%` is an error. */
public func percentDecode(text: String): Array<Byte> {
    let out = ArrayList<Byte>()
    var index: Int64 = 0
    while (index < text.size) {
        let byte = text[index]
        if (byte != 0x25) {
            out.add(byte)
            index++
            continue
        }
        if (index + 2 >= text.size) { throw EncodingError("truncated percent escape", index) }
        let high = asciiHexValue(text[index + 1]) ?? -1
        if (high < 0) { throw EncodingError("invalid percent escape", index + 1) }
        let low = asciiHexValue(text[index + 2]) ?? -1
        if (low < 0) { throw EncodingError("invalid percent escape", index + 2) }
        out.add(UInt8((high << 4) | low))
        index += 3
    }
    out.toArray()
}

/*
 * Form encoding: space becomes `+`, everything else follows percent rules.
 * Kept separate from `percentEncode` because the two are not interchangeable.
 */
public func formEncode(source: ByteView): String {
    let out = ArrayList<Byte>()
    for (i in 0..source.size) {
        let byte = source[i]
        if (byte == 0x20) {
            out.add(0x2B)
        } else if (isUnreserved(byte)) {
            out.add(byte)
        } else {
            out.add(0x25)
            out.add(asciiUpper(hexDigit(byte >> 4)))
            out.add(asciiUpper(hexDigit(byte & 0x0F)))
        }
    }
    String.fromUtf8(out.toArray())
}

public func formDecode(text: String): Array<Byte> {
    let replaced = ArrayList<Byte>()
    for (i in 0..text.size) {
        replaced.add(if (text[i] == 0x2B) { 0x20u8 } else { text[i] })
    }
    percentDecode(String.fromUtf8(replaced.toArray()))
}

/* Appends an encoded buffer without an intermediate String copy. */
public func hexEncodeTo(source: ByteView, buffer: ByteBuffer): Unit {
    if (source.size == 0) { return }
    if (source.size > Int64.Max / 2) { throw IllegalArgumentException("hex output too large") }
    /*
     * Read the complete source before appending: it may be a view into this
     * buffer, and append can compact the destination in place.
     */
    let encoded = Array<Byte>(source.size * 2, repeat: 0)
    for (i in 0..source.size) {
        let byte = source[i]
        encoded[i * 2] = hexDigit(byte >> 4)
        encoded[i * 2 + 1] = hexDigit(byte & 0x0F)
    }
    buffer.append(ByteView(encoded))
}
