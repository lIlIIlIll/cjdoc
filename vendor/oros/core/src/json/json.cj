package oros.json

import oros.io.{Reader, Writer}
import oros.serialization.{LimitError, Limits, StreamDecoder, StreamEncoder, Value}

/* A container refers back to a container on the same traversal path. */
public class JsonShapeError <: Exception {
    public init(message: String) { super(message) }
}

public class JsonError <: Exception {
    public let position: Int64
    public let line: Int64
    public let column: Int64

    public init(message: String, position: Int64, line: Int64, column: Int64) {
        super("${message} at ${line}:${column}")
        this.position = position
        this.line = line
        this.column = column
    }
}

/* Parses a complete document; trailing non-whitespace is an error. */
public func parse(text: String, limits!: Limits = Limits()): Value {
    readValueDocument(JsonDirectReader(text, config: valueReadOptions(limits), valueDocument: true), limits)
}

/* Reads one complete UTF-8 document through EOF. The caller owns the source.
 * On failure the source may have advanced past the logical JSON byte offset.
 * Reader exceptions propagate unchanged, including their per-call progress. */
public func parseFrom(from: Reader, limits!: Limits = Limits()): Value {
    readValueDocument(JsonDirectReader(from, config: valueReadOptions(limits), valueDocument: true), limits)
}

private func valueReadOptions(limits: Limits): JsonReadOptions {
    JsonReadOptions(maxInputBytes: limits.maxInputBytes, maxStringBytes: limits.maxTextBytes,
        maxBufferedValueBytes: Int64.Max, maxDepth: limits.maxDepth)
}

private func readValueDocument(reader: JsonDirectReader, limits: Limits): Value {
    try {
        let result = ValueCodec(limits: limits).read(reader)
        reader.expectEnd()
        result
    } catch (failure: ValueSourceError) {
        throw failure.original
    } catch (error: JsonException) {
        match (error.code) {
            case "max_depth" => throw LimitError("depth", error.message)
            case "string_too_large" => throw LimitError("text", error.message)
            case "parse_error" | "duplicate_key" =>
                if (let Some(whereAt) <- error.location) {
                    throw JsonError(error.message, whereAt.byteOffset, whereAt.line, whereAt.column)
                }
            case _ => ()
        }
        throw error
    }
}

/* Compact or indented rendering, with object insertion order preserved. */
public func render(value: Value, indent!: Int64 = 0): String {
    render(value, limits: Limits(), indent: indent)
}

public func render(value: Value, limits!: Limits, indent!: Int64 = 0): String {
    let writer = JsonDirectWriter(JsonWriteOptions.forValue(indent, limits.maxDepth))
    ValueCodec(limits: limits).write(value, writer)
    writer.finishString()
}

/* Writes UTF-8 incrementally without closing or flushing the caller's writer.
 * Keep the value tree unchanged until return. On failure a prefix may already
 * be accepted; exceptions from the writer propagate unchanged. */
public func renderTo(value: Value, to!: Writer, indent!: Int64 = 0): Unit {
    renderTo(value, to: to, limits: Limits(), indent: indent)
}

public func renderTo(value: Value, to!: Writer, limits!: Limits, indent!: Int64 = 0): Unit {
    requireIndent(indent)
    let writer = JsonDirectWriter(to, config: JsonWriteOptions.forValue(indent, limits.maxDepth))
    ValueCodec(limits: limits).write(value, writer)
    writer.finish()
}

/* JSON bound to the format-independent stream protocols. */
public class JsonFormat <: StreamDecoder & StreamEncoder {
    private let limits: Limits
    private let indent: Int64

    public init(limits!: Limits = Limits(), indent!: Int64 = 0) {
        requireIndent(indent)
        this.limits = limits
        this.indent = indent
    }

    public func decode(from: Reader): Value { parseFrom(from, limits: limits) }
    public func encode(value: Value, to!: Writer): Unit { renderTo(value, to: to, limits: limits, indent: indent) }
}

private func requireIndent(indent: Int64): Unit {
    if (indent < 0) { throw IllegalArgumentException("negative indent") }
}
