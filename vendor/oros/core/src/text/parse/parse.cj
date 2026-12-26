package oros.text.parse

/*
 * Parsing returns the value plus the offset just past what it consumed. A
 * caller can therefore compose parsers and still report an exact location;
 * nothing here consumes trailing input or skips silently.
 */
public struct Parsed<T> {
    public let value: T
    public let next: Int64

    public init(value: T, next: Int64) {
        this.value = value
        this.next = next
    }
}

/* Why a token was rejected, kept separate from where. */
public enum ParseProblem {
    | Empty
    | InvalidDigit
    | Overflow
    | TrailingGarbage
    | OutOfRange
}

/*
 * Structured parse failure. `position` is a byte offset into the original
 * input, so a caller can underline the offending column without re-scanning.
 */
public class ParseError <: Exception {
    public let problem: ParseProblem
    public let position: Int64

    public init(problem: ParseProblem, position: Int64, message: String) {
        super("${message} at ${position}")
        this.problem = problem
        this.position = position
    }
}

func atEnd(text: String, index: Int64): Bool { index >= text.size }

/* One guard for every radix-taking entry point: outside 2..36 is an error. */
func requireRadix(radix: Int64, from: Int64): Unit {
    if (radix < 2 || radix > 36) {
        throw ParseError(ParseProblem.OutOfRange, from, "radix must be 2..36")
    }
}

/* One guard for every entry point: no reader may index before this check. */
func requireStart(text: String, from: Int64): Unit {
    if (from < 0 || from > text.size) {
        throw ParseError(ParseProblem.OutOfRange, from, "start offset outside input")
    }
}

/* One bounded multiply-add, shared so every integer entry reports overflow the same way. */
func accumulateDigit(value: UInt64, digit: Int64, radix: Int64, limit: UInt64,
    position: Int64, operation: String): UInt64 {
    let wide = UInt64(digit)
    let base = UInt64(radix)
    /* Overflow is decided before the multiply, so it reports, not traps. */
    if (wide > limit || value > (limit - wide) / base) {
        throw ParseError(ParseProblem.Overflow, position, "${operation} overflow")
    }
    value * base + wide
}

/* Magnitude-only digits, with no sign of its own. */
func digits(text: String, from: Int64, end: Int64, radix: Int64, operation: String,
    limit!: UInt64 = UInt64.Max): Parsed<UInt64> {
    var index = from
    var value: UInt64 = 0
    let start = index
    while (index < end) {
        let digit = digitValue(text[index])
        if (digit < 0 || digit >= radix) { break }
        value = accumulateDigit(value, digit, radix, limit, index, operation)
        index++
    }
    if (index == start) {
        if (index == end) {
            throw ParseError(ParseProblem.Empty, start, "no digits")
        }
        throw ParseError(ParseProblem.InvalidDigit, start, "invalid digit")
    }
    Parsed(value, index)
}

/* Signed conversion from an already bounded magnitude; Int64.Min is mapped directly. */
func signedMagnitude(magnitude: UInt64, negative: Bool): Int64 {
    if (!negative) { return Int64(magnitude) }
    if (magnitude == UInt64(Int64.Max) + 1) { return Int64.Min }
    -Int64(magnitude)
}

func digitValue(byte: Byte): Int64 {
    if (byte >= 0x30 && byte <= 0x39) { return Int64(byte - 0x30) }
    if (byte >= 0x61 && byte <= 0x7A) { return Int64(byte - 0x61) + 10 }
    if (byte >= 0x41 && byte <= 0x5A) { return Int64(byte - 0x41) + 10 }
    -1
}

/*
 * Unsigned integer in `radix`, with an optional `+`. Rejects an empty digit
 * run, a digit outside the radix, and overflow rather than wrapping.
 */
public func unsigned(text: String, from!: Int64 = 0, radix!: Int64 = 10): Parsed<UInt64> {
    requireRadix(radix, from)
    requireStart(text, from)
    var index = from
    if (!atEnd(text, index) && text[index] == 0x2B) { index++ }
    digits(text, index, text.size, radix, "integer")
}

/// Parse the entire nonempty byte interval [start, end) as unsigned decimal digits.
/// No sign or whitespace is accepted. ParseError positions are absolute byte offsets.
public func unsignedExact(text: String, start: Int64, end: Int64, maximum!: UInt64 = UInt64.Max): UInt64 {
    requireStart(text, start)
    if (end < start || end > text.size) {
        throw ParseError(ParseProblem.OutOfRange, end, "end offset outside input range")
    }
    let number = digits(text, start, end, 10, "integer", limit: maximum)
    if (number.next != end) {
        throw ParseError(ParseProblem.TrailingGarbage, number.next, "expected decimal digit")
    }
    number.value
}

