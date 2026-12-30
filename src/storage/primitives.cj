protected package cjdoc.storage

import cjdoc.storage.wire.{shardRequire, canonical, putStrings}
import cjdoc.filesystem.safeSourceRepositoryPath
import std.collection.*
import yjson.*

private let MAX_LOCAL_FILES: Int64 = 4096
private let MAX_LOCAL_TYPES: Int64 = 32768
private let MAX_TYPE_ARGUMENTS: Int64 = 64
private let MAX_TYPE_DEPTH: Int64 = 64
private let MAX_MARKDOWN_DEPTH: Int64 = 64
private let MAX_PORTABLE_PATH_LENGTH: Int64 = 1024
private let MAX_EXPANSION_STEPS_PER_SHARD: Int64 = 1048576

// Exact lexer token format from 4662b8ff:src/source/lexing/buffer.cj:41 (KIND:BYTE_LEN:SPELLING)
private let STATIC_CORE_V1: Array<String> = [
    "COLON:1::", "LPAREN:1:(", "RPAREN:1:)", "LSQUARE:1:[", "RSQUARE:1:]", "LCURL:1:{", "RCURL:1:}",
    "LT:1:<", "GT:1:>", "COMMA:1:,", "SEMI:1:;", "DOT:1:.", "QUEST:1:?", "NOT:1:!", "ASSIGN:1:=",
    "ARROW:2:->", "UPPERBOUND:2:<:", "BITAND:1:&", "BITOR:1:|", "ELLIPSIS:3:...", "AT:1:@",
    "EQUAL:2:==", "NOTEQ:2:!=", "ADD:1:+", "SUB:1:-", "MUL:1:*", "DIV:1:/",
    "PUBLIC:6:public", "PROTECTED:9:protected", "INTERNAL:8:internal", "PRIVATE:7:private",
    "OPEN:4:open", "ABSTRACT:8:abstract", "SEALED:6:sealed", "STATIC:6:static", "OVERRIDE:8:override",
    "REDEF:5:redef", "MUT:3:mut", "CONST:5:const", "FOREIGN:7:foreign", "UNSAFE:6:unsafe",
    "FUNC:4:func", "INIT:4:init", "PROP:4:prop", "LET:3:let", "VAR:3:var", "CLASS:5:class",
    "STRUCT:6:struct", "INTERFACE:9:interface", "ENUM:4:enum", "EXTEND:6:extend", "TYPE:4:type",
    "MACRO:5:macro", "WHERE:5:where", "OPERATOR:8:operator", "THIS:4:This", "INOUT:5:inout",
    "INT64:5:Int64", "INT32:5:Int32", "INT16:5:Int16", "INT8:4:Int8", "INTNATIVE:9:IntNative",
    "UINT64:6:UInt64", "UINT32:6:UInt32", "UINT16:6:UInt16", "UINT8:5:UInt8", "UINTNATIVE:10:UIntNative",
    "FLOAT64:7:Float64", "FLOAT32:7:Float32", "FLOAT16:7:Float16", "BOOLEAN:4:Bool", "RUNE:4:Rune",
    "UNIT:4:Unit", "NOTHING:7:Nothing", "IDENTIFIER:3:Any", "IDENTIFIER:6:String", "IDENTIFIER:5:Array",
    "IDENTIFIER:9:ArrayList", "IDENTIFIER:7:HashMap", "IDENTIFIER:7:HashSet", "IDENTIFIER:6:Option",
    "IDENTIFIER:12:ReadOnlyList", "IDENTIFIER:4:Byte", "IDENTIFIER:1:T"
]

private let STATIC_CORE_V1_INDEX: HashMap<String, Int64> = buildStaticVocabIndex()

private let FULL_TYPE_KEYS: Array<String> = [
    "kind", "spelling", "nullable", "arguments",
    "semanticState", "semanticCanonical", "semanticProvider", "navigation"
]

private let INDEXED_TYPE_KEYS: Array<String> = [
    "kind", "spelling", "nullable", "argumentIds",
    "semanticState", "semanticCanonical", "semanticProvider", "navigation"
]

