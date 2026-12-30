protected package cjdoc.storage

import cjdoc.storage.wire.{shardRequire, parseStored, canonical, optionalText}
import cjdoc.digest.Sha256Digest
import cjdoc.model.*
import cjdoc.render.codec.{decodeAssetBase64, encodeDocIrParts}
import cjdoc.render.foundation.{RenderArtifactStore, RenderResourceLimitException}
import std.collection.*
import std.sort.*
import yjson.*

internal let JSON_SHARD_LIMIT: Int64 = 8 * 1024 * 1024
// The global index is the one high-cardinality singleton; package shards stay at 8 MiB.
internal let SYMBOL_INDEX_LIMIT: Int64 = 32 * 1024 * 1024
internal let BUNDLE_LIMIT: Int64 = 2147483648

private func bundleBudgets(): JsonObject {
    let result = JsonObject()
    for ((key, value) in [("maxTotalBytes", BUNDLE_LIMIT), ("maxShardCount", 65536),
        ("maxShardObjects", 262144), ("maxShardArrayItems", 524288), ("maxAssetBytes", DOC_IR_MAX_ASSET_BYTES),
        ("maxTotalAssetBytes", DOC_IR_MAX_TOTAL_ASSET_BYTES), ("maxExpansionStepsPerShard", 1048576),
        ("maxExpansionStepsPerQuery", 4194304), ("maxTypeDepth", DOC_IR_MAX_TYPE_DEPTH),
        ("maxMarkdownDepth", DOC_IR_MAX_MARKDOWN_DEPTH)]) {
        result.put(key, JsonNode.int64(value))
    }
    result
}

private func bundleSummary(doc: DocumentationSet, total: Int64): JsonObject {
    let summary = JsonObject()
    for ((key, value) in [("moduleCount", doc.modules.size), ("packageCount", doc.packages.size),
        ("fileCount", doc.files.size), ("declarationCount", doc.declarations.size),
        ("diagnosticCount", doc.diagnostics.size), ("assetCount", doc.assets.size), ("totalShardBytes", total)]) {
        summary.put(key, JsonNode.int64(value))
    }
    summary
}

internal class BundleWriter {
    private let store: RenderArtifactStore
    private let records = HashMap<String, JsonObject>()
    private var total: Int64 = 0
    private var shardLimit = JSON_SHARD_LIMIT

    init(store: RenderArtifactStore) { this.store = store }

    private func register(role: String, path: String, version: JsonNode, count: Int64, size: Int64,
        digest: String, moduleId!: ?String = None, packageName!: ?String = None,
        bucket!: ?Int64 = None, language!: ?String = None): Unit {
        shardRequire(!records.contains(path), "duplicate output ${path}")
        if (records.size >= 65536 || size > BUNDLE_LIMIT - total) {
            throw RenderResourceLimitException("Doc IR bundle capacity exceeded")
        }
        let record = JsonObject()
        record.put("role", JsonNode.string(role))
        record.put("path", JsonNode.string(path))
        record.put("schemaVersion", version)
        record.put("bytes", JsonNode.int64(size))
        record.put("sha256", JsonNode.string("sha256:" + digest))
        record.put("entryCount", JsonNode.int64(count))
        record.put("moduleId", optionalText(moduleId))
        record.put("packageName", optionalText(packageName))
        record.put("language", optionalText(language))
        record.put("bucket", match (bucket) { case None => JsonNode.nullValue case Some(id) => JsonNode.int64(id) })
        record.put("extensionId", JsonNode.nullValue)
        records[path] = record
        total += size
    }

