protected package cjdoc.storage

import cjdoc.storage.wire.{shardRequire, parseStored, canonical}
import cjdoc.digest.Sha256Digest
import cjdoc.filesystem.{ensureNoSymbolicLinkAncestors, ensureRegularNonSymlink, readFileBounded,
    readFileBoundedWithinExpected, safeSourceRepositoryPath}
import cjdoc.model.*
import cjdoc.render.codec.{DOC_IR_CODEC_MAX_NESTING_DEPTH, DOC_IR_SCHEMA_MAX_WORK, DOC_IR_SCHEMA_MAX_REGEX_STEPS}
import cjdoc.schema_data.docIrShardSchema
import std.collection.*
import std.fs.*
import yjson.*
import yjson_algorithms.*

@When[os != "Windows"]
private func readMember(root: Path, path: String, size: Int64): Array<Byte> {
    readFileBoundedWithinExpected(root, path, size, size)
}

@When[os == "Windows"]
private func readMember(root: Path, path: String, size: Int64): Array<Byte> {
    var file = root
    for (part in path.split("/")) {
        file = file.join(part)
    }
    ensureNoSymbolicLinkAncestors(file, "Doc IR member")
    ensureRegularNonSymlink(file, "Doc IR member")
    let bytes = readFileBounded(file, size)
    shardRequire(bytes.size == size && canonicalize(file).normalize().toString() == file.normalize().toString(),
        "invalid member ${path}")
    bytes
}

private func memberInt(obj: JsonObject, key: String): Int64 { obj.get(key).getOrThrow().asInt64() }
private func memberText(obj: JsonObject, key: String): String { obj.get(key).getOrThrow().asString() }

private class ShardValidator {
    private let schemas = HashMap<String, JsonSchema>()
    var objectLimit: Int64 = 262144
    var itemLimit: Int64 = 524288

    private func checkShape(node: JsonNode, remaining: Array<Int64>): Unit {
        match (node.kind()) {
            case JsonKind.Object =>
                remaining[0]--
                shardRequire(remaining[0] >= 0, "shard object budget exceeded")
                let obj = node.asObject()
                for (i in 0..obj.size()) { checkShape(obj.valueAt(i), remaining) }
            case JsonKind.Array =>
                let items = node.asArray()
                remaining[1] -= items.size()
                shardRequire(remaining[1] >= 0, "shard array item budget exceeded")
                for (i in 0..items.size()) { checkShape(items.get(i).getOrThrow(), remaining) }
            case _ => ()
        }
    }

    func parse(text: String, role: String): JsonObject {
        let node = parseStored(text)
        checkShape(node, [objectLimit, itemLimit])
        shardRequire(canonical(node, newline: true) == text, "noncanonical ${role}")
        if (!schemas.contains(role)) {
            schemas[role] = JsonSchema.parse(docIrShardSchema(role), config: JsonSchemaConfig(
                limits: JsonSchemaLimits(maxEvaluations: DOC_IR_SCHEMA_MAX_WORK,
                    maxRefResolutions: DOC_IR_SCHEMA_MAX_WORK, maxRegexSteps: DOC_IR_SCHEMA_MAX_REGEX_STEPS,
                    // Non-matching alternatives in a valid oneOf also collect violations.
                    maxErrors: 20, maxDepth: DOC_IR_CODEC_MAX_NESTING_DEPTH)))
        }
        let obj = node.asObject()
        if (role == "symbol_index") {
            // The aggregate shape pass already enforces maxItems (524288). All
            // other entry constraints are item-local; verify order and uniqueness
            // over the original array in DeclarationReplay.checkSymbols.
            let entries = obj.get("entries").getOrThrow().asArray()
            if (entries.size() > 8192) {
                validateIndex(obj, entries)
                return obj
            }
        }
        validateMember(role, node)
        obj
    }

    private func validateIndex(index: JsonObject, entries: JsonArray): Unit {
        var start: Int64 = 0
        while (start < entries.size()) {
            let chunk = JsonArray()
            while (start < entries.size() && chunk.size() < 8192) {
                chunk.add(entries.get(start).getOrThrow())
                start++
            }
            index.put("entries", chunk)
            validateMember("symbol_index", index)
        }
        index.put("entries", entries)
    }

    private func validateMember(role: String, node: JsonNode): Unit {
        let errors = schemas[role].validate(node)
        if (!errors.isEmpty()) {
            let first = errors[0]
            throw IllegalArgumentException("invalid ${role} at ${first.instancePath} (${first.schemaPath}): ${first.message}")
        }
    }
}

internal class BundleReader {
    let manifest: JsonObject
    let digest: String
    let records = HashMap<String, JsonObject>()
    private let root: Path
    private let validator = ShardValidator()
    private let consumed = HashSet<String>()
    private let directories = HashSet<String>()

    init(directory: Path, limit: Int64, expectedManifest: ?String) {
        ensureNoSymbolicLinkAncestors(directory, "Doc IR bundle")
        let info = FileInfo(directory)
        shardRequire(info.isDirectory() && !info.isSymbolicLink(), "expected bundle directory")
        root = canonicalize(directory)
        let path = root.join("manifest.json")
        ensureRegularNonSymlink(path, "Doc IR manifest")
        let size = FileInfo(path).size
        shardRequire(size > 0 && size <= JSON_SHARD_LIMIT && size <= limit, "manifest exceeds byte limit")
        let text = String.fromUtf8(readMember(root, "manifest.json", size))
        if (let Some(expected) <- expectedManifest) { shardRequire(text == expected, "manifest changed") }
        manifest = validator.parse(text, "manifest")
        digest = "sha256:" + Sha256Digest.digest(text)
        register(limit)
    }