private func buildStaticVocabIndex(): HashMap<String, Int64> {
    let map = HashMap<String, Int64>(STATIC_CORE_V1.size)
    for (i in 0..STATIC_CORE_V1.size) {
        map.add(STATIC_CORE_V1[i], i)
    }
    map
}

private func requireExactKeys(obj: JsonObject, expected: Array<String>, context: String): Unit {
    shardRequire(obj.size() == expected.size, "${context}: unexpected key count ${obj.size()}, expected ${expected.size}")
    for (key in expected) {
        shardRequire(obj.contains(key), "${context}: missing required key '${key}'")
    }
}

private func requireObject(node: JsonNode, context: String): JsonObject {
    shardRequire(match (node.kind()) { case JsonKind.Object => true case _ => false }, "${context}: expected JSON object")
    node.asObject()
}

private func requireArray(node: JsonNode, context: String): JsonArray {
    shardRequire(match (node.kind()) { case JsonKind.Array => true case _ => false }, "${context}: expected JSON array")
    node.asArray()
}

private func requireString(node: JsonNode, context: String): String {
    shardRequire(match (node.kind()) { case JsonKind.String => true case _ => false }, "${context}: expected JSON string")
    node.asString()
}

private func requireBool(node: JsonNode, context: String): Bool {
    shardRequire(match (node.kind()) { case JsonKind.Boolean => true case _ => false }, "${context}: expected JSON boolean")
    node.asBool()
}

private func requireInt64(node: JsonNode, context: String): Int64 {
    shardRequire(match (node.kind()) { case JsonKind.Number => true case _ => false }, "${context}: expected JSON integer")
    try {
        node.asInt64()
    } catch (_: Exception) {
        shardRequire(false, "${context}: expected exact Int64")
        0
    }
}

private func parseCanonicalNonNegativeInt(bytes: Array<Byte>, start: Int64, end: Int64, context: String): Int64 {
    shardRequire(end > start, "${context}: empty integer")
    if (end - start > 1 && bytes[start] == b'0') {
        shardRequire(false, "${context}: leading zero forbidden")
    }
    var acc: Int64 = 0
    for (i in start..end) {
        let ch = bytes[i]
        shardRequire(ch >= b'0' && ch <= b'9', "${context}: invalid ASCII digit")
        let digit = Int64(ch - b'0')
        shardRequire(acc <= (Int64.Max - digit) / 10, "${context}: integer overflow")
        acc = acc * 10 + digit
    }
    acc
}

private func parseCanonicalPositiveInt(bytes: Array<Byte>, start: Int64, end: Int64, context: String): Int64 {
    let value = parseCanonicalNonNegativeInt(bytes, start, end, context)
    shardRequire(value >= 1, "${context}: expected integer >= 1, got ${value}")
    value
}

private func validatePortablePath(path: String, context: String): Unit {
    shardRequire(path.size <= MAX_PORTABLE_PATH_LENGTH && safeSourceRepositoryPath(path),
        "${context}: invalid portable path '${path}'")
}

private func checkRangeOrder(
    sl: Int64, sc: Int64, sb: Int64,
    el: Int64, ec: Int64, eb: Int64,
    context: String
): Unit {
    shardRequire(sl >= 1 && sc >= 1 && sb >= 0, "${context}: invalid start position ${sl}:${sc}:${sb}")
    shardRequire(el >= 1 && ec >= 1 && eb >= 0, "${context}: invalid end position ${el}:${ec}:${eb}")
    let ordered = (sl < el) || (sl == el && (sc < ec || (sc == ec && sb <= eb)))
    shardRequire(ordered, "${context}: range start > end")
}

