package oros.binary

import oros.bytes.ByteView
import std.collection.ArrayList

/*
 * Byte order for fixed-width values. The type is explicit on every read and
 * write: a default would silently disagree with a peer that chose the other.
 */
public enum Endian {
    | Big
    | Little
}

/* Thrown when a fixed-width read or write would leave the view's bounds. */
public class BinaryRangeError <: Exception {
    public init(message: String) { super(message) }
}

func check(offset: Int64, size: Int64, width: Int64, operation: String): Unit {
    /*
     * Compared against the remaining span, never `offset + width`: that sum
     * can overflow at Int64.Max and leak an arithmetic exception instead of
     * the structured range error.
     */
    if (offset < 0 || width < 0 || offset > size || width > size - offset) {
        throw BinaryRangeError("${operation} needs ${width} bytes at ${offset} of ${size}")
    }
}

/* ---- fixed-width big-endian encoders ---- */

public func putU16BE(destination: Array<Byte>, offset: Int64, value: UInt16): Unit {
    check(offset, destination.size, 2, "u16")
    destination[offset] = UInt8((value >> 8) & 0xFF)
    destination[offset + 1] = UInt8(value & 0xFF)
}

public func putU32BE(destination: Array<Byte>, offset: Int64, value: UInt32): Unit {
    check(offset, destination.size, 4, "u32")
    destination[offset] = UInt8(value >> 24)
    destination[offset + 1] = UInt8((value >> 16) & 0xff)
    destination[offset + 2] = UInt8((value >> 8) & 0xff)
    destination[offset + 3] = UInt8(value & 0xff)
}

public func putU64BE(destination: Array<Byte>, offset: Int64, value: UInt64): Unit {
    check(offset, destination.size, 8, "u64")
    var index = offset
    var shift = 56
    while (shift >= 0) {
        destination[index] = UInt8((value >> UInt64(shift)) & 0xFF)
        index++
        shift -= 8
    }
}

public func getU16BE(source: ByteView, offset: Int64): UInt16 {
    check(offset, source.size, 2, "u16")
    u16BE(source[offset], source[offset + 1])
}

public func getU32BE(source: ByteView, offset: Int64): UInt32 {
    check(offset, source.size, 4, "u32")
    u32BE(source[offset], source[offset + 1], source[offset + 2], source[offset + 3])
}

public func getU64BE(source: ByteView, offset: Int64): UInt64 {
    check(offset, source.size, 8, "u64")
    var result: UInt64 = 0
    for (i in 0..8) {
        result = (result << 8) | UInt64(source[offset + i])
    }
    result
}

/* ---- fixed-width little-endian encoders ---- */

public func putU16LE(destination: Array<Byte>, offset: Int64, value: UInt16): Unit {
    check(offset, destination.size, 2, "u16")
    destination[offset] = UInt8(value & 0xFF)
    destination[offset + 1] = UInt8((value >> 8) & 0xFF)
}

public func putU32LE(destination: Array<Byte>, offset: Int64, value: UInt32): Unit {
    check(offset, destination.size, 4, "u32")
    for (i in 0..4) {
        destination[offset + i] = UInt8((value >> UInt64(i * 8)) & 0xFF)
    }
}

public func putU64LE(destination: Array<Byte>, offset: Int64, value: UInt64): Unit {
    check(offset, destination.size, 8, "u64")
    for (i in 0..8) {
        destination[offset + i] = UInt8((value >> UInt64(i * 8)) & 0xFF)
    }
}

public func getU16LE(source: ByteView, offset: Int64): UInt16 {
    check(offset, source.size, 2, "u16")
    return UInt16(source[offset]) | (UInt16(source[offset + 1]) << 8)
}

public func getU32LE(source: ByteView, offset: Int64): UInt32 {
    check(offset, source.size, 4, "u32")
    var result: UInt32 = 0
    var shift = 0
    while (shift < 32) {
        result = result | (UInt32(source[offset + shift / 8]) << UInt64(shift))
        shift += 8
    }
    result
}

public func getU64LE(source: ByteView, offset: Int64): UInt64 {
    check(offset, source.size, 8, "u64")
    var result: UInt64 = 0
    var shift = 0
    while (shift < 64) {
        result = result | (UInt64(source[offset + shift / 8]) << UInt64(shift))
        shift += 8
    }
    result
}

/* Dispatch forms so a caller can pass the order once instead of branching. */
public func putU32(destination: Array<Byte>, offset: Int64, value: UInt32, order: Endian): Unit {
    match (order) {
        case Endian.Big => putU32BE(destination, offset, value)
        case Endian.Little => putU32LE(destination, offset, value)
    }
}

public func getU32(source: ByteView, offset: Int64, order: Endian): UInt32 {
    match (order) {
        case Endian.Big => getU32BE(source, offset)
        case Endian.Little => getU32LE(source, offset)
    }
}

