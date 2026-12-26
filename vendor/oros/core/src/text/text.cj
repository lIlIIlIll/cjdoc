package oros.text

import oros.bytes.{ByteBuffer, ByteView}
import oros.text.utf8.utf8LeadShape

/*
 * Pure operations on std String. Nothing here owns a stream, a buffer or a
 * close state; parsers and stream wrappers live in their own packages.
 *
 * All slicing is by Rune (code point), never by byte, so a caller cannot cut a
 * UTF-8 sequence in half. A String is always valid UTF-8 in this SDK.
 */

/* Number of code points, which differs from `text.size` for non-ASCII text. */
public func runeCount(text: String): Int64 {
    var count: Int64 = 0
    for (_ in text.runes()) { count++ }
    count
}

/* True when every code point is below U+0080. */
public func isAscii(text: String): Bool {
    for (i in 0..text.size) {
        if (text[i] >= 0x80) { return false }
    }
    true
}

/* Byte width of the UTF-8 sequence starting at `offset`; 0 when invalid. */
private func runeWidth(text: String, offset: Int64): Int64 {
    if (offset < 0 || offset >= text.size) { return 0 }
    utf8LeadShape(text[offset]).width
}

/*
 * Substring by code-point range. `start` is a Rune index, not a byte offset.
 * `count < 0` means "to the end". Fails without side effects when the range is
 * outside the string.
 */
public func sliceRunes(text: String, start: Int64, count!: Int64 = -1): String {
    if (start < 0) { throw IndexOutOfBoundsException("Negative rune start") }
    var offset: Int64 = 0
    var index: Int64 = 0
    while (index < start) {
        if (offset >= text.size) { throw IndexOutOfBoundsException("Rune start past the end") }
        offset += runeWidth(text, offset)
        index++
    }
    if (count < 0) { return text[offset..] }
    if (count == 0) { return "" }
    /*
     * Count down instead of computing `start + count`: that sum can overflow for
     * an extreme count, which must surface as a range error, not an arithmetic
     * exception.
     */
    var remaining = count
    var stop = offset
    while (remaining > 0) {
        if (stop >= text.size) { throw IndexOutOfBoundsException("Rune range past the end") }
        stop += runeWidth(text, stop)
        remaining--
    }
    text[offset..stop]
}

/* Byte offset of a Rune index; `text.size` for the end, error when past it. */
public func byteOffsetOfRune(text: String, index: Int64): Int64 {
    if (index < 0) { throw IndexOutOfBoundsException("Negative rune index") }
    var offset: Int64 = 0
    var current: Int64 = 0
    while (current < index) {
        if (offset >= text.size) { throw IndexOutOfBoundsException("Rune index past the end") }
        offset += runeWidth(text, offset)
        current++
    }
    offset
}

/*
 * Escapes backslash, tab, carriage return and newline so the result fits one
 * line. Non-ASCII bytes pass through unchanged because no UTF-8 continuation
 * byte can equal an escaped ASCII byte.
 */
public func escapeAscii(text: String): String {
    let out = ByteBuffer()
    for (i in 0..text.size) {
        let byte = text[i]
        if (byte == 0x5c) {
            out.append(0x5c)
            out.append(0x5c)
        } else if (byte == 0x09) {
            out.append(0x5c)
            out.append(0x74)
        } else if (byte == 0x0d) {
            out.append(0x5c)
            out.append(0x72)
        } else if (byte == 0x0a) {
            out.append(0x5c)
            out.append(0x6e)
        } else {
            out.append(byte)
        }
    }
    String.fromUtf8(out.toArray())
}

/*
 * Reverses `escapeAscii`. An unknown escape is malformed input, not a literal
 * backslash, so callers can distinguish corrupted text from valid content.
 */
public func unescapeAscii(text: String): String {
    let out = ByteBuffer()
    var i: Int64 = 0
    while (i < text.size) {
        let byte = text[i]
        if (byte != 0x5c) {
            out.append(byte)
            i++
            continue
        }
        i++
        if (i >= text.size) { throw IllegalArgumentException("Dangling escape at end of input") }
        match (text[i]) {
            case 0x5c => out.append(0x5c)
            case 0x74 => out.append(0x09)
            case 0x72 => out.append(0x0d)
            case 0x6e => out.append(0x0a)
            case _ => throw IllegalArgumentException("Unknown escape sequence")
        }
        i++
    }
    String.fromUtf8(out.toArray())
}

/* ASCII whitespace that `String.trimAscii()` removes at the boundaries. */
private func isAsciiSpace(byte: Byte): Bool {
    byte == 0x20 || byte == 0x09 || byte == 0x0a || byte == 0x0d || byte == 0x0b || byte == 0x0c
}

/* True when `text` has no leading or trailing ASCII whitespace to trim. */
public func isTrimmed(text: String): Bool {
    if (text.isEmpty()) { return true }
    !isAsciiSpace(text[0]) && !isAsciiSpace(text[text.size - 1])
}