private func validateSemanticFields(obj: JsonObject, context: String): Unit {
    let kind = requireString(obj.get("kind").getOrThrow(), "${context}.kind")
    shardRequire(!kind.isEmpty(), "${context}.kind: must be non-empty")
    let _ = requireString(obj.get("spelling").getOrThrow(), "${context}.spelling")
    let _ = requireBool(obj.get("nullable").getOrThrow(), "${context}.nullable")
    let state = requireString(obj.get("semanticState").getOrThrow(), "${context}.semanticState")
    shardRequire(!state.isEmpty(), "${context}.semanticState: must be non-empty")
    let canonicalNode = obj.get("semanticCanonical").getOrThrow()
    if (!canonicalNode.isNull) {
        let canonicalText = requireString(canonicalNode, "${context}.semanticCanonical")
        shardRequire(!canonicalText.trimAscii().isEmpty(), "${context}.semanticCanonical: must contain non-whitespace")
    }
    let providerNode = obj.get("semanticProvider").getOrThrow()
    if (!providerNode.isNull) {
        let providerText = requireString(providerNode, "${context}.semanticProvider")
        shardRequire(!providerText.isEmpty(), "${context}.semanticProvider: must be non-empty")
    }
    if (state == "unavailable") {
        shardRequire(canonicalNode.isNull && providerNode.isNull,
            "${context}: unavailable semanticState requires null semanticCanonical and semanticProvider")
    } else {
        shardRequire(!providerNode.isNull, "${context}: non-unavailable semanticState requires semanticProvider")
        if (state == "resolved") {
            shardRequire(!canonicalNode.isNull, "${context}: resolved semanticState requires semanticCanonical")
        }
    }
    let nav = obj.get("navigation").getOrThrow()
    if (!nav.isNull) {
        let validNav = match (nav.kind()) {
            case JsonKind.Object | JsonKind.Array => true
            case _ => false
        }
        shardRequire(validNav, "${context}.navigation: expected object, array, or null")
    }
}

private func findByte(bytes: Array<Byte>, target: Byte, start: Int64): Int64 {
    for (i in start..bytes.size) {
        if (bytes[i] == target) { return i }
    }
    -1
}

private func decodeSignatureWithBudget(value: JsonObject, steps: Array<Int64>, limit: Int64): JsonObject {
    requireExactKeys(value, ["state", "encoded"], "compactSignature")
    let state = requireString(value.get("state").getOrThrow(), "compactSignature.state")
    let encoded = requireString(value.get("encoded").getOrThrow(), "compactSignature.encoded")
    let tokens = JsonArray()
    if (state == "unavailable") {
        shardRequire(encoded.isEmpty(), "compactSignature: unavailable state requires empty encoded string")
        let out = JsonObject()
        out.put("state", JsonNode.string("unavailable"))
        out.put("tokens", tokens)
        return out
    }
    shardRequire(state == "available", "compactSignature.state: invalid state '${state}'")
    shardRequire(!encoded.isEmpty(), "compactSignature: available state requires non-empty encoded string")

    let raw = encoded.toArray()
    let n = raw.size
    var i: Int64 = 0
    while (i < n) {
        steps[0] += 1
        shardRequire(steps[0] <= limit, "signature expansion step budget exceeded")
        let prefix = raw[i]
        if (prefix == b'@') {
            var j = findByte(raw, b' ', i + 1)
            if (j == -1) { j = n }
            let idx = parseCanonicalNonNegativeInt(raw, i + 1, j, "compactSignature.vocabIndex")
            shardRequire(idx >= 0 && idx < STATIC_CORE_V1.size, "compactSignature: vocab index out of bounds: ${idx}")
            tokens.add(JsonNode.string(STATIC_CORE_V1[idx]))
            if (j < n) {
                i = j + 1
                shardRequire(i < n, "compactSignature: trailing space forbidden")
            } else {
                i = n
            }
        } else if (prefix == b'=') {
            let colon = findByte(raw, b':', i + 1)
            shardRequire(colon != -1, "compactSignature: malformed literal token at byte ${i}")
            let length = parseCanonicalPositiveInt(raw, i + 1, colon, "compactSignature.literalLength")
            let tokStart = colon + 1
            shardRequire(length <= n - tokStart, "compactSignature: literal token truncated at byte ${i}")
            let tok = try {
                String.fromUtf8(raw.slice(tokStart, length))
            } catch (_: Exception) {
                shardRequire(false, "compactSignature: invalid UTF-8 literal token at byte ${i}")
                ""
            }
            shardRequire(!STATIC_CORE_V1_INDEX.contains(tok), "non-canonical vocabulary literal")
            shardRequire(tok.size == length, "compactSignature: literal token byte length mismatch")
            tokens.add(JsonNode.string(tok))
            i = tokStart + length
            if (i < n) {
                shardRequire(raw[i] == b' ', "compactSignature: expected space delimiter at byte ${i}")
                i += 1
                shardRequire(i < n, "compactSignature: trailing space forbidden")
            }
        } else {
            shardRequire(false, "compactSignature: invalid token prefix at byte ${i}")
        }
    }
    shardRequire(tokens.size() > 0, "compactSignature: available state produced no tokens")
    let out = JsonObject()
    out.put("state", JsonNode.string("available"))
    out.put("tokens", tokens)
    out
}