    private func register(limit: Int64): Unit {
        let budgets = manifest.get("budgets").getOrThrow().asObject()
        validator.objectLimit = memberInt(budgets, "maxShardObjects")
        validator.itemLimit = memberInt(budgets, "maxShardArrayItems")
        let policy = manifest.get("shardingPolicy").getOrThrow().asObject()
        let declared = memberInt(policy, "maxShardBytes")
        let jsonLimit = if (declared < JSON_SHARD_LIMIT) { declared } else { JSON_SHARD_LIMIT }
        let list = manifest.get("shards").getOrThrow().asArray()
        shardRequire(list.size() <= memberInt(budgets, "maxShardCount"), "excess shard count")
        var left = memberInt(budgets, "maxTotalBytes")
        var previous = ""
        for (i in 0..list.size()) {
            let row = list.get(i).getOrThrow().asObject()
            let path = memberText(row, "path")
            shardRequire(safeSourceRepositoryPath(path) && !path.contains(":") && path != "manifest.json" &&
                previous < path, "invalid or unordered shard path ${path}")
            previous = path
            let parts = path.split("/")
            shardRequire(parts.size <= 32, "too many directory levels")
            var prefix = ""
            for (j in 0..(parts.size - 1)) {
                prefix += parts[j] + "/"
                let _ = directories.add(prefix)
            }
            let cap = match (memberText(row, "role")) {
                case "asset_blob" => DOC_IR_MAX_ASSET_BYTES
                case "symbol_index" => if (declared < SYMBOL_INDEX_LIMIT) { declared } else { SYMBOL_INDEX_LIMIT }
                case _ => jsonLimit
            }
            let size = memberInt(row, "bytes")
            shardRequire(size >= 0 && size <= cap && size <= left && size <= limit, "excess bytes for ${path}")
            left -= size
            records[path] = row
        }
    }

    private func verifiedBytes(path: String, role: String, trackOnce!: Bool = true): Array<Byte> {
        shardRequire(records.contains(path), "unregistered or repeated shard ${path}")
        if (trackOnce) {
            shardRequire(consumed.add(path), "unregistered or repeated shard ${path}")
        }
        let row = records[path]
        shardRequire(memberText(row, "role") == role, "incorrect role for ${path}")
        let bytes = readMember(root, path, memberInt(row, "bytes"))
        shardRequire("sha256:" + Sha256Digest.digestBytes(bytes) == memberText(row, "sha256"), "digest mismatch ${path}")
        bytes
    }

    private func verifyAndLoad(path: String, role: String, trackOnce: Bool): JsonObject {
        let obj = validator.parse(String.fromUtf8(verifiedBytes(path, role, trackOnce: trackOnce)), role)
        let row = records[path]
        for (key in ["schemaVersion", "moduleId", "packageName", "language", "bucket"]) {
            let expected = obj.get(key).getOrDefault({ => JsonNode.nullValue })
            shardRequire(canonical(expected) == canonical(row.get(key).getOrThrow()), "${key} mismatch ${path}")
        }
        obj
    }

    func load(path: String, role: String): JsonObject { verifyAndLoad(path, role, true) }

    func loadChecked(path: String, role: String): JsonObject { verifyAndLoad(path, role, false) }

    func requireCount(path: String, count: Int64): Unit {
        shardRequire(memberInt(records[path], "entryCount") == count, "entryCount mismatch ${path}")
    }

    func blob(path: String): Array<Byte> { verifiedBytes(path, "asset_blob") }

    func blobChecked(path: String): Array<Byte> { verifiedBytes(path, "asset_blob", trackOnce: false) }

    private func inventory(prefix: String): Int64 {
        var count: Int64 = 0
        for (item in Directory.readFrom(root.join(prefix))) {
            let name = prefix + item.name
            let info = FileInfo(root.join(name))
            shardRequire(!info.isSymbolicLink(), "symlink ${name}")
            if (info.isDirectory()) {
                shardRequire(directories.contains(name + "/"), "unregistered directory ${name}")
                count += inventory(name + "/")
            } else {
                shardRequire(info.isRegular() && (name == "manifest.json" || records.contains(name)), "stray file ${name}")
                count++
            }
        }
        count
    }

    func finish(): Unit {
        for ((path, row) in records where memberText(row, "role") == "extension") {
            let _ = verifiedBytes(path, "extension")
        }
        shardRequire(consumed.size == records.size && inventory("") == records.size + 1, "incomplete bundle")
    }
}

protected func readDocIrBundle(root: Path, maxDocumentBytes!: Int64 = DOC_IR_MAX_JSON_DOCUMENT_BYTES,
    expectedManifest!: ?String = None): DocumentationSet {
    let (document, _) = verifiedDocIrBundle(root, maxDocumentBytes, expectedManifest)
    document
}

protected func verifiedDocIrBundle(root: Path, maxDocumentBytes: Int64,
    expectedManifest: ?String): (DocumentationSet, String) {
    let reader = BundleReader(root, maxDocumentBytes, expectedManifest)
    let result = decodeBundleContents(reader)
    reader.finish()
    (result, reader.digest)
}
