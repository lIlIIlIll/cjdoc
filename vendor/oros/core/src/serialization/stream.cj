package oros.serialization

import oros.io.{Reader, Writer}

/* A decoder reads one document from a caller-owned byte source. */
public interface StreamDecoder {
    func decode(from: Reader): Value
}

/* An encoder writes one document to a caller-owned byte destination. */
public interface StreamEncoder {
    func encode(value: Value, to!: Writer): Unit
}

/* Maps an application type independently of the document format. */
public interface ValueMapping<T> {
    func fromValue(value: Value): T
    func toValue(value: T): Value
}

public func decodeMapped<T>(from: Reader, decoder: StreamDecoder, mapping: ValueMapping<T>): T {
    mapping.fromValue(decoder.decode(from))
}

public func encodeMapped<T>(value: T, to!: Writer, encoder!: StreamEncoder, mapping!: ValueMapping<T>): Unit {
    encoder.encode(mapping.toValue(value), to: to)
}

public class MissingFieldError <: Exception {
    public let name: String

    public init(name: String) {
        super("missing required field '${name}'")
        this.name = name
    }
}

/* A typed mapping for an explicit wire name. A missing field invokes its
 * default provider or fails; a present Null is passed to `decode` unchanged. */
public class Field<T> {
    public let name: String
    private let decode: (Value) -> T
    private let encode: (T) -> Value
    private let defaultValue: Option<() -> T>

    public init(name: String, decode: (Value) -> T, encode: (T) -> Value, defaultValue!: Option<() -> T> = None) {
        this.name = name
        this.decode = decode
        this.encode = encode
        this.defaultValue = defaultValue
    }

    public func read(fields: Map): T {
        if (let Some(value) <- fields.get(name)) { return decode(value) }
        if (let Some(defaultForMissing) <- defaultValue) { return defaultForMissing() }
        throw MissingFieldError(name)
    }

    /* An explicitly supplied value is always emitted, even if it is a default. */
    public func write(fields: Map, value: T): Unit { fields.put(name, encode(value)) }
}