internal func signatureVocabulary(): JsonObject {
    let out = JsonObject()
    out.put("schemaVersion", JsonNode.string("cjdoc.doc-ir-sig-vocab/23"))
    out.put("policy", JsonNode.string("static-core-v1"))
    out.put("tokens", putStrings(STATIC_CORE_V1))
    out
}

internal func encodeSignature(value: JsonObject): JsonObject {
    requireExactKeys(value, ["state", "tokens"], "signature")
    let state = requireString(value.get("state").getOrThrow(), "signature.state")
    let tokens = requireArray(value.get("tokens").getOrThrow(), "signature.tokens")
    let out = JsonObject()
    if (state == "unavailable") {
        shardRequire(tokens.size() == 0, "signature: unavailable state requires empty tokens")
        out.put("state", JsonNode.string("unavailable"))
        out.put("encoded", JsonNode.string(""))
        return out
    }
    shardRequire(state == "available", "signature.state: invalid state '${state}'")
    shardRequire(tokens.size() > 0, "signature: available state requires non-empty tokens")
    let builder = StringBuilder()
    for (i in 0..tokens.size()) {
        if (i > 0) { builder.append(" ") }
        let tok = requireString(tokens.get(i).getOrThrow(), "signature.tokens[${i}]")
        shardRequire(!tok.isEmpty(), "signature.tokens[${i}]: token must be non-empty")
        match (STATIC_CORE_V1_INDEX.get(tok)) {
            case Some(idx) =>
                builder.append("@")
                builder.append(idx)
            case None =>
                builder.append("=")
                builder.append(tok.size)
                builder.append(":")
                builder.append(tok)
        }
    }
    out.put("state", JsonNode.string("available"))
    out.put("encoded", JsonNode.string(builder.toString()))
    out
}

internal func decodeSignature(value: JsonObject): JsonObject {
    decodeSignatureWithBudget(value, [0], MAX_EXPANSION_STEPS_PER_SHARD)
}

internal class LocalFiles {
    internal let paths: ArrayList<String> = ArrayList<String>()
    private let pathIndex: HashMap<String, Int64> = HashMap<String, Int64>()

    private func intern(path: String, context: String): Int64 {
        validatePortablePath(path, context)
        match (pathIndex.get(path)) {
            case Some(idx) => idx
            case None =>
                shardRequire(paths.size < MAX_LOCAL_FILES, "localFiles exceeds max items ${MAX_LOCAL_FILES}")
                let idx = paths.size
                paths.add(path)
                pathIndex.add(path, idx)
                idx
        }
    }

    private func formatRange(
        path: String,
        sl: Int64, sc: Int64, sb: Int64,
        el: Int64, ec: Int64, eb: Int64,
        context: String
    ): JsonNode {
        checkRangeOrder(sl, sc, sb, el, ec, eb, context)
        let fid = intern(path, "${context}.path")
        JsonNode.string("${fid}:${sl}:${sc}:${sb}-${el}:${ec}:${eb}")
    }

