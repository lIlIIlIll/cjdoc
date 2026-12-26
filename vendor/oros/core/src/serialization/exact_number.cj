package oros.serialization

import oros.serialization.number_lexing.isNumberLiteral
import std.math.numeric.{BigInt, Decimal}

/// A complete decimal JSON token. The spelling is never reconstructed from a floating-point value.
public struct ExactNumber {
    public let numberText: String
    private let negative: Bool
    private let dot: Int64
    private let first: Int64
    private let last: Int64
    private let point: Int64
    private let count: Int64
    private let exponentStart: Int64
    private let exponentNegative: Bool

    public init(text: String, limits!: Limits = Limits()) {
        if (text.size > limits.maxNumberBytes) {
            throw LimitError("number", "JSON number exceeds ${limits.maxNumberBytes} bytes")
        }
        if (!isNumberLiteral(text)) { throw IllegalArgumentException("invalid JSON number literal") }
        numberText = text
        negative = text[0] == b'-'
        let start: Int64 = if (negative) { 1 } else { 0 }
        var decimalIndex: Int64 = -1
        var firstDigit: Int64 = -1
        var lastDigit: Int64 = -1
        var exponentIndex = text.size
        for (index in start..text.size) {
            let byte = text[index]
            if (byte == b'e' || byte == b'E') { exponentIndex = index; break }
            if (byte == b'.') { decimalIndex = index; continue }
            if (byte != b'0') {
                if (firstDigit < 0) { firstDigit = index }
                lastDigit = index
            }
        }
        dot = decimalIndex
        first = firstDigit
        last = lastDigit
        if (firstDigit < 0) {
            count = 0
            point = 0
        } else {
            count = lastDigit - firstDigit + 1 - (if (decimalIndex > firstDigit && decimalIndex < lastDigit) { 1 } else { 0 })
            point = if (decimalIndex < 0) { exponentIndex - firstDigit }
                else if (firstDigit < decimalIndex) { decimalIndex - firstDigit }
                else { decimalIndex - firstDigit + 1 }
        }
        var expStart = exponentIndex
        var expNegative = false
        if (expStart < text.size) {
            expStart++
            expNegative = text[expStart] == b'-'
            if (expNegative || text[expStart] == b'+') { expStart++ }
            while (expStart < text.size && text[expStart] == b'0') { expStart++ }
        }
        exponentStart = expStart
        exponentNegative = expNegative
    }

    public prop isIntegral: Bool {
        get() { count == 0 || adjustedPower(point - count) >= 0 }
    }

    public func compare(other: ExactNumber): Ordering {
        let sign = if (count == 0) { 0 } else if (negative) { -1 } else { 1 }
        let otherSign = if (other.count == 0) { 0 } else if (other.negative) { -1 } else { 1 }
        if (sign != otherSign) { return if (sign < otherSign) { Ordering.LT } else { Ordering.GT } }
        if (sign == 0) { return Ordering.EQ }
        var order = comparePowers(other, point, other.point)
        if (order == 0) {
            var left = first
            var right = other.first
            while (left <= last || right <= other.last) {
                if (left == dot) { left++ }
                if (right == other.dot) { right++ }
                let a = if (left <= last) { numberText[left] } else { b'0' }
                let b = if (right <= other.last) { other.numberText[right] } else { b'0' }
                if (a != b) { order = if (a < b) { -1 } else { 1 }; break }
                if (left <= last) { left++ }
                if (right <= other.last) { right++ }
            }
        }
        if (negative) { order = -order }
        if (order < 0) { Ordering.LT } else if (order > 0) { Ordering.GT } else { Ordering.EQ }
    }

    /// Test exact divisibility, bounding only the coefficient arithmetic.
    public func isMultipleOf(other: ExactNumber, limits!: Limits = Limits()): Bool {
        if (other.count == 0) { throw IllegalArgumentException("divisor must not be zero") }
        if (count == 0) { return true }
        let power = point - count
        let divisorPower = other.point - other.count
        // Normalized coefficients have no trailing decimal zeros.
        if (comparePowers(other, power, divisorPower) < 0) { return false }
        if (other.count == 1 && other.numberText[other.first] == b'1') { return true }
        requireNumericDigits(other.count, 0, limits)
        requireNumericDigits(count, 0, limits)
        var lower: Int64 = 0
        var upper = limits.maxNumericConversionDigits - count
        if (comparePowers(other, power, divisorPower, extra: upper) > 0) {
            throw LimitError("numeric-conversion",
                "exact divisibility exceeds ${limits.maxNumericConversionDigits} digits")
        }
        while (lower < upper) {
            let middle = lower + (upper - lower) / 2
            if (comparePowers(other, power, divisorPower, extra: middle) > 0) { lower = middle + 1 }
            else { upper = middle }
        }
        coefficient(lower, limits) % other.coefficient(0, limits) == BigInt(0)
    }