    func emit(role: String, path: String, payload: JsonObject, count: Int64,
        moduleId!: ?String = None, packageName!: ?String = None, bucket!: ?Int64 = None,
        language!: ?String = None): Unit {
        let text = canonical(payload, newline: true)
        let limit = if (role == "symbol_index") { SYMBOL_INDEX_LIMIT } else { JSON_SHARD_LIMIT }
        if (text.size > shardLimit) { shardLimit = limit }
        if (text.size > limit) {
            throw RenderResourceLimitException("Doc IR shard ${path} exceeds ${limit} bytes")
        }
        register(role, path, payload.get("schemaVersion").getOrThrow(), count, text.size,
            Sha256Digest.digest(text), moduleId: moduleId, packageName: packageName, bucket: bucket, language: language)
        let _ = store.addText("doc-ir/" + path, "application/json", text)
    }

    func emitAssets(doc: DocumentationSet): Unit {
        let assets = JsonArray()
        for (asset in doc.assets) {
            let bytes = decodeAssetBase64(asset.base64)
            let digest = Sha256Digest.digestBytes(bytes)
            shardRequire(asset.id == "sha256-" + digest, "invalid asset digest")
            let path = "assets/blobs/" + digest
            register("asset_blob", path, JsonNode.nullValue, 1, bytes.size, digest)
            let _ = store.addOwnedBytes("doc-ir/" + path, asset.mediaType, bytes)
            let item = JsonObject()
            item.put("id", JsonNode.string(asset.id))
            item.put("mediaType", JsonNode.string(asset.mediaType))
            item.put("sourcePath", JsonNode.string(asset.sourcePath))
            item.put("blobPath", JsonNode.string(path))
            assets.add(item)
        }
        let index = JsonObject()
        index.put("schemaVersion", JsonNode.string("cjdoc.doc-ir-assets/23"))
        index.put("assets", assets)
        emit("assets_index", "assets/index.json", index, assets.size())
    }

    func finish(documentation: DocumentationSet, header: JsonObject): Unit {
        let manifest = JsonObject()
        manifest.put("schemaVersion", JsonNode.string("cjdoc.doc-ir-manifest/23"))
        for (key in ["generator", "status", "apiCollectionState", "documentationRevision", "project",
            "configuration", "providers"]) { manifest.put(key, header.get(key).getOrThrow()) }
        let policy = JsonObject()
        policy.put("keyScheme", JsonNode.string("sha256-module-package-16hex"))
        policy.put("bucketAlgorithm", JsonNode.string("sha256-symbol-id-u16be-mod"))
        policy.put("targetShardBytes", JsonNode.int64(2097152))
        policy.put("maxShardBytes", JsonNode.int64(shardLimit))
        manifest.put("shardingPolicy", policy)
        manifest.put("budgets", bundleBudgets())
        manifest.put("summary", bundleSummary(documentation, total))
        let languages = JsonObject()
        let options = header.get("languageOptions").getOrDefault({ => JsonNode.nullValue })
        if (!options.isNull) { options.asObject().put("fallback", JsonArray()) }
        languages.put("languageOptions", options)
        languages.put("readingLanguage", header.get("readingLanguage").getOrDefault({ => JsonNode.nullValue }))
        manifest.put("languages", languages)
        let paths = ArrayList<String>()
        for ((path, _) in records) { paths.add(path) }
        sort(paths)
        let shards = JsonArray()
        for (path in paths) { shards.add(records[path]) }
        manifest.put("shards", shards)
        manifest.put("extensions", JsonArray())
        let text = canonical(manifest, newline: true)
        if (text.size > JSON_SHARD_LIMIT) { throw RenderResourceLimitException("Doc IR manifest too large") }
        let _ = store.addText("doc-ir/manifest.json", "application/json", text)
    }
}

protected func appendDocIrBundle(store: RenderArtifactStore, documentation: DocumentationSet): Unit {
    let header = parseStored(String.join(encodeDocIrParts(documentation, publicationBody: true,
        bundleHeader: true), delimiter: "")).asObject()
    let writer = BundleWriter(store)
    writeBundleContents(writer, documentation, header)
    writer.emitAssets(documentation)
    writer.finish(documentation, header)
}