    internal func encode(source: JsonNode): JsonNode {
        if (source.isNull) { return JsonNode.nullValue }
        let obj = requireObject(source, "source")
        requireExactKeys(obj, ["path", "start", "end"], "source")
        let path = requireString(obj.get("path").getOrThrow(), "source.path")
        let start = requireObject(obj.get("start").getOrThrow(), "source.start")
        let end = requireObject(obj.get("end").getOrThrow(), "source.end")
        requireExactKeys(start, ["line", "column", "byteOffset"], "source.start")
        requireExactKeys(end, ["line", "column", "byteOffset"], "source.end")
        formatRange(
            path,
            requireInt64(start.get("line").getOrThrow(), "source.start.line"),
            requireInt64(start.get("column").getOrThrow(), "source.start.column"),
            requireInt64(start.get("byteOffset").getOrThrow(), "source.start.byteOffset"),
            requireInt64(end.get("line").getOrThrow(), "source.end.line"),
            requireInt64(end.get("column").getOrThrow(), "source.end.column"),
            requireInt64(end.get("byteOffset").getOrThrow(), "source.end.byteOffset"),
            "source"
        )
    }

    internal func encodeFlat(row: JsonObject): JsonNode {
        formatRange(
            requireString(row.get("path").getOrThrow(), "flatSource.path"),
            requireInt64(row.get("startLine").getOrThrow(), "flatSource.startLine"),
            requireInt64(row.get("startColumn").getOrThrow(), "flatSource.startColumn"),
            requireInt64(row.get("startByte").getOrThrow(), "flatSource.startByte"),
            requireInt64(row.get("endLine").getOrThrow(), "flatSource.endLine"),
            requireInt64(row.get("endColumn").getOrThrow(), "flatSource.endColumn"),
            requireInt64(row.get("endByte").getOrThrow(), "flatSource.endByte"),
            "flatSource"
        )
    }

    internal func markdown(node: JsonNode): JsonNode {
        rewriteMarkdown(node, 0)
    }

    private func rewriteMarkdown(node: JsonNode, depth: Int64): JsonNode {
        shardRequire(depth <= MAX_MARKDOWN_DEPTH, "markdown depth ${depth} exceeds maxMarkdownDepth=${MAX_MARKDOWN_DEPTH}")
        let obj = requireObject(node, "markdown")
        match (obj.get("source")) {
            case Some(src) => obj.put("source", encode(src))
            case None => ()
        }
        match (obj.get("children")) {
            case Some(childNode) =>
                let children = requireArray(childNode, "markdown.children")
                for (i in 0..children.size()) {
                    children.set(i, rewriteMarkdown(children.get(i).getOrThrow(), depth + 1))
                }
            case None => ()
        }
        node
    }
}

internal class StoredFiles {
    private let paths: Array<String>

    internal init(shard: JsonObject) {
        shardRequire(shard.contains("localFiles"), "shard missing required 'localFiles'")
        let arr = requireArray(shard.get("localFiles").getOrThrow(), "localFiles")
        shardRequire(arr.size() <= MAX_LOCAL_FILES, "localFiles exceeds max items ${MAX_LOCAL_FILES}")
        let seen = HashSet<String>(arr.size())
        let list = ArrayList<String>(arr.size())
        for (i in 0..arr.size()) {
            let path = requireString(arr.get(i).getOrThrow(), "localFiles[${i}]")
            validatePortablePath(path, "localFiles[${i}]")
            shardRequire(seen.add(path), "localFiles[${i}]: duplicate path '${path}'")
            list.add(path)
        }
        this.paths = list.toArray()
    }

