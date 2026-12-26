package oros.text

import oros.bytes.ByteView
import oros.text.utf8.{utf8LeadShape, Utf8ContinuationLower, Utf8ContinuationUpper}

/// A scalar and byte width, a possible prefix, or the width required by the lead
/// (one for an invalid lead). Invalid does not prescribe a recovery distance.
public enum Utf8Step {
    | Scalar(Rune, Int64)
    | NeedMore
    | Invalid(Int64)
}

/// Inspects at most four borrowed bytes without consuming them. An empty tail
/// needs more bytes; offsets outside 0..=source.size throw IndexOutOfBoundsException.
public func scanUtf8(source: ByteView, from!: Int64 = 0): Utf8Step {
    let end = source.size
    if (from < 0 || from > end) { throw IndexOutOfBoundsException() }
    if (from == end) { return Utf8Step.NeedMore }
    let lead = source[from]
    if (lead < 0x80) { return Utf8Step.Scalar(Rune(UInt32(lead)), 1) }
    let shape = utf8LeadShape(lead)
    if (shape.width == 0) { return Utf8Step.Invalid(1) }
    var code = UInt32(lead) & (0x7fu32 >> shape.width)
    for (i in 1..shape.width) {
        if (i >= end - from) { return Utf8Step.NeedMore }
        let byte = source[from + i]
        let low = if (i == 1) { shape.lower } else { Utf8ContinuationLower }
        let high = if (i == 1) { shape.upper } else { Utf8ContinuationUpper }
        if (byte < low || byte > high) { return Utf8Step.Invalid(shape.width) }
        code = (code << 6) | UInt32(byte & 0x3f)
    }
    Utf8Step.Scalar(Rune(code), shape.width)
}
