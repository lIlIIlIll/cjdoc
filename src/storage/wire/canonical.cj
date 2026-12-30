protected package cjdoc.storage.wire

import cjdoc.digest.Sha256Digest
import cjdoc.render.codec.{DOC_IR_CODEC_MAX_NESTING_DEPTH, escapeJsonString}
import std.sort.*
import yjson.*

protected func shardRequire(ok: Bool, message: String): Unit {
    if (!ok) { throw IllegalArgumentException("invalid Doc IR bundle: ${message}") }
}

protected func parseStored(text: String): JsonNode {
    JsonNode.parse(text, config: JsonReadOptions(duplicateKeyPolicy: JsonDuplicateKeyPolicy.Reject,
        maxDepth: DOC_IR_CODEC_MAX_NESTING_DEPTH, maxStringBytes: 24 * 1024 * 1024,
        maxBufferedValueBytes: text.size, maxInputBytes: text.size))
}

private func appendCanonical(out: StringBuilder, node: JsonNode): Unit {
    match (node.kind()) {
        case JsonKind.Object =>
            let obj = node.asObject()
            let keys = Array<String>(obj.size(), { i => obj.nameAt(i) })
            sort(keys)
            out.append("{")
            for (i in 0..keys.size) {
                if (i != 0) { out.append(",") }
                out.append(escapeJsonString(keys[i]))
                out.append(":")
                appendCanonical(out, obj.get(keys[i]).getOrThrow())
            }
            out.append("}")
        case JsonKind.Array =>
            let items = node.asArray()
            out.append("[")
            for (i in 0..items.size()) {
                if (i != 0) { out.append(",") }
                appendCanonical(out, items.get(i).getOrThrow())
            }
            out.append("]")
        case JsonKind.String => out.append(escapeJsonString(node.asString()))
        case JsonKind.Number => out.append(node.asInt64())
        case JsonKind.Boolean => out.append(if (node.asBool()) { "true" } else { "false" })
        case JsonKind.Null => out.append("null")
    }
}

protected func canonical(node: JsonNode, newline!: Bool = false): String {
    let out = StringBuilder()
    appendCanonical(out, node)
    if (newline) { out.append("\n") }
    out.toString()
}

protected func shardKey(value: String): String { Sha256Digest.digest(value)[..16] }

protected func packageKey(moduleId: String, packageName: String): String {
    shardKey(moduleId + "\n" + packageName)
}

protected func bucketOf(symbolId: String, count: Int64): Int64 {
    let hex = Sha256Digest.digest(symbolId)
    var value: Int64 = 0
    for (i in 0..4) {
        let digit = if (hex[i] <= b'9') { Int64(hex[i] - b'0') } else { Int64(hex[i] - b'a') + 10 }
        value = 16 * value + digit
    }
    value % count
}

protected func bucketSuffix(bucket: ?Int64): String {
    match (bucket) {
        case None => ""
        case Some(id) => if (id < 10) { "-b0${id}" } else { "-b${id}" }
    }
}

protected func optionalText(value: ?String): JsonNode {
    match (value) { case Some(text) => JsonNode.string(text) case None => JsonNode.nullValue }
}

protected func putStrings(values: Array<String>): JsonArray {
    let items = JsonArray()
    for (value in values) { items.add(JsonNode.string(value)) }
    items
}