    private func parseRange(text: String): (String, Int64, Int64, Int64, Int64, Int64, Int64) {
        let bytes = text.toArray()
        let c1 = findByte(bytes, b':', 0)
        shardRequire(c1 != -1, "compactRange: malformed range '${text}'")
        let c2 = findByte(bytes, b':', c1 + 1)
        shardRequire(c2 != -1, "compactRange: malformed range '${text}'")
        let c3 = findByte(bytes, b':', c2 + 1)
        shardRequire(c3 != -1, "compactRange: malformed range '${text}'")
        let dash = findByte(bytes, b'-', c3 + 1)
        shardRequire(dash != -1, "compactRange: malformed range '${text}'")
        let c4 = findByte(bytes, b':', dash + 1)
        shardRequire(c4 != -1, "compactRange: malformed range '${text}'")
        let c5 = findByte(bytes, b':', c4 + 1)
        shardRequire(c5 != -1, "compactRange: malformed range '${text}'")
        let fid = parseCanonicalNonNegativeInt(bytes, 0, c1, "compactRange.fileId")
        shardRequire(fid >= 0 && fid < paths.size, "compactRange: localFiles index out of bounds: ${fid}")
        let sl = parseCanonicalPositiveInt(bytes, c1 + 1, c2, "compactRange.start.line")
        let sc = parseCanonicalPositiveInt(bytes, c2 + 1, c3, "compactRange.start.column")
        let sb = parseCanonicalNonNegativeInt(bytes, c3 + 1, dash, "compactRange.start.byteOffset")
        let el = parseCanonicalPositiveInt(bytes, dash + 1, c4, "compactRange.end.line")
        let ec = parseCanonicalPositiveInt(bytes, c4 + 1, c5, "compactRange.end.column")
        let eb = parseCanonicalNonNegativeInt(bytes, c5 + 1, bytes.size, "compactRange.end.byteOffset")
        checkRangeOrder(sl, sc, sb, el, ec, eb, "compactRange")
        (paths[fid], sl, sc, sb, el, ec, eb)
    }

    internal func decode(source: JsonNode): JsonNode {
        if (source.isNull) { return JsonNode.nullValue }
        let (path, sl, sc, sb, el, ec, eb) = parseRange(requireString(source, "source"))
        let start = JsonObject()
        start.put("line", JsonNode.int64(sl))
        start.put("column", JsonNode.int64(sc))
        start.put("byteOffset", JsonNode.int64(sb))
        let end = JsonObject()
        end.put("line", JsonNode.int64(el))
        end.put("column", JsonNode.int64(ec))
        end.put("byteOffset", JsonNode.int64(eb))
        let out = JsonObject()
        out.put("path", JsonNode.string(path))
        out.put("start", start)
        out.put("end", end)
        out
    }

    internal func decodeFlat(row: JsonObject, source: JsonNode): Unit {
        let (path, sl, sc, sb, el, ec, eb) = parseRange(requireString(source, "source"))
        row.put("path", JsonNode.string(path))
        row.put("startLine", JsonNode.int64(sl))
        row.put("startColumn", JsonNode.int64(sc))
        row.put("startByte", JsonNode.int64(sb))
        row.put("endLine", JsonNode.int64(el))
        row.put("endColumn", JsonNode.int64(ec))
        row.put("endByte", JsonNode.int64(eb))
    }

    internal func markdown(node: JsonNode): JsonNode {
        rewriteMarkdown(node, 0)
    }

    private func rewriteMarkdown(node: JsonNode, depth: Int64): JsonNode {
        shardRequire(depth <= MAX_MARKDOWN_DEPTH, "markdown depth ${depth} exceeds maxMarkdownDepth=${MAX_MARKDOWN_DEPTH}")
        let obj = requireObject(node, "markdown")
        match (obj.get("source")) {
            case Some(src) => obj.put("source", decode(src))
            case None => ()
        }
        match (obj.get("children")) {
            case Some(childNode) =>
                let children = requireArray(childNode, "markdown.children")
                for (i in 0..children.size()) {
                    children.set(i, rewriteMarkdown(children.get(i).getOrThrow(), depth + 1))
                }
            case None => ()
        }
        node
    }
}

internal class LocalTypes {
    internal let nodes: JsonArray = JsonArray()
    private let nodeIndex: HashMap<String, Int64> = HashMap<String, Int64>()

    internal func intern(typeRef: JsonNode): JsonNode {
        JsonNode.int64(internAt(typeRef, 0))
    }