public func putU64(destination: Array<Byte>, offset: Int64, value: UInt64, order: Endian): Unit {
    match (order) {
        case Endian.Big => putU64BE(destination, offset, value)
        case Endian.Little => putU64LE(destination, offset, value)
    }
}

public func getU64(source: ByteView, offset: Int64, order: Endian): UInt64 {
    match (order) {
        case Endian.Big => getU64BE(source, offset)
        case Endian.Little => getU64LE(source, offset)
    }
}

/* ---- LEB128 varints ---- */

/*
 * Unsigned LEB128. Canonical form is required on read: a non-minimal encoding
 * (a trailing zero group) is rejected rather than silently re-encoded, because
 * two byte strings for one value breaks content comparison.
 */
public func appendVarUInt(buffer: ArrayList<Byte>, value: UInt64): Unit {
    var remaining = value
    while (true) {
        let low = UInt8(remaining & 0x7F)
        remaining = remaining >> 7
        if (remaining == 0) {
            buffer.add(low)
            return
        }
        buffer.add(low | 0x80u8)
    }
}

/*
 * Signed LEB128 with zig-zag mapping, so small magnitudes stay one byte.
 * The mapping is `2n` for n >= 0 and `2|n| - 1` otherwise, computed without
 * ever negating or shifting a negative Int64 (both overflow at Int64.Min).
 */
public func appendVarInt(buffer: ArrayList<Byte>, value: Int64): Unit {
    if (value >= 0) {
        appendVarUInt(buffer, UInt64(value) << 1)
        return
    }
    let magnitude = if (value == Int64.Min) { UInt64(Int64.Max) + 1 } else { UInt64(-value) }
    /* Written as `m + (m - 1)` so the largest magnitude (2^63) cannot wrap. */
    appendVarUInt(buffer, magnitude + (magnitude - 1))
}

public func encodeVarUInt(value: UInt64): Array<Byte> {
    let out = ArrayList<Byte>()
    appendVarUInt(out, value)
    out.toArray()
}

public func encodeVarInt(value: Int64): Array<Byte> {
    let out = ArrayList<Byte>()
    appendVarInt(out, value)
    out.toArray()
}

/* Result of a varint read: the value and the offset just past it. */
public struct VarintRead {
    public let value: UInt64
    public let next: Int64

    public init(value: UInt64, next: Int64) {
        this.value = value
        this.next = next
    }
}

public func readVarUInt(source: ByteView, offset!: Int64 = 0): VarintRead {
    if (offset < 0) { throw BinaryRangeError("negative varint offset") }
    var result: UInt64 = 0
    var shift = 0
    var index = offset
    while (true) {
        if (index >= source.size) { throw BinaryRangeError("truncated varint") }
        let byte = source[index]
        let payload = UInt64(byte & 0x7F)
        if (shift >= 64) { throw BinaryRangeError("varint overflow") }
        /*
         * A tenth group is the last permitted one, and only its lowest bit can
         * survive: higher bits would be shifted out silently.
         */
        if (shift == 63 && payload > 1) { throw BinaryRangeError("varint overflow") }
        result = result | (payload << UInt64(shift))
        index++
        if ((byte & 0x80) == 0) {
            /* A zero payload in a multi-byte group is a non-minimal encoding. */
            if (payload == 0 && index - offset > 1) {
                throw BinaryRangeError("non-minimal varint")
            }
            return VarintRead(result, index)
        }
        shift += 7
        if (shift > 70) { throw BinaryRangeError("varint too long") }
    }
    VarintRead(0, offset)
}

/*
 * Reinterprets a zig-zag pattern as the signed value it denotes. `Int64(u)` is
 * a checked conversion, so `Int64.Min` must go through the two's-complement
 * form instead of the numeric one.
 */
public func signedValue(bits: UInt64): Int64 {
    if (bits <= UInt64(Int64.Max)) { return Int64(bits) }
    Int64.Min + Int64(bits - (UInt64(Int64.Max) + 1))
}

public func readVarInt(source: ByteView, offset!: Int64 = 0): VarintRead {
    let read = readVarUInt(source, offset: offset)
    /*
     * Zig-zag inverse in unsigned arithmetic: `(u >> 1) ^ -(u & 1)`. Taking the
     * negation in `Int64` would overflow for the minimum value, so the mask is
     * formed as an unsigned all-ones value instead.
     */
    let lowBit = read.value & 1
    let mask = if (lowBit == 1) { UInt64.Max } else { 0u64 }
    VarintRead((read.value >> 1) ^ mask, read.next)
}

/* ---- bit fields ---- */

/* Big-endian bit order: bit 0 of the mask is the most significant position. */
public func packBits(values: Array<Bool>): Array<Byte> {
    let out = Array<Byte>((values.size + 7) / 8, repeat: 0)
    for (i in 0..values.size) {
        if (values[i]) {
            let target = i / 8
            out[target] = out[target] | UInt8(0x80 >> UInt64(i % 8))
        }
    }
    out
}

