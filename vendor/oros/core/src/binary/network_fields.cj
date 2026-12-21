package oros.binary

import oros.bytes.{ByteBuffer, ByteView}

func checkU24(value: UInt32): Unit {
    if (value > 0xffffffu32) { throw BinaryRangeError("value does not fit u24") }
}

func u24Bytes(value: UInt32, order: Endian): (Byte, Byte, Byte) {
    let high = UInt8(value >> 16)
    let middle = UInt8((value >> 8) & 0xff)
    let low = UInt8(value & 0xff)
    match (order) {
        case Endian.Big => (high, middle, low)
        case Endian.Little => (low, middle, high)
    }
}

// Fixed envelopes already have a verified extent; consume their octets directly.
protected func u16BE(a: Byte, b: Byte): UInt16 {
    (UInt16(a) << 8) | UInt16(b)
}

protected func u24BE(a: Byte, b: Byte, c: Byte): UInt32 {
    (UInt32(a) << 16) | (UInt32(b) << 8) | UInt32(c)
}

protected func u32BE(a: Byte, b: Byte, c: Byte, d: Byte): UInt32 {
    (UInt32(a) << 24) | u24BE(b, c, d)
}

/// Read an unsigned three-byte field from a borrowed view at a byte offset.
public func getU24(source: ByteView, offset: Int64, order: Endian): UInt32 {
    check(offset, source.size, 3, "u24")
    let a = source[offset]
    let b = source[offset + 1]
    let c = source[offset + 2]
    match (order) {
        case Endian.Big => u24BE(a, b, c)
        case Endian.Little => u24BE(c, b, a)
    }
}

/// Reject an invalid range or value with BinaryRangeError before the first store.
public func putU24(destination: Array<Byte>, offset: Int64, value: UInt32, order: Endian): Unit {
    check(offset, destination.size, 3, "u24")
    checkU24(value)
    let (a, b, c) = u24Bytes(value, order)
    destination[offset] = a
    destination[offset + 1] = b
    destination[offset + 2] = c
}

private func reserveField(buffer: ByteBuffer, width: Int64): Unit {
    if (buffer.length > Int64.Max - width) { throw BinaryRangeError("field exceeds buffer range") }
    buffer.reserve(buffer.length + width)
}

/// Append a network-order field with no intermediate array.
public func appendU16BE(buffer: ByteBuffer, value: UInt16): Unit {
    reserveField(buffer, 2)
    buffer.append(UInt8(value >> 8))
    buffer.append(UInt8(value & 0xff))
}

/// Append a three-byte field in the specified order. An invalid value leaves the buffer unchanged.
public func appendU24(buffer: ByteBuffer, value: UInt32, order: Endian): Unit {
    checkU24(value)
    reserveField(buffer, 3)
    let (a, b, c) = u24Bytes(value, order)
    buffer.append(a)
    buffer.append(b)
    buffer.append(c)
}