    private func internAt(typeRef: JsonNode, depth: Int64): Int64 {
        shardRequire(depth <= MAX_TYPE_DEPTH, "type depth ${depth} exceeds maxTypeDepth=${MAX_TYPE_DEPTH}")
        let obj = requireObject(typeRef, "typeRef")
        requireExactKeys(obj, FULL_TYPE_KEYS, "typeRef")
        validateSemanticFields(obj, "typeRef")
        let args = requireArray(obj.get("arguments").getOrThrow(), "typeRef.arguments")
        shardRequire(args.size() <= MAX_TYPE_ARGUMENTS, "typeRef.arguments exceeds max items ${MAX_TYPE_ARGUMENTS}")
        let argIds = JsonArray()
        for (i in 0..args.size()) {
            argIds.add(JsonNode.int64(internAt(args.get(i).getOrThrow(), depth + 1)))
        }
        let indexed = JsonObject()
        indexed.put("kind", obj.get("kind").getOrThrow())
        indexed.put("spelling", obj.get("spelling").getOrThrow())
        indexed.put("nullable", obj.get("nullable").getOrThrow())
        indexed.put("argumentIds", argIds)
        indexed.put("semanticState", obj.get("semanticState").getOrThrow())
        indexed.put("semanticCanonical", obj.get("semanticCanonical").getOrThrow())
        indexed.put("semanticProvider", obj.get("semanticProvider").getOrThrow())
        indexed.put("navigation", obj.get("navigation").getOrThrow())
        let key = canonical(indexed)
        match (nodeIndex.get(key)) {
            case Some(idx) => idx
            case None =>
                shardRequire(nodes.size() < MAX_LOCAL_TYPES, "localTypes exceeds max items ${MAX_LOCAL_TYPES}")
                let idx = nodes.size()
                nodes.add(indexed)
                nodeIndex.add(key, idx)
                idx
        }
    }
}

internal class StoredTypes {
    private let nodes: Array<JsonObject>
    private let expansionSteps: Array<Int64> = [0]
    private let stepLimit: Int64
    private let querySteps: Array<Int64>
    private let queryStepLimit: Int64

    internal init(shard: JsonObject, stepLimit!: Int64 = MAX_EXPANSION_STEPS_PER_SHARD,
        querySteps!: Array<Int64> = [0], queryStepLimit!: Int64 = MAX_EXPANSION_STEPS_PER_SHARD) {
        this.stepLimit = stepLimit
        this.querySteps = querySteps
        this.queryStepLimit = queryStepLimit
        shardRequire(shard.contains("localTypes"), "shard missing required 'localTypes'")
        let arr = requireArray(shard.get("localTypes").getOrThrow(), "localTypes")
        shardRequire(arr.size() <= MAX_LOCAL_TYPES, "localTypes exceeds max items ${MAX_LOCAL_TYPES}")
        let list = ArrayList<JsonObject>(arr.size())
        for (idx in 0..arr.size()) {
            let ctx = "localTypes[${idx}]"
            let obj = requireObject(arr.get(idx).getOrThrow(), ctx)
            requireExactKeys(obj, INDEXED_TYPE_KEYS, ctx)
            validateSemanticFields(obj, ctx)
            let argIds = requireArray(obj.get("argumentIds").getOrThrow(), "${ctx}.argumentIds")
            shardRequire(argIds.size() <= MAX_TYPE_ARGUMENTS, "${ctx}.argumentIds exceeds max items ${MAX_TYPE_ARGUMENTS}")
            for (k in 0..argIds.size()) {
                let aid = requireInt64(argIds.get(k).getOrThrow(), "${ctx}.argumentIds[${k}]")
                shardRequire(aid >= 0 && aid < idx,
                    "localTypes topological order violated: node ${idx} references ${aid}")
            }
            list.add(obj)
        }
        this.nodes = list.toArray()
    }

    internal func expand(id: JsonNode): JsonNode {
        expandAt(requireInt64(id, "typeId"), 0)
    }

    internal func collectNavigationTargets(id: JsonNode, out: ArrayList<String>,
        visited: HashSet<Int64>, docSets: HashSet<String>, deps: HashSet<String>): Unit {
        let tid = requireInt64(id, "typeId")
        collectNavAt(tid, out, visited, docSets, deps)
    }

