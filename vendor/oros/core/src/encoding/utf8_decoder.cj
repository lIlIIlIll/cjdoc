package oros.encoding

import oros.bytes.ByteView
import oros.text.{Utf8Step, scanUtf8}

/// Serial decoder for one push stream. Invalid input replaces one byte at a
/// time, unlike a strict text reader. No input storage survives the call.
public class Utf8ReplacementDecoder {
    private let tail = Array<Byte>(4, repeat: 0)
    private var held: Int64 = 0

    public init() {}

    /// Empty chunks do not end a segment. Output exceeding the SDK string limit
    /// throws IllegalArgumentException without committing any new tail bytes.
    public func feed(chunk: ByteView): String {
        let length = chunk.size
        if (length == 0) { return "" }
        // Keep the default small builder for fragments; cap eager allocation for large streams.
        let output = if (length <= 16) { StringBuilder() } else { StringBuilder(min(length, 4096) + held) }
        var size: Int64 = 0
        var offset: Int64 = 0
        if (held > 0) {
            // Only append beyond the committed prefix until output succeeds.
            let added = min(4 - held, length)
            chunk.slice(0, added).copyTo(tail, destinationOffset: held)
            match (scanUtf8(ByteView(tail).slice(0, held + added))) {
                case Utf8Step.NeedMore =>
                    held += added
                    return ""
                case Utf8Step.Invalid(_) =>
                    // Every held byte after the lead is a lone continuation.
                    for (_ in 0..held) { output.append(r'\u{fffd}') }
                    size = held * 3
                case Utf8Step.Scalar(value, width) =>
                    output.append(value)
                    size = width
                    offset = width - held
            }
        }
        while (offset < length) {
            let lead = chunk[offset]
            if (lead < 0x80) {
                size = checkedOutputSize(size, 1)
                output.append(Rune(UInt32(lead)))
                offset++
                continue
            }
            match (scanUtf8(chunk, from: offset)) {
                case Utf8Step.NeedMore => break
                case Utf8Step.Invalid(_) =>
                    size = checkedOutputSize(size, 3)
                    output.append(r'\u{fffd}')
                    offset++
                case Utf8Step.Scalar(value, width) =>
                    size = checkedOutputSize(size, width)
                    output.append(value)
                    offset += width
            }
        }
        let result = output.toString()
        held = length - offset
        if (held > 0) { chunk.slice(offset, held).copyTo(tail) }
        result
    }

    /// Replaces a final incomplete prefix once, then starts a fresh segment.
    public func finish(): String {
        if (held == 0) { return "" }
        held = 0
        "\u{fffd}"
    }
}

func checkedOutputSize(size: Int64, width: Int64): Int64 {
    if (size > Int64(UInt32.Max) - width) { throw IllegalArgumentException("Decoded UTF-8 exceeds String capacity") }
    size + width
}
