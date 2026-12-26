/* Adapted from the yjson number-literal validator at
 * 419990fa8978f45ae2537c06b598bccb61e960e0 (Apache-2.0). */
protected package oros.serialization.number_lexing

public enum NumberStep {
    | Accepted
    | End
    | Invalid
}

/* Shared lexical state. Only Accepted consumes a byte; End leaves a possible
 * document separator to the caller. A second digit after zero is invalid. */
public struct NumberSyntax {
    private static const Start: Int64 = 0
    private static const Signed: Int64 = 1
    private static const Zero: Int64 = 2
    private static const Integer: Int64 = 3
    private static const Dot: Int64 = 4
    private static const Fraction: Int64 = 5
    private static const Exponent: Int64 = 6
    private static const ExponentSign: Int64 = 7
    private static const ExponentDigits: Int64 = 8

    private var state: Int64 = Start

    public init() {}

    public prop isComplete: Bool {
        get() { state == Zero || state == Integer || state == Fraction || state == ExponentDigits }
    }

    public mut func accept(byte: Byte): NumberStep {
        let digit = byte >= b'0' && byte <= b'9'
        match {
            case state == Start || state == Signed =>
                if (digit) { state = if (byte == b'0') { Zero } else { Integer } }
                else if (state == Start && byte == b'-') { state = Signed }
                else { return NumberStep.Invalid }
            case state == Zero || state == Integer =>
                if (digit) {
                    if (state == Zero) { return NumberStep.Invalid }
                } else if (byte == b'.') { state = Dot }
                else if (byte == b'e' || byte == b'E') { state = Exponent }
                else { return NumberStep.End }
            case state == Dot =>
                if (!digit) { return NumberStep.Invalid }
                state = Fraction
            case state == Fraction =>
                if (byte == b'e' || byte == b'E') { state = Exponent }
                else if (!digit) { return NumberStep.End }
            case state == Exponent || state == ExponentSign =>
                if (digit) { state = ExponentDigits }
                else if (state == Exponent && (byte == b'+' || byte == b'-')) { state = ExponentSign }
                else { return NumberStep.Invalid }
            case _ =>
                if (!digit) { return NumberStep.End }
        }
        NumberStep.Accepted
    }
}

public func isNumberLiteral(text: String): Bool {
    var syntax = NumberSyntax()
    for (offset in 0..text.size) {
        match (syntax.accept(text[offset])) {
            case NumberStep.Accepted => ()
            case _ => return false
        }
    }
    syntax.isComplete
}

public func int64LiteralBytes(value: Int64): Int64 {
    var remaining = value
    var width: Int64 = if (value < 0) { 2 } else { 1 }
    while (remaining <= -10 || remaining >= 10) {
        width++
        remaining /= 10
    }
    width
}