    public func toInt64Exact(): Int64 {
        let bound = if (negative) { UInt64(Int64.Max) + 1 } else { UInt64(Int64.Max) }
        let magnitude = integerMagnitude(bound)
        if (!negative || magnitude == 0) { return Int64(magnitude) }
        if (magnitude == UInt64(Int64.Max) + 1) { Int64.Min } else { -Int64(magnitude) }
    }

    public func toUInt64Exact(): UInt64 {
        if (!isIntegral) { throw TypeError("expected an integral number") }
        if (negative && count != 0) { throw OverflowException("negative value does not fit UInt64") }
        integerMagnitude(UInt64.Max)
    }

    public func toBigIntExact(limits!: Limits = Limits()): BigInt {
        if (count == 0) { return BigInt(0) }
        let pad = adjustedPower(point - count)
        if (pad < 0) { throw TypeError("expected an integral number") }
        coefficient(pad, limits)
    }

    public func toDecimalExact(limits!: Limits = Limits()): Decimal {
        if (count == 0) { return Decimal(BigInt(0), 0) }
        let power = adjustedPower(point - count)
        let minPower = -Int64(Int32.Max)
        let maxPower = -Int64(Int32.Min)
        if (power < minPower) { throw OverflowException("decimal scale exceeds Int32.Max") }
        if (power > maxPower) {
            return Decimal(coefficient(adjustedPower(point - count - maxPower), limits), Int32.Min)
        }
        Decimal(coefficient(0, limits), Int32(-power))
    }

    public func toFloat64(): Float64 {
        Float64.fromBits(binaryBits(52, 1023, -323, 309, "Float64"))
    }

    public func toFloat32(): Float32 {
        Float32.fromBits(UInt32(binaryBits(23, 127, -45, 39, "Float32")))
    }

    private func binaryBits(fractionBits: Int64, bias: Int64, minOrder: Int64, maxOrder: Int64, target: String): UInt64 {
        let infinity = UInt64(2 * bias + 1) << fractionBits
        let sign = if (negative) { UInt64(2 * bias + 2) << fractionBits } else { 0u64 }
        let order = adjustedPower(point)
        if (count == 0 || order < minOrder) { return sign }
        if (order > maxOrder) { throw OverflowException("number exceeds ${target}") }

        // A binary64 midpoint is dyadic with at most 54 numerator bits before
        // scaling and denominator at most 2^1075. Its terminating decimal has
        // fewer than 1100 significant digits (large integral midpoints <= 309).
        // A longer suffix can only change a tie at this retained precision.
        let digits = if (count < 1100) { count } else { 1100 }
        let text = StringBuilder()
        var index = first
        for (_ in 0..digits) {
            if (index == dot) { index++ }
            text.append(Rune(numberText[index]))
            index++
        }
        let coefficient = BigInt.parse(text.toString())
        let decimalPower = order - digits
        let numerator = if (decimalPower > 0) { coefficient * powerOfTen(decimalPower) } else { coefficient }
        let denominator = if (decimalPower < 0) { powerOfTen(-decimalPower) } else { BigInt(1) }

        var binaryPower = numerator.bitLen - denominator.bitLen
        let below = if (binaryPower >= 0) { numerator < (denominator << binaryPower) }
            else { (numerator << -binaryPower) < denominator }
        if (below) { binaryPower-- }
        if (binaryPower > bias) { throw OverflowException("number exceeds ${target}") }
        let minNormal = 1 - bias
        let scale = fractionBits - (if (binaryPower < minNormal) { minNormal } else { binaryPower })
        let top = if (scale > 0) { numerator << scale } else { numerator }
        let bottom = if (scale < 0) { denominator << -scale } else { denominator }
        let quotient = top / bottom
        let twice = (top - quotient * bottom) << 1
        var bits = quotient.toUInt64()
        if (twice > bottom || (twice == bottom && (digits < count || (bits & 1u64) != 0))) { bits++ }
        if (binaryPower >= minNormal) {
            // Carry from rounding the significand advances the exponent field,
            // just as rounding a subnormal up can produce the smallest normal.
            bits += UInt64(binaryPower - minNormal) << fractionBits
        }
        if (bits == infinity) { throw OverflowException("number exceeds ${target}") }
        sign | bits
    }

