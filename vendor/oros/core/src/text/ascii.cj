package oros.text

/* ASCII operates on wire bytes, not Unicode case mappings. */
public func asciiLower(value: Byte): Byte {
    if (value >= b'A' && value <= b'Z') { value + 32u8 } else { value }
}

// Canonical components must retain their original storage on a no-op.
protected func asciiLower(text: String): String {
    for (index in 0..text.size) {
        if (asciiLower(text[index]) != text[index]) { return text.toAsciiLower() }
    }
    text
}

public func asciiUpper(value: Byte): Byte {
    if (value >= b'a' && value <= b'z') { value - 32u8 } else { value }
}

public func isAsciiDigit(value: Byte): Bool { value >= b'0' && value <= b'9' }

public func isAsciiLetter(value: Byte): Bool {
    (value >= b'a' && value <= b'z') || (value >= b'A' && value <= b'Z')
}

public func isAsciiAlphanumeric(value: Byte): Bool { isAsciiDigit(value) || isAsciiLetter(value) }

/// The value of one ASCII hexadecimal digit in either case, or None for every other byte.
public func asciiHexValue(value: Byte): Option<Int64> {
    if (isAsciiDigit(value)) { return Some(Int64(value - b'0')) }
    let lower = asciiLower(value)
    if (lower >= b'a' && lower <= b'f') { Some(Int64(lower - b'a') + 10) } else { None }
}

/// Compare equal-length UTF-8 byte sequences, folding only ASCII letters.
public func asciiCaseEquals(left: String, right: String): Bool {
    left.size == right.size && matchesAsciiAt(left, 0, right)
}

/// Compare [start, end) without slicing. Offsets count bytes, not code points.
public func asciiCaseEquals(text: String, start: Int64, end: Int64, literal: String): Bool {
    if (start < 0 || end < start || end > text.size) {
        throw IndexOutOfBoundsException("ASCII comparison range outside text")
    }
    end - start == literal.size && matchesAsciiAt(text, start, literal)
}

public func asciiCasePrefix(text: String, prefix: String): Bool {
    prefix.size <= text.size && matchesAsciiAt(text, 0, prefix)
}

private func matchesAsciiAt(text: String, start: Int64, literal: String): Bool {
    for (index in 0..literal.size) {
        let a = text[start + index]
        let b = literal[index]
        if (a != b && asciiLower(a) != asciiLower(b)) { return false }
    }
    true
}