/* Signed integer in `radix`, accepting a single leading sign. */
public func integer(text: String, from!: Int64 = 0, radix!: Int64 = 10): Parsed<Int64> {
    requireRadix(radix, from)
    requireStart(text, from)
    var index = from
    var negative = false
    if (!atEnd(text, index)) {
        if (text[index] == 0x2B) {
            index++
        } else if (text[index] == 0x2D) {
            negative = true
            index++
        }
    }
    /* Magnitude only: a second sign such as `++1` must not parse. */
    let limit = if (negative) { UInt64(Int64.Max) + 1 } else { UInt64(Int64.Max) }
    let magnitude = digits(text, index, text.size, radix, "signed integer", limit: limit)
    Parsed(signedMagnitude(magnitude.value, negative), magnitude.next)
}

/// Parse the entire nonempty interval [start, end) as a signed integer literal.
/// The literal rules match the target SDK `Int64.parse` (optional `-`, 0b/0o/0x or decimal,
/// underscore separators between same-base digits) and report absolute byte positions.
public func integerLiteral(text: String, start: Int64, end: Int64): Int64 {
    requireStart(text, start)
    if (end < start || end > text.size) {
        throw ParseError(ParseProblem.OutOfRange, end, "end offset outside input range")
    }
    var index = start
    var negative = false
    if (index < end && text[index] == 0x2D) {
        negative = true
        index++
    }
    if (index == end) { throw ParseError(ParseProblem.Empty, end, "no digits") }
    if (text[index] == 0x2B) {
        throw ParseError(ParseProblem.InvalidDigit, index, "invalid digit")
    }
    var radix: Int64 = 10
    if (text[index] == 0x30 && index + 1 < end) {
        let marker = text[index + 1]
        if (marker == 0x78 || marker == 0x58) {
            radix = 16
            index += 2
        } else if (marker == 0x62 || marker == 0x42) {
            radix = 2
            index += 2
        } else if (marker == 0x6F || marker == 0x4F) {
            radix = 8
            index += 2
        } else if (!(marker >= 0x30 && marker <= 0x39)) {
            throw ParseError(ParseProblem.InvalidDigit, index + 1, "invalid number prefix")
        }
    }
    let limit = if (negative) { UInt64(Int64.Max) + 1 } else { UInt64(Int64.Max) }
    var value: UInt64 = 0
    var digitCount: Int64 = 0
    let digitStart = index
    while (index < end) {
        let byte = text[index]
        let digit = digitValue(byte)
        if (digit >= 0 && digit < radix) {
            value = accumulateDigit(value, digit, radix, limit, index, "integer literal")
            digitCount++
            index++
        } else if (byte == 0x5F) {
            if (digitCount == 0 || index + 1 >= end) {
                throw ParseError(ParseProblem.InvalidDigit, index, "misplaced separator")
            }
            let nextDigit = digitValue(text[index + 1])
            if (nextDigit < 0 || nextDigit >= radix) {
                throw ParseError(ParseProblem.InvalidDigit, index, "misplaced separator")
            }
            index++
        } else {
            break
        }
    }
    if (digitCount == 0) {
        if (index == end) { throw ParseError(ParseProblem.Empty, end, "no digits") }
        throw ParseError(ParseProblem.InvalidDigit, digitStart, "invalid digit")
    }
    if (index != end) {
        throw ParseError(ParseProblem.TrailingGarbage, index, "trailing characters")
    }
    signedMagnitude(value, negative)
}

/*
 * Fixed-point decimal: `digits[.digits]` scaled by `scale`. `scale` must be a
 * power of ten up to 1e18, so a fraction has an exact representation; a finer
 * fraction is refused instead of being rounded. Truncation never happens.
 */