    private func collectNavAt(tid: Int64, out: ArrayList<String>, visited: HashSet<Int64>,
        docSets: HashSet<String>, deps: HashSet<String>): Unit {
        shardRequire(tid >= 0 && tid < nodes.size, "typeId out of range: ${tid}")
        if (!visited.add(tid)) { return }
        let node = nodes[tid]
        let nav = node.get("navigation").getOrThrow()
        if (nav.kind() == JsonKind.Object) {
            let navObj = nav.asObject()
            let state = navObj.get("state").getOrDefault({ => JsonNode.nullValue })
            let docSetId = navObj.get("documentSetId").getOrDefault({ => JsonNode.nullValue })
            if (docSetId.kind() == JsonKind.String && !docSetId.asString().isEmpty()) {
                let _ = docSets.add(docSetId.asString())
            }
            let depId = navObj.get("dependencyInstanceId").getOrDefault({ => JsonNode.nullValue })
            if (depId.kind() == JsonKind.String && !depId.asString().isEmpty()) {
                let _ = deps.add(depId.asString())
            }
            let isLocal = state.kind() == JsonKind.String && state.asString() == "resolved" &&
                (docSetId.kind() == JsonKind.Null || (docSetId.kind() == JsonKind.String && docSetId.asString().isEmpty()))
            if (isLocal) {
                let symKey = navObj.get("symbolKey").getOrDefault({ => JsonNode.nullValue })
                if (symKey.kind() == JsonKind.String && !symKey.asString().isEmpty()) {
                    out.add(symKey.asString())
                }
            }
        }
        let argIds = node.get("argumentIds").getOrThrow().asArray()
        for (i in 0..argIds.size()) {
            let aid = argIds.get(i).getOrThrow().asInt64()
            shardRequire(aid >= 0 && aid < tid, "localTypes topological order violated: ${aid} >= ${tid}")
            collectNavAt(aid, out, visited, docSets, deps)
        }
    }

    internal func consumeSignature(value: JsonObject): JsonObject {
        let before = expansionSteps[0]
        let result = decodeSignatureWithBudget(value, expansionSteps, stepLimit)
        let delta = expansionSteps[0] - before
        querySteps[0] += delta
        shardRequire(querySteps[0] <= queryStepLimit,
            "query expansion step budget exceeded (${querySteps[0]} > ${queryStepLimit})")
        result
    }

    private func expandAt(tid: Int64, depth: Int64): JsonNode {
        expansionSteps[0] += 1
        querySteps[0] += 1
        shardRequire(depth <= MAX_TYPE_DEPTH, "type expansion depth ${depth} exceeds maxTypeDepth=${MAX_TYPE_DEPTH}")
        shardRequire(expansionSteps[0] <= stepLimit,
            "type expansion step budget exceeded (${expansionSteps[0]} > ${stepLimit})")
        shardRequire(querySteps[0] <= queryStepLimit,
            "query expansion step budget exceeded (${querySteps[0]} > ${queryStepLimit})")
        shardRequire(tid >= 0 && tid < nodes.size, "typeId out of range: ${tid}")
        let node = nodes[tid]
        let argIds = node.get("argumentIds").getOrThrow().asArray()
        let args = JsonArray()
        for (i in 0..argIds.size()) {
            let aid = argIds.get(i).getOrThrow().asInt64()
            shardRequire(aid >= 0 && aid < tid, "localTypes topological order violated: ${aid} >= ${tid}")
            args.add(expandAt(aid, depth + 1))
        }
        let nav = node.get("navigation").getOrThrow()
        let out = JsonObject()
        out.put("kind", node.get("kind").getOrThrow())
        out.put("spelling", node.get("spelling").getOrThrow())
        out.put("nullable", node.get("nullable").getOrThrow())
        out.put("arguments", args)
        out.put("semanticState", node.get("semanticState").getOrThrow())
        out.put("semanticCanonical", node.get("semanticCanonical").getOrThrow())
        out.put("semanticProvider", node.get("semanticProvider").getOrThrow())
        out.put("navigation", if (nav.isNull) { JsonNode.nullValue } else { nav.deepCopy() })
        out
    }
}
