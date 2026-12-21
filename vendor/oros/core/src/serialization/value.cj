package oros.serialization

import std.collection.{ArrayList, HashMap}
import std.sync.AtomicUInt64
import oros.serialization.number_lexing.int64LiteralBytes
import std.math.numeric.{BigInt, Decimal}

/*
 * A format-independent value tree. `json`, `toml` and `csv` all decode into it,
 * so a config layer has one shape to walk and never re-implements a parser's
 * node types. Numbers outside the signed-integer representation retain their token.
 */
public enum Value {
    | Null
    | Boolean(Bool)
    | Integer(Int64)
    | Number(ExactNumber)
    | Text(String)
    | ArrayValue(ValueArray)
    | Record(Map)

    public prop isNull: Bool {
        get() {
            match (this) {
                case Null => true
                case _ => false
            }
        }
    }

    /* Strict accessors: a type mismatch is a caller bug, not a default. */
    public func asBoolean(): Bool {
        match (this) {
            case Boolean(value) => value
            case _ => throw TypeError("expected a boolean")
        }
    }

    public func asInteger(): Int64 {
        match (this) {
            case Integer(value) => value
            case _ => throw TypeError("expected an integer")
        }
    }

    public func asNumber(): ExactNumber {
        match (this) {
            case Number(value) => value
            case _ => throw TypeError("expected an exact number token")
        }
    }

    public func toInt64Exact(): Int64 {
        match (this) {
            case Integer(value) => value
            case Number(value) => value.toInt64Exact()
            case _ => throw TypeError("expected a number")
        }
    }

    public func toUInt64Exact(): UInt64 {
        match (this) {
            case Integer(value) =>
                if (value < 0) { throw OverflowException("negative value does not fit UInt64") }
                UInt64(value)
            case Number(value) => value.toUInt64Exact()
            case _ => throw TypeError("expected a number")
        }
    }

    public func toBigIntExact(limits!: Limits = Limits()): BigInt {
        match (this) {
            case Integer(value) =>
                requireNumericDigits(integerDigits(value), 0, limits)
                BigInt(value)
            case Number(value) => value.toBigIntExact(limits: limits)
            case _ => throw TypeError("expected a number")
        }
    }

    public func toDecimalExact(limits!: Limits = Limits()): Decimal {
        match (this) {
            case Integer(value) =>
                var coefficient = value
                var scale: Int32 = 0
                while (coefficient != 0 && coefficient % 10 == 0) {
                    coefficient /= 10
                    scale--
                }
                requireNumericDigits(integerDigits(coefficient), 0, limits)
                if (scale == 0) { Decimal(value) } else { Decimal(BigInt(coefficient), scale) }
            case Number(value) => value.toDecimalExact(limits: limits)
            case _ => throw TypeError("expected a number")
        }
    }

    public func toFloat64(): Float64 {
        match (this) {
            case Integer(value) => Float64(value)
            case Number(value) => value.toFloat64()
            case _ => throw TypeError("expected a number")
        }
    }

    public func asText(): String {
        match (this) {
            case Text(value) => value
            case _ => throw TypeError("expected text")
        }
    }

    public func asArray(): Array<Value> {
        match (this) {
            case ArrayValue(array) => array.items
            case _ => throw TypeError("expected an array")
        }
    }

    public func asObject(): Map {
        match (this) {
            case Record(fields) => fields
            case _ => throw TypeError("expected an object")
        }
    }
}

private func integerDigits(value: Int64): Int64 {
    int64LiteralBytes(value) - (if (value < 0) { 1 } else { 0 })
}

/* A stable reference identity for container path sets. The hash is assigned
 * without exposing a storage or GC address; equality still checks identity. */
public abstract class ValueContainer <: Equatable<ValueContainer> & Hashable {
    private static let NextHash = AtomicUInt64(0)
    private let hash = Int64(NextHash.fetchAdd(1) & UInt64(Int64.Max))

    public operator func ==(other: ValueContainer): Bool { refEq(this, other) }
    public func hashCode(): Int64 { hash }
}

/* Identity of one array node in a value graph. It holds the supplied array
 * without a copy; use asArray() when only the elements are needed. */
public class ValueArray <: ValueContainer {
    public let items: Array<Value>

    public init(items: Array<Value>) { this.items = items }
}

/*
 * An insertion-ordered object. Order is preserved because a renderer that sorts
 * arbitrarily makes two equal documents compare unequal.
 */
public class Map <: ValueContainer {
    private let names = ArrayList<String>()
    private let values = HashMap<String, Value>()

    public init() {}

    public prop size: Int64 { get() { names.size } }

    public prop keys: Array<String> { get() { names.toArray() } }

    /* Access one insertion-order key without copying all names. */
    public func keyAt(index: Int64): String { names[index] }

    public func get(name: String): Option<Value> { values.get(name) }

    public func contains(name: String): Bool { values.contains(name) }

    /* Replacing keeps the original position, so edits do not reorder output. */
    public func put(name: String, value: Value): Unit {
        if (!values.contains(name)) { names.add(name) }
        values[name] = value
    }

    public func remove(name: String): Unit {
        if (!values.contains(name)) { return }
        values.remove(name)
        var index: Int64 = 0
        while (index < names.size) {
            if (names[index] == name) {
                names.remove(at: index)
                break
            }
            index++
        }
    }
}

/* A value of the wrong type for the requested accessor. */
public class TypeError <: Exception {
    public init(message: String) { super(message) }
}

/*
 * Resource limits for decoding. A parser that grows without bound on hostile
 * input is not a parser, it is an outage.
 */
public struct Limits {
    public let maxDepth: Int64
    public let maxItems: Int64
    public let maxTextBytes: Int64

    public let maxNumberBytes: Int64
    public let maxNumericConversionDigits: Int64
    public let maxInputBytes: Int64

    public init(maxDepth!: Int64 = 64, maxItems!: Int64 = 100000, maxTextBytes!: Int64 = 1 << 20,
        maxNumberBytes!: Int64 = 1 << 20, maxNumericConversionDigits!: Int64 = 4096,
        maxInputBytes!: Int64 = Int64.Max) {
        if (maxDepth <= 0 || maxItems <= 0 || maxTextBytes <= 0 || maxNumberBytes <= 0 ||
            maxNumericConversionDigits <= 0 || maxInputBytes <= 0) {
            throw IllegalArgumentException("limits must be positive")
        }
        this.maxDepth = maxDepth
        this.maxItems = maxItems
        this.maxTextBytes = maxTextBytes
        this.maxNumberBytes = maxNumberBytes
        this.maxNumericConversionDigits = maxNumericConversionDigits
        this.maxInputBytes = maxInputBytes
    }
}

/* Raised when a document exceeds a declared limit. */
public class LimitError <: Exception {
    public let limit: String

    public init(limit: String, message: String) {
        super(message)
        this.limit = limit
    }
}

/*
 * A bound decoder produces a `Value`; each format defines its syntax errors.
 */
public interface Decoder {
    func decode(): Value
}

/* A renderer turns a `Value` into text; indentation and ordering are its own. */
public interface Encoder {
    func encode(value: Value): String
}

/* Convenience walkers shared by every format layer. */
public func recordOf(pairs: Array<(String, Value)>): Value {
    let map = Map()
    for ((name, value) in pairs) { map.put(name, value) }
    Record(map)
}

public func textOf(value: String): Value { Text(value) }

public func integerOf(value: Int64): Value { Integer(value) }

public func arrayOf(items: Array<Value>): Value { ArrayValue(ValueArray(items)) }