public func decimal(text: String, from!: Int64 = 0, scale!: Int64 = 100): Parsed<Int64> {
    requireStart(text, from)
    let power = powerOfTen(scale)
    if (power < 0) { throw ParseError(ParseProblem.OutOfRange, from, "scale must be 10^k") }
    var index = from
    var negative = false
    if (!atEnd(text, index)) {
        if (text[index] == 0x2B) {
            index++
        } else if (text[index] == 0x2D) {
            negative = true
            index++
        }
    }
    let whole = digits(text, index, text.size, 10, "decimal")
    var next = whole.next
    /* Bound the magnitude before scaling, so the multiply below cannot trap. */
    let limit = if (negative) { UInt64(Int64.Max) + 1 } else { UInt64(Int64.Max) }
    let scaleBits = UInt64(scale)
    if (whole.value > limit / scaleBits) {
        throw ParseError(ParseProblem.Overflow, index, "decimal overflow")
    }
    var magnitude = whole.value * scaleBits
    if (!atEnd(text, next) && text[next] == 0x2E) {
        next++
        let fractionStart = next
        let fraction = digits(text, next, text.size, 10, "fraction")
        next = fraction.next
        let digitCount = next - fractionStart
        if (digitCount > power) {
            throw ParseError(ParseProblem.OutOfRange, fractionStart, "fraction finer than the scale")
        }
        /* Exact by construction: scale is 10^power and digits <= power. */
        var factor: UInt64 = 1
        for (_ in 0..(power - digitCount)) { factor *= 10 }
        let part = fraction.value * factor
        if (part > limit - magnitude) {
            throw ParseError(ParseProblem.Overflow, fractionStart, "decimal overflow")
        }
        magnitude += part
    }
    Parsed(signedMagnitude(magnitude, negative), next)
}

/* Returns k when `scale == 10^k`, else -1. */
func powerOfTen(scale: Int64): Int64 {
    if (scale <= 0) { return -1 }
    var remaining = scale
    var power: Int64 = 0
    while (remaining > 1) {
        if (remaining % 10 != 0) { return -1 }
        remaining /= 10
        power++
    }
    power
}

/* `true`/`false` only; no case folding, so a caller cannot misread a typo. */
public func boolean(text: String, from!: Int64 = 0): Parsed<Bool> {
    requireStart(text, from)
    if (startsWithAt(text, from, "true")) { return Parsed(true, from + 4) }
    if (startsWithAt(text, from, "false")) { return Parsed(false, from + 5) }
    throw ParseError(ParseProblem.InvalidDigit, from, "expected true or false")
}

func startsWithAt(text: String, index: Int64, token: String): Bool {
    if (index < 0 || index > text.size || token.size > text.size - index) { return false }
    for (i in 0..token.size) {
        if (text[index + i] != token[i]) { return false }
    }
    true
}

/*
 * A cursor over a `String` that tracks a byte offset. `column` and `line` are
 * derived from the offset on demand, so no separate counter can drift.
 */
public class TextCursor {
    private let text: String
    private var offset: Int64 = 0

    public init(text: String) { this.text = text }

    public prop position: Int64 { get() { offset } }
    public prop remaining: Int64 { get() { text.size - offset } }
    public prop atEnd: Bool { get() { offset >= text.size } }

    /* Byte at the cursor without consuming it. */
    public func peek(): Option<Byte> {
        if (atEnd) { return None }
        Some(text[offset])
    }

    public func advance(count!: Int64 = 1): Unit {
        if (count < 0 || count > remaining) {
            throw ParseError(ParseProblem.OutOfRange, offset, "advance past input")
        }
        offset += count
    }

    /* Consumes exactly `token` or throws with the offset of the mismatch. */
    public func expect(token: String): Unit {
        var mismatch = offset
        var matched = true
        var checked: Int64 = 0
        while (checked < token.size && checked < remaining) {
            if (text[offset + checked] != token[checked]) {
                mismatch = offset + checked
                matched = false
                break
            }
            checked++
        }
        if (matched && checked < token.size) {
            mismatch = text.size
            matched = false
        }
        if (!matched) {
            throw ParseError(ParseProblem.InvalidDigit, mismatch, "expected ${token}")
        }
        offset += token.size
    }

    /* Scans bytes but returns a String, so both ends must be rune boundaries.
     * A bad boundary or predicate failure leaves the cursor unchanged. */
    public func takeWhile(predicate: (Byte) -> Bool): String {
        let start = offset
        requireRuneBoundary(start)
        var stop = start
        while (stop < text.size && predicate(text[stop])) { stop++ }
        requireRuneBoundary(stop)
        let selected = text[start..stop]
        offset = stop
        selected
    }

    private func requireRuneBoundary(index: Int64): Unit {
        if (index < text.size && (text[index] & 0xC0) == 0x80) {
            throw ParseError(ParseProblem.OutOfRange, index, "position splits a UTF-8 code point")
        }
    }

    public func skipWhile(predicate: (Byte) -> Bool): Unit {
        while (!atEnd && predicate(text[offset])) { offset++ }
    }

    /* 1-based line and column for diagnostics; counts LF only. */
    public func lineColumn(at: Int64): (Int64, Int64) {
        if (at < 0 || at > text.size) {
            throw ParseError(ParseProblem.OutOfRange, at, "position outside input")
        }
        var line: Int64 = 1
        var column: Int64 = 1
        for (i in 0..at) {
            if (text[i] == 0x0A) {
                line++
                column = 1
            } else {
                column++
            }
        }
        (line, column)
    }
}
