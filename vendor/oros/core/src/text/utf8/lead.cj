/*
 * The single UTF-8 lead-byte rule shared inside the Oros module.
 *
 * Both the WHATWG Server-Sent Events replacement decoder and the RFC 6455 text
 * validator need the same three facts about a non-ASCII lead byte: how many
 * bytes the sequence occupies, and which range its first continuation byte may
 * occupy. The range is what excludes overlong forms, the surrogate block and
 * values above U+10FFFF; every later continuation is plain 0x80..0xBF.
 *
 * The module-private package keeps that table from becoming public API. What
 * differs between the consumers is not the rule but what they do with a
 * rejection: the SSE decoder replaces the whole accepted prefix with U+FFFD and
 * reprocesses the offending byte, while the WebSocket validator fails the
 * message. Those policies stay in `oros.http.sse` and `oros.http`, so this file
 * contains no state machine and no replacement text.
 *
 * `oros.io` keeps its own copy: the frozen package graph makes `oros.text` a
 * sibling of `oros.io` rather than a dependency, and the I/O text layer's lead
 * width rule is already shared by its sync and async readers.
 */

protected package oros.text.utf8

/* First byte every continuation after the first one may carry. */
public let Utf8ContinuationLower: Byte = 0x80u8

/* Last byte every continuation after the first one may carry. */
public let Utf8ContinuationUpper: Byte = 0xbfu8

/*
 * Exact shape of one lead byte. `width` is 1 for ASCII, 0 when the byte cannot
 * start a sequence, and 2..4 otherwise. `lower`/`upper` are meaningful only when
 * `width` is at least 2 and describe the first continuation byte alone.
 */
public struct Utf8LeadShape {
    public let width: Int64
    public let lower: Byte
    public let upper: Byte

    public init(width: Int64, lower: Byte, upper: Byte) {
        this.width = width
        this.lower = lower
        this.upper = upper
    }
}

/*
 * Classifies a lead byte without allocating. An ASCII byte reports width 1, and
 * the continuation bounds then carry no meaning.
 */
public func utf8LeadShape(lead: Byte): Utf8LeadShape {
    if (lead <= 0x7fu8) { return Utf8LeadShape(1, Utf8ContinuationLower, Utf8ContinuationUpper) }
    if (lead >= 0xc2u8 && lead <= 0xdfu8) {
        return Utf8LeadShape(2, Utf8ContinuationLower, Utf8ContinuationUpper)
    }
    if (lead >= 0xe0u8 && lead <= 0xefu8) {
        /* 0xE0 must be followed by 0xA0..0xBF to forbid an overlong form. */
        let lower = if (lead == 0xe0u8) { 0xa0u8 } else { Utf8ContinuationLower }
        /* 0xED must be followed by 0x80..0x9F to forbid a surrogate. */
        let upper = if (lead == 0xedu8) { 0x9fu8 } else { Utf8ContinuationUpper }
        return Utf8LeadShape(3, lower, upper)
    }
    if (lead >= 0xf0u8 && lead <= 0xf4u8) {
        /* 0xF0 must be followed by 0x90..0xBF to forbid an overlong form. */
        let lower = if (lead == 0xf0u8) { 0x90u8 } else { Utf8ContinuationLower }
        /* 0xF4 must be followed by 0x80..0x8F to forbid above U+10FFFF. */
        let upper = if (lead == 0xf4u8) { 0x8fu8 } else { Utf8ContinuationUpper }
        return Utf8LeadShape(4, lower, upper)
    }
    /* 0x80..0xC1 and 0xF5..0xFF can never begin a sequence. */
    Utf8LeadShape(0, Utf8ContinuationLower, Utf8ContinuationUpper)
}