public func unpackBits(source: ByteView, count: Int64): Array<Bool> {
    if (count < 0 || count > source.size * 8) { throw BinaryRangeError("bit count out of range") }
    let out = Array<Bool>(count, repeat: false)
    for (i in 0..count) {
        let byte = source[i / 8]
        out[i] = (byte & UInt8(0x80 >> UInt64(i % 8))) != 0
    }
    out
}

/* ---- cursor ---- */

/*
 * A bounded reader over one view. Reading past the end throws instead of
 * returning a short value, so a parser cannot mistake truncation for data.
 */
public class ByteCursor {
    private let source: ByteView
    private var offset: Int64 = 0

    public init(source: ByteView) { this.source = source }

    public prop position: Int64 { get() { offset } }
    public prop remaining: Int64 { get() { source.size - offset } }

    public func u8(): UInt8 {
        if (offset >= source.size) { throw BinaryRangeError("truncated u8") }
        let value = source[offset]
        offset++
        value
    }

    public func u16(order!: Endian = Endian.Big): UInt16 {
        let value = match (order) {
            case Endian.Big => getU16BE(source, offset)
            case Endian.Little => getU16LE(source, offset)
        }
        offset += 2
        value
    }

    /// Read three bytes, advancing only after a successful range check.
    public func u24(order!: Endian = Endian.Big): UInt32 {
        let value = getU24(source, offset, order)
        offset += 3
        value
    }

    public func u32(order!: Endian = Endian.Big): UInt32 {
        let value = match (order) {
            case Endian.Big => getU32BE(source, offset)
            case Endian.Little => getU32LE(source, offset)
        }
        offset += 4
        value
    }

    public func u64(order!: Endian = Endian.Big): UInt64 {
        let value = match (order) {
            case Endian.Big => getU64BE(source, offset)
            case Endian.Little => getU64LE(source, offset)
        }
        offset += 8
        value
    }

    public func bytes(count: Int64): ByteView {
        if (count < 0) { throw BinaryRangeError("negative byte count") }
        check(offset, source.size, count, "bytes")
        let slice = source.slice(offset, count)
        offset += count
        slice
    }

    public func varUInt(): UInt64 {
        let read = readVarUInt(source, offset: offset)
        offset = read.next
        read.value
    }

    public func varInt(): Int64 { signedValue(varIntBits()) }

    /* The decoded signed value in two's-complement bits, not the wire zig-zag pattern. */
    public func varIntBits(): UInt64 {
        let read = readVarInt(source, offset: offset)
        offset = read.next
        read.value
    }

    /* Skips without reading; still fails on a truncated tail. */
    public func skip(count: Int64): Unit {
        if (count < 0) { throw BinaryRangeError("negative skip") }
        check(offset, source.size, count, "skip")
        offset += count
    }
}

/*
 * A bounded writer. Capacity grows through the shared byte buffer, so a caller
 * does not manage offsets and cannot produce an oversized view.
 */
public class ByteWriter {
    private let out = ArrayList<Byte>()

    public prop length: Int64 { get() { out.size } }

    public func u8(value: UInt8): Unit { out.add(value) }

    public func u16(value: UInt16, order!: Endian = Endian.Big): Unit {
        let scratch = Array<Byte>(2, repeat: 0)
        match (order) {
            case Endian.Big => putU16BE(scratch, 0, value)
            case Endian.Little => putU16LE(scratch, 0, value)
        }
        for (b in scratch) { out.add(b) }
    }

    /// Append exactly three bytes; refuse out-of-range values before writing.
    public func u24(value: UInt32, order!: Endian = Endian.Big): Unit {
        checkU24(value)
        let (a, b, c) = u24Bytes(value, order)
        out.add(a)
        out.add(b)
        out.add(c)
    }

    public func u32(value: UInt32, order!: Endian = Endian.Big): Unit {
        let scratch = Array<Byte>(4, repeat: 0)
        match (order) {
            case Endian.Big => putU32BE(scratch, 0, value)
            case Endian.Little => putU32LE(scratch, 0, value)
        }
        for (b in scratch) { out.add(b) }
    }

    public func u64(value: UInt64, order!: Endian = Endian.Big): Unit {
        let scratch = Array<Byte>(8, repeat: 0)
        match (order) {
            case Endian.Big => putU64BE(scratch, 0, value)
            case Endian.Little => putU64LE(scratch, 0, value)
        }
        for (b in scratch) { out.add(b) }
    }

    public func bytes(source: ByteView): Unit {
        for (b in source.toArray()) { out.add(b) }
    }

    public func varUInt(value: UInt64): Unit { appendVarUInt(out, value) }

    public func varInt(value: Int64): Unit { appendVarInt(out, value) }

    public func toArray(): Array<Byte> { out.toArray() }

    public func view(): ByteView { ByteView(out.toArray()) }
}