    private func integerMagnitude(bound: UInt64): UInt64 {
        if (count == 0) { return 0 }
        let pad = adjustedPower(point - count)
        if (pad < 0) { throw TypeError("expected an integral number") }
        if (count > 20 || pad > 20 - count) { throw OverflowException("number does not fit the integer target") }
        var result: UInt64 = 0
        for (index in first..last + 1) {
            if (index == dot) { continue }
            let digit = UInt64(numberText[index] - b'0')
            if (result > (bound - digit) / 10) { throw OverflowException("number does not fit the integer target") }
            result = result * 10 + digit
        }
        for (_ in 0..pad) {
            if (result > bound / 10) { throw OverflowException("number does not fit the integer target") }
            result *= 10
        }
        result
    }

    private func coefficient(pad: Int64, limits: Limits): BigInt {
        requireNumericDigits(count, pad, limits)
        if (pad == 0 && dot < 0 && first == (if (negative) { 1 } else { 0 })) {
            let end = last + 1
            return BigInt.parse(if (end == numberText.size) { numberText } else { numberText[0..end] })
        }
        let builder = StringBuilder()
        if (negative) { builder.append('-') }
        for (index in first..last + 1) {
            if (index != dot) { builder.append(Rune(numberText[index])) }
        }
        for (_ in 0..pad) { builder.append('0') }
        BigInt.parse(builder.toString())
    }

    // Saturation here is only for operations with bounded outputs, never for comparison.
    private func adjustedPower(shift: Int64): Int64 {
        var exponent: UInt64 = 0
        for (index in exponentStart..numberText.size) {
            let digit = UInt64(numberText[index] - b'0')
            if (exponent > (UInt64.Max - digit) / 10) {
                return if (exponentNegative) { Int64.Min } else { Int64.Max }
            }
            exponent = exponent * 10 + digit
        }
        let shiftMagnitude = if (shift < 0) { UInt64(-(shift + 1)) + 1 } else { UInt64(shift) }
        let shiftNegative = shift < 0
        if (exponentNegative == shiftNegative) {
            if (shiftMagnitude > UInt64.Max - exponent) {
                return if (shiftNegative) { Int64.Min } else { Int64.Max }
            }
            return signedPower(exponent + shiftMagnitude, shiftNegative)
        }
        if (exponent >= shiftMagnitude) { signedPower(exponent - shiftMagnitude, exponentNegative) }
        else { signedPower(shiftMagnitude - exponent, shiftNegative) }
    }

    // Compare signed exponents plus machine-sized shifts by signed decimal subtraction.
    // The highest nonzero remainder dominates every less significant digit, including
    // when some remainders are negative. The carry is bounded independently of length.
    private func comparePowers(other: ExactNumber, leftShift: Int64, rightShift: Int64, extra!: Int64 = 0): Int64 {
        var l = numberText.size
        var r = other.numberText.size
        var lPoint = leftShift
        var rPoint = rightShift
        var rightExtra = extra
        var carry: Int64 = 0
        var order: Int64 = 0
        while (l > exponentStart || r > other.exponentStart || lPoint != 0 || rPoint != 0 ||
            rightExtra != 0 || carry != 0) {
            var digit = carry + lPoint % 10 - rPoint % 10 - rightExtra % 10
            if (l > exponentStart) {
                l--
                let expDigit = Int64(numberText[l] - b'0')
                digit += if (exponentNegative) { -expDigit } else { expDigit }
            }
            if (r > other.exponentStart) {
                r--
                let expDigit = Int64(other.numberText[r] - b'0')
                digit -= if (other.exponentNegative) { -expDigit } else { expDigit }
            }
            lPoint /= 10
            rPoint /= 10
            rightExtra /= 10
            carry = digit / 10
            let remainder = digit % 10
            if (remainder != 0) { order = remainder }
        }
        order
    }
}

private func signedPower(magnitude: UInt64, negative: Bool): Int64 {
    if (magnitude > UInt64(Int64.Max)) { return if (negative) { Int64.Min } else { Int64.Max } }
    if (negative) { -Int64(magnitude) } else { Int64(magnitude) }
}

func requireNumericDigits(count: Int64, padding: Int64, limits: Limits): Unit {
    if (count > limits.maxNumericConversionDigits || padding > limits.maxNumericConversionDigits - count) {
        throw LimitError("numeric-conversion", "exact number conversion exceeds ${limits.maxNumericConversionDigits} digits")
    }
}

private func powerOfTen(exponent: Int64): BigInt {
    var power = exponent
    var base = BigInt(10)
    var result = BigInt(1)
    while (power != 0) {
        if ((power & 1) != 0) { result *= base }
        power >>= 1
        if (power != 0) { base *= base }
    }
    result
}
