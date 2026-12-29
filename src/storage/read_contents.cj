protected package cjdoc.storage

import cjdoc.storage.wire.{shardRequire, canonical, shardKey, packageKey, bucketOf, bucketSuffix}
import cjdoc.digest.Sha256Digest
import cjdoc.model.*
import cjdoc.render.codec.{ShardMaterializer, decodeShardDiagnostic, encodeAssetBase64}
import std.collection.*
import std.sort.*
import yjson.*

private let HARD_MAX_ASSET_BYTES: Int64 = 16 * 1024 * 1024
private let HARD_MAX_TOTAL_ASSET_BYTES: Int64 = 64 * 1024 * 1024
internal let HARD_MAX_EXPANSION_STEPS_PER_SHARD: Int64 = 1048576

internal let FILES_TABLE_PATH = "tables/files.json"
internal let SIG_VOCAB_PATH = "tables/signature-vocab.json"
internal let MODULES_PATH = "modules/modules.json"
private let GLOBAL_DIAGNOSTICS_PATH = "diagnostics/diagnostics.json"
internal let ASSETS_INDEX_PATH = "assets/index.json"
internal let SYMBOL_INDEX_PATH = "indexes/symbols.json"
internal let PACKAGE_INDEX_PATH = "indexes/packages.json"

internal class DeclMeta {
    let moduleId: String
    let packageName: String
    let kind: String
    let declShard: String
    let bucket: ?Int64

    init(moduleId: String, packageName: String, kind: String, declShard: String, bucket: ?Int64) {
        this.moduleId = moduleId
        this.packageName = packageName
        this.kind = kind
        this.declShard = declShard
        this.bucket = bucket
    }
}

internal class CommentShardRef {
    let language: String
    let shard: String
    let moduleId: String
    let packageName: String
    let bucket: ?Int64

    init(language: String, shard: String, moduleId: String, packageName: String, bucket: ?Int64) {
        this.language = language
        this.shard = shard
        this.moduleId = moduleId
        this.packageName = packageName
        this.bucket = bucket
    }
}

internal class IndexedLocalized {
    let ordinal: Int64
    let node: JsonObject

    init(ordinal: Int64, node: JsonObject) {
        this.ordinal = ordinal
        this.node = node
    }
}

internal class ReverseEdge {
    let toSymbolId: String
    let kind: String
    let fromSymbolId: String
    let node: JsonObject

    init(toSymbolId: String, kind: String, fromSymbolId: String, node: JsonObject) {
        this.toSymbolId = toSymbolId
        this.kind = kind
        this.fromSymbolId = fromSymbolId
        this.node = node
    }
}

internal class PackageDeclShard {
    let path: String
    let bucket: ?Int64

    init(path: String, bucket: ?Int64) {
        this.path = path
        this.bucket = bucket
    }
}

internal class PackageKey {
    let moduleId: String
    let packageName: String

    init(moduleId: String, packageName: String) {
        this.moduleId = moduleId
        this.packageName = packageName
    }
}

internal func pkgMapKey(moduleId: String, packageName: String): String {
    "${moduleId}\n${packageName}"
}

internal func reqValue(obj: JsonObject, key: String): JsonNode {
    match (obj.get(key)) {
        case Some(value) => value
        case None => throw IllegalArgumentException("missing required field '${key}'")
    }
}

internal func reqObject(obj: JsonObject, key: String): JsonObject {
    let value = reqValue(obj, key)
    shardRequire(value.kind() == JsonKind.Object, "field '${key}' must be object")
    value.asObject()
}

internal func reqArray(obj: JsonObject, key: String): JsonArray {
    let value = reqValue(obj, key)
    shardRequire(value.kind() == JsonKind.Array, "field '${key}' must be array")
    value.asArray()
}

internal func reqString(obj: JsonObject, key: String): String {
    let value = reqValue(obj, key)
    shardRequire(value.kind() == JsonKind.String, "field '${key}' must be string")
    value.asString()
}

internal func reqInt64(obj: JsonObject, key: String): Int64 {
    let value = reqValue(obj, key)
    shardRequire(value.kind() == JsonKind.Number, "field '${key}' must be integer")
    value.asInt64()
}

internal func reqBool(obj: JsonObject, key: String): Bool {
    let value = reqValue(obj, key)
    shardRequire(value.kind() == JsonKind.Boolean, "field '${key}' must be boolean")
    value.asBool()
}

internal func optString(obj: JsonObject, key: String): ?String {
    match (obj.get(key)) {
        case None => None
        case Some(value) =>
            if (value.kind() == JsonKind.Null) {
                None
            } else {
                shardRequire(value.kind() == JsonKind.String, "field '${key}' must be string or null")
                Some(value.asString())
            }
    }
}

internal func optInt64(obj: JsonObject, key: String): ?Int64 {
    match (obj.get(key)) {
        case None => None
        case Some(value) =>
            if (value.kind() == JsonKind.Null) {
                None
            } else {
                shardRequire(value.kind() == JsonKind.Number, "field '${key}' must be integer or null")
                Some(value.asInt64())
            }
    }
}

internal func minInt64(a: Int64, b: Int64): Int64 {
    if (a < b) { a } else { b }
}

internal func optSame(a: ?Int64, b: ?Int64): Bool {
    match ((a, b)) {
        case (None, None) => true
        case (Some(x), Some(y)) => x == y
        case _ => false
    }
}

internal func copyWithout(obj: JsonObject, excluded: Array<String>): JsonObject {
    let out = JsonObject()
    for (index in 0..obj.size()) {
        let key = obj.nameAt(index)
        var skip = false
        for (item in excluded) {
            if (key == item) {
                skip = true
                break
            }
        }
        if (!skip) {
            out.put(key, obj.valueAt(index))
        }
    }
    out
}

private func decodeRangeObject(files: StoredFiles, source: JsonNode): JsonObject {
    let decoded = files.decode(source)
    shardRequire(decoded.kind() == JsonKind.Object, "decoded source range must be object")
    decoded.asObject()
}

internal func decodeSourceList(files: StoredFiles, raw: JsonArray): JsonArray {
    let out = JsonArray()
    for (index in 0..raw.size()) {
        let row = raw.get(index).getOrThrow().asObject()
        let copy = copyWithout(row, ["source"])
        copy.put("source", files.decode(reqValue(row, "source")))
        out.add(copy)
    }
    out
}

internal func decodeLocalizedArray(
    entries: JsonArray,
    files: StoredFiles,
    expectedLang: String,
    allowNullLang: Bool,
    path: String
): ArrayList<IndexedLocalized> {
    let out = ArrayList<IndexedLocalized>()
    for (index in 0..entries.size()) {
        let item = entries.get(index).getOrThrow().asObject()
        let lang = optString(item, "language")
        match (lang) {
            case None => shardRequire(allowNullLang, "misplaced null localizedText language in ${path}")
            case Some(value) => shardRequire(value == expectedLang, "misplaced localizedText language '${value}' in ${path}")
        }
        let ordinal = reqInt64(item, "ordinal")
        shardRequire(ordinal >= 0, "negative localizedText ordinal in ${path}")
        let decoded = copyWithout(item, ["baseTextDigest", "ordinal"])
        decoded.put("markdown", files.markdown(reqValue(item, "markdown")))
        match (item.get("source")) {
            case Some(src) =>
                if (src.kind() != JsonKind.Null) {
                    decoded.put("source", files.decode(src))
                }
            case None => ()
        }
        out.add(IndexedLocalized(ordinal, decoded))
    }
    out
}

internal func mergeLocalizedOrdinals(pairs: ArrayList<IndexedLocalized>, symbolId: String): JsonArray {
    sort(pairs, lessThan: { left, right => left.ordinal < right.ordinal }, stable: true)
    let out = JsonArray()
    for (index in 0..pairs.size) {
        shardRequire(pairs[index].ordinal == index, "${symbolId}: localizedTexts ordinals are not contiguous 0..N-1")
        out.add(pairs[index].node)
    }
    out
}

internal func decodePlainSummaryCommentEntry(entry: JsonObject, cFiles: StoredFiles): JsonObject {
    let row = JsonObject()
    row.put("rawText", reqValue(entry, "rawText"))
    row.put("plainSummary", reqValue(entry, "plainSummary"))
    row.put("defaultLanguage", reqValue(entry, "defaultLanguage"))
    row.put("fieldId", reqValue(entry, "fieldId"))
    row.put("translationState", reqValue(entry, "translationState"))
    cFiles.decodeFlat(row, reqValue(entry, "source"))
    row
}

internal func decodeFullCommentEntry(
    entry: JsonObject,
    cFiles: StoredFiles,
    lang: String,
    path: String
): (JsonObject, ArrayList<IndexedLocalized>) {
    let rawTags = reqArray(entry, "tags")
    let decTags = JsonArray()
    for (ti in 0..rawTags.size()) {
        let t = rawTags.get(ti).getOrThrow().asObject()
        let dt = copyWithout(t, [])
        match (t.get("source")) {
            case Some(src) =>
                if (src.kind() != JsonKind.Null) {
                    dt.put("source", cFiles.decode(src))
                }
            case None => ()
        }
        match (t.get("exampleMarkdown")) {
            case Some(md) => dt.put("exampleMarkdown", cFiles.markdown(md))
            case None => ()
        }
        match (t.get("descriptionMarkdown")) {
            case Some(md) => dt.put("descriptionMarkdown", cFiles.markdown(md))
            case None => ()
        }
        decTags.add(dt)
    }
    let locPairs = decodeLocalizedArray(reqArray(entry, "localizedTexts"), cFiles, lang, true, path)
    let baseObj = JsonObject()
    baseObj.put("rawText", reqValue(entry, "rawText"))
    baseObj.put("summary", reqValue(entry, "summary"))
    baseObj.put("description", reqValue(entry, "description"))
    baseObj.put("markdown", cFiles.markdown(reqValue(entry, "markdown")))
    baseObj.put("tags", decTags)
    baseObj.put("localizationScope", reqValue(entry, "localizationScope"))
    baseObj.put("defaultLanguage", reqValue(entry, "defaultLanguage"))
    baseObj.put("localizedTexts", JsonArray())
    (baseObj, locPairs)
}

private func verifyExpectedPackageCommentShards(
    actual: JsonArray,
    expected: ArrayList<CommentShardRef>,
    pkgName: String
): Unit {
    sort(expected, lessThan: { left, right =>
        left.language < right.language || (left.language == right.language && left.shard < right.shard)
    }, stable: true)
    shardRequire(actual.size() == expected.size, "commentShards count mismatch for ${pkgName}")
    for (index in 0..expected.size) {
        let item = actual.get(index).getOrThrow().asObject()
        shardRequire(reqString(item, "language") == expected[index].language, "commentShards language mismatch for ${pkgName}")
        shardRequire(reqString(item, "shard") == expected[index].shard, "commentShards path mismatch for ${pkgName}")
    }
}

// On STS 1.2.1 -O2, keep these phase methods package-visible: the private
// variant triggered collector failures on self replay under frequent GC.
// Keep schema/DOM temporaries inside the phase which consumes them. In particular,
// no comment trees or decoded declaration records survive their package.
internal class DeclarationReplay {
    let reader: BundleReader
    let maxStepsPerShard: Int64
    let materializer = ShardMaterializer(bundle: true)
    let validFilesByMod = HashMap<String, HashSet<String>>()
    let symbolModules = HashMap<String, String>()
    let pkgIndexByKey = HashMap<String, JsonObject>()
    let typeRelsBySym = HashMap<String, JsonArray>()
    let symbolRelsBySym = HashMap<String, JsonArray>()
    let baseComments = HashMap<String, JsonObject>()
    let commentRefsBySym = HashMap<String, ArrayList<CommentShardRef>>()
    let commentShardsByPkg = HashMap<String, ArrayList<CommentShardRef>>()
    let declShardsByPkg = HashMap<String, ArrayList<PackageDeclShard>>()
    let declMetaById = HashMap<String, DeclMeta>()
    let commentsByPackage = HashMap<String, ArrayList<String>>()

    init(reader: BundleReader, maxStepsPerShard: Int64) {
        this.reader = reader
        this.maxStepsPerShard = maxStepsPerShard
    }

    func readIndexes(filesArr: JsonArray): JsonArray {
        for (index in 0..filesArr.size()) {
            let entry = filesArr.get(index).getOrThrow().asObject()
            let modId = reqString(entry, "moduleId")
            let set = match (validFilesByMod.get(modId)) {
                case Some(existing) => existing
                case None =>
                    let created = HashSet<String>()
                    validFilesByMod.add(modId, created)
                    created
            }
            set.add(reqString(entry, "path"))
        }

        let symIndexObj = reader.load(SYMBOL_INDEX_PATH, "symbol_index")
        let symIndexEntries = reqArray(symIndexObj, "entries")
        reader.requireCount(SYMBOL_INDEX_PATH, symIndexEntries.size())
        for (index in 0..symIndexEntries.size()) {
            let entry = symIndexEntries.get(index).getOrThrow().asObject()
            let sid = reqString(entry, "symbolId")
            shardRequire(!symbolModules.contains(sid), "duplicate symbolId '${sid}' in symbol index")
            symbolModules.add(sid, reqString(entry, "moduleId"))
        }

        let pkgIndexObj = reader.load(PACKAGE_INDEX_PATH, "package_index")
        let pkgIndexEntries = reqArray(pkgIndexObj, "entries")
        reader.requireCount(PACKAGE_INDEX_PATH, pkgIndexEntries.size())
        for (index in 0..pkgIndexEntries.size()) {
            let entry = pkgIndexEntries.get(index).getOrThrow().asObject()
            let key = pkgMapKey(reqString(entry, "moduleId"), reqString(entry, "packageName"))
            shardRequire(!pkgIndexByKey.contains(key), "duplicate package entry in package index")
            pkgIndexByKey.add(key, entry)
        }

        symIndexEntries
    }

    func readRelations(relFwdPaths: ArrayList<String>, relRevPaths: ArrayList<String>): Unit {
        let fwdModules = HashSet<String>()
        let expectedRevByMod = HashMap<String, ArrayList<ReverseEdge>>()

        for (path in relFwdPaths) {
            let record = reader.records[path]
            let rel = reader.load(path, "relations_forward")
            let modId = reqString(rel, "moduleId")
            shardRequire(optString(record, "moduleId") == Some(modId), "forward relation module mismatch at '${path}'")
            shardRequire(path == "relations/forward/${shardKey(modId)}.json", "forward relation path mismatch at '${path}'")
            shardRequire(fwdModules.add(modId), "duplicate relations_forward shard for '${modId}'")

            let relTypes = StoredTypes(rel, stepLimit: maxStepsPerShard)
            let typeEdges = reqArray(rel, "typeEdges")
            let symbolEdges = reqArray(rel, "symbolEdges")
            reader.requireCount(path, typeEdges.size() + symbolEdges.size())

            for (index in 0..typeEdges.size()) {
                let te = typeEdges.get(index).getOrThrow().asObject()
                let fromId = reqString(te, "fromSymbolId")
                shardRequire(symbolModules.get(fromId) == Some(modId), "unknown or misplaced relation source '${fromId}'")
                let target = relTypes.expand(reqValue(te, "targetTypeId"))
                let item = JsonObject()
                item.put("kind", reqValue(te, "kind"))
                item.put("target", target)
                let list = match (typeRelsBySym.get(fromId)) {
                    case Some(existing) => existing
                    case None =>
                        let created = JsonArray()
                        typeRelsBySym.add(fromId, created)
                        created
                }
                list.add(item)
            }

            let revList = ArrayList<ReverseEdge>()
            for (index in 0..symbolEdges.size()) {
                let se = symbolEdges.get(index).getOrThrow().asObject()
                let fromId = reqString(se, "fromSymbolId")
                shardRequire(symbolModules.get(fromId) == Some(modId), "unknown or misplaced relation source '${fromId}'")
                let targetId = optString(se, "targetSymbolId")
                match (targetId) {
                    case Some(tid) => shardRequire(symbolModules.contains(tid), "unknown relation target '${tid}'")
                    case None => ()
                }
                let item = JsonObject()
                item.put("kind", reqValue(se, "kind"))
                item.put("targetDisplay", reqValue(se, "targetDisplay"))
                item.put("state", reqValue(se, "bindingState"))
                item.put("targetSymbolId", reqValue(se, "targetSymbolId"))
                let list = match (symbolRelsBySym.get(fromId)) {
                    case Some(existing) => existing
                    case None =>
                        let created = JsonArray()
                        symbolRelsBySym.add(fromId, created)
                        created
                }
                list.add(item)
                match (targetId) {
                    case Some(tid) =>
                        let revObj = JsonObject()
                        revObj.put("toSymbolId", JsonNode.string(tid))
                        revObj.put("kind", reqValue(se, "kind"))
                        revObj.put("fromSymbolId", JsonNode.string(fromId))
                        revObj.put("bindingState", reqValue(se, "bindingState"))
                        revObj.put("sourceEvidence", reqValue(se, "sourceEvidence"))
                        revObj.put("semanticState", reqValue(se, "semanticState"))
                        revList.add(ReverseEdge(tid, reqString(se, "kind"), fromId, revObj))
                    case None => ()
                }
            }
            expectedRevByMod.add(modId, revList)
        }

        let revModules = HashSet<String>()
        for (path in relRevPaths) {
            let record = reader.records[path]
            let rev = reader.load(path, "relations_reverse")
            let modId = reqString(rev, "moduleId")
            shardRequire(optString(record, "moduleId") == Some(modId), "reverse relation module mismatch at '${path}'")
            shardRequire(path == "relations/reverse/${shardKey(modId)}.json", "reverse relation path mismatch at '${path}'")
            shardRequire(revModules.add(modId), "duplicate relations_reverse shard for '${modId}'")
            let actualEdges = reqArray(rev, "symbolEdges")
            reader.requireCount(path, actualEdges.size())
            let expectedEdges = match (expectedRevByMod.get(modId)) {
                case Some(list) => list
                case None => ArrayList<ReverseEdge>()
            }
            sort(expectedEdges, lessThan: { left, right =>
                left.toSymbolId < right.toSymbolId ||
                    (left.toSymbolId == right.toSymbolId && left.kind < right.kind) ||
                    (left.toSymbolId == right.toSymbolId && left.kind == right.kind && left.fromSymbolId < right.fromSymbolId)
            }, stable: true)
            let expectedArr = JsonArray()
            for (edge in expectedEdges) {
                expectedArr.add(edge.node)
            }
            shardRequire(canonical(actualEdges) == canonical(expectedArr), "relations_reverse is not exact transpose for '${modId}'")
        }
        shardRequire(fwdModules.size == revModules.size, "relations forward/reverse module mismatch")
        for (modId in fwdModules) {
            shardRequire(revModules.contains(modId), "missing relations_reverse shard for '${modId}'")
        }
    }

    func readComments(paths: ArrayList<String>): Unit {
        let localizedBySym = HashMap<String, ArrayList<IndexedLocalized>>()
        for (path in paths) {
            let record = reader.records[path]
            let cs = reader.load(path, "comments")
            let lang = reqString(cs, "language")
            let modId = reqString(cs, "moduleId")
            let pkgName = reqString(cs, "packageName")
            let bucket = optInt64(cs, "bucket")
            shardRequire(optString(record, "language") == Some(lang), "comment shard language mismatch at '${path}'")
            shardRequire(optString(record, "moduleId") == Some(modId), "comment shard moduleId mismatch at '${path}'")
            shardRequire(optString(record, "packageName") == Some(pkgName), "comment shard packageName mismatch at '${path}'")
            shardRequire(optSame(optInt64(record, "bucket"), bucket), "comment shard bucket mismatch at '${path}'")
            let expectedPath = "comments/${lang}/${packageKey(modId, pkgName)}${bucketSuffix(bucket)}.json"
            shardRequire(path == expectedPath, "comment shard path mismatch: '${path}' vs '${expectedPath}'")

            let pKey = pkgMapKey(modId, pkgName)
            let pkgCommentList = match (commentShardsByPkg.get(pKey)) {
                case Some(existing) => existing
                case None =>
                    let created = ArrayList<CommentShardRef>()
                    commentShardsByPkg.add(pKey, created)
                    created
            }
            pkgCommentList.add(CommentShardRef(lang, path, modId, pkgName, bucket))

            let cFiles = StoredFiles(cs)
            let entries = reqArray(cs, "entries")
            reader.requireCount(path, entries.size())
            let seenInShard = HashSet<String>()

            for (index in 0..entries.size()) {
                let entry = entries.get(index).getOrThrow().asObject()
                let sid = reqString(entry, "symbolId")
                shardRequire(seenInShard.add(sid), "duplicate symbolId '${sid}' in comment shard '${path}'")
                let symRefList = match (commentRefsBySym.get(sid)) {
                    case Some(existing) => existing
                    case None =>
                        let created = ArrayList<CommentShardRef>()
                        commentRefsBySym.add(sid, created)
                        created
                }
                symRefList.add(CommentShardRef(lang, path, modId, pkgName, bucket))

                let form = reqString(entry, "form")
                if (form == "plainSummary") {
                    shardRequire(!baseComments.contains(sid), "duplicate base comment for '${sid}'")
                    baseComments.add(sid, decodePlainSummaryCommentEntry(entry, cFiles))
                } else if (form == "full") {
                    shardRequire(!baseComments.contains(sid), "duplicate base comment for '${sid}'")
                    let (baseObj, locPairs) = decodeFullCommentEntry(entry, cFiles, lang, path)
                    let locList = match (localizedBySym.get(sid)) {
                        case Some(existing) => existing
                        case None =>
                            let created = ArrayList<IndexedLocalized>()
                            localizedBySym.add(sid, created)
                            created
                    }
                    for (pair in locPairs) { locList.add(pair) }
                    baseComments.add(sid, baseObj)
                } else if (form == "localized") {
                    let locPairs = decodeLocalizedArray(reqArray(entry, "localizedTexts"), cFiles, lang, false, path)
                    let locList = match (localizedBySym.get(sid)) {
                        case Some(existing) => existing
                        case None =>
                            let created = ArrayList<IndexedLocalized>()
                            localizedBySym.add(sid, created)
                            created
                    }
                    for (pair in locPairs) { locList.add(pair) }
                } else {
                    shardRequire(false, "unknown comment entry form '${form}' in '${path}'")
                }
            }
        }

        for ((sid, pairs) in localizedBySym) {
            match (baseComments.get(sid)) {
                case Some(baseObj) =>
                    shardRequire(baseObj.contains("localizedTexts"), "localized comment attached to plainSummary for '${sid}'")
                    baseObj.put("localizedTexts", mergeLocalizedOrdinals(pairs, sid))
                case None => shardRequire(false, "orphan localized comment for '${sid}'")
            }
        }
    }

    func readPackages(declPaths: ArrayList<String>, commentPaths: ArrayList<String>): Unit {
        for (path in commentPaths) {
            let record = reader.records[path]
            let key = pkgMapKey(reqString(record, "moduleId"), reqString(record, "packageName"))
            if (!commentsByPackage.contains(key)) { commentsByPackage[key] = ArrayList<String>() }
            commentsByPackage[key].add(path)
        }
        let pkgOrder = ArrayList<PackageKey>()
        for (path in declPaths) {
            let record = reader.records[path]
            let modId = optString(record, "moduleId").getOrThrow()
            let pkgName = optString(record, "packageName").getOrThrow()
            let bucket = optInt64(record, "bucket")
            let expectedPath = "declarations/${packageKey(modId, pkgName)}${bucketSuffix(bucket)}.json"
            shardRequire(path == expectedPath, "declaration shard path mismatch: '${path}' vs '${expectedPath}'")
            let pKey = pkgMapKey(modId, pkgName)
            let list = match (declShardsByPkg.get(pKey)) {
                case Some(existing) => existing
                case None =>
                    let created = ArrayList<PackageDeclShard>()
                    declShardsByPkg.add(pKey, created)
                    pkgOrder.add(PackageKey(modId, pkgName))
                    created
            }
            list.add(PackageDeclShard(path, bucket))
        }

        shardRequire(pkgIndexByKey.size == declShardsByPkg.size, "indexes/packages.json package set mismatch")
        sort(pkgOrder, lessThan: { left, right =>
            left.moduleId < right.moduleId || (left.moduleId == right.moduleId && left.packageName < right.packageName)
        }, stable: true)

        for (pkgKey in pkgOrder) { readPackage(pkgKey) }
        shardRequire(commentsByPackage.isEmpty(), "orphan comment package")
        // Reverse-set checks: no orphan comments
        shardRequire(baseComments.isEmpty(), "orphan base comment without declaration")
        shardRequire(commentRefsBySym.size <= declMetaById.size, "orphan comment shard entry without declaration")
        for ((sid, _) in commentRefsBySym) {
            shardRequire(declMetaById.contains(sid), "orphan comment shard entry for '${sid}'")
        }
    }

    func readPackage(pkgKey: PackageKey): Unit {
        let modId = pkgKey.moduleId
        let pkgName = pkgKey.packageName
        let pKey = pkgMapKey(modId, pkgName)
        if (let Some(paths) <- commentsByPackage.remove(pKey)) { readComments(paths) }
        let pkgEntry = match (pkgIndexByKey.get(pKey)) {
            case Some(value) => value
            case None => throw IllegalArgumentException("missing package index entry for '${pkgName}'")
        }
        let shardList = declShardsByPkg[pKey]
        sort(shardList, lessThan: { a, b => a.path < b.path }, stable: true)

        let expectedDeclShards = reqArray(pkgEntry, "declShards")
        shardRequire(expectedDeclShards.size() == shardList.size, "declShards count mismatch for '${pkgName}'")
        for (i in 0..shardList.size) {
            shardRequire(reqString(pkgEntry, "moduleId") == modId, "package index moduleId mismatch for '${pkgName}'")
            shardRequire(reqString(pkgEntry, "packageName") == pkgName, "package index packageName mismatch for '${pkgName}'")
            shardRequire(expectedDeclShards.get(i).getOrThrow().asString() == shardList[i].path, "declShards mismatch for '${pkgName}'")
        }
        let bucketCount = reqInt64(pkgEntry, "bucketCount")
        shardRequire(bucketCount >= shardList.size, "bucketCount smaller than shard count for '${pkgName}'")
        let expectedComments = match (commentShardsByPkg.get(pKey)) {
            case Some(list) => list
            case None => ArrayList<CommentShardRef>()
        }
        verifyExpectedPackageCommentShards(reqArray(pkgEntry, "commentShards"), expectedComments, pkgName)

        for (shardInfo in shardList) {
            let path = shardInfo.path
            let bucket = shardInfo.bucket
            if (bucketCount == 1) {
                shardRequire(bucket.isNone(), "non-bucketed package '${pkgName}' has non-null bucket")
            } else {
                match (bucket) {
                    case Some(b) => shardRequire(b >= 0 && b < bucketCount, "bucket ${b} out of range [0, ${bucketCount}) for '${pkgName}'")
                    case None => shardRequire(false, "bucketed package '${pkgName}' has null bucket")
                }
            }

            let ds = reader.load(path, "declarations")
            shardRequire(reqString(ds, "moduleId") == modId, "declaration shard moduleId mismatch at '${path}'")
            shardRequire(reqString(ds, "packageName") == pkgName, "declaration shard packageName mismatch at '${path}'")
            shardRequire(optSame(optInt64(ds, "bucket"), bucket), "declaration shard bucket mismatch at '${path}'")

            let dFiles = StoredFiles(ds)
            let dTypes = StoredTypes(ds, stepLimit: maxStepsPerShard)
            let declarations = reqArray(ds, "declarations")
            reader.requireCount(path, declarations.size())

            for (index in 0..declarations.size()) {
                let record = declarations.get(index).getOrThrow().asObject()
                decodeDeclaration(record, dFiles, dTypes, shardInfo, pkgKey, bucketCount)
            }
        }

        shardRequire(baseComments.isEmpty(), "orphan comment in package ${pkgName}")
    }

    func decodeDeclaration(d: JsonObject, dFiles: StoredFiles, dTypes: StoredTypes,
        shardInfo: PackageDeclShard, pkgKey: PackageKey, bucketCount: Int64): Unit {
        let modId = pkgKey.moduleId
        let pkgName = pkgKey.packageName
        let path = shardInfo.path
        let bucket = shardInfo.bucket
        let validFiles = validFilesByMod.get(modId)
        let sid = reqString(d, "id")
        shardRequire(!declMetaById.contains(sid), "duplicate declaration symbolId '${sid}'")
        if (bucketCount > 1) {
            let expectedBucket = bucketOf(sid, bucketCount)
            shardRequire(Some(expectedBucket) == bucket, "symbol '${sid}' in '${path}' has wrong bucket")
        }
        declMetaById.add(sid, DeclMeta(modId, pkgName, reqString(d, "kind"), path, bucket))

        let hasDoc = baseComments.contains(sid)
        shardRequire((reqString(d, "documentationState") == "available") == hasDoc, "documentationState mismatch for '${sid}'")
        match (commentRefsBySym.get(sid)) {
            case Some(refs) =>
                for (cref in refs) {
                    shardRequire(cref.moduleId == modId && cref.packageName == pkgName && optSame(cref.bucket, bucket),
                        "comment shard '${cref.shard}' scope mismatch for '${sid}'")
                }
            case None => ()
        }

        let paramsIn = reqArray(d, "parameters")
        let paramsOut = JsonArray()
        for (pi in 0..paramsIn.size()) {
            let p = paramsIn.get(pi).getOrThrow().asObject()
            let pOut = JsonObject()
            pOut.put("name", reqValue(p, "name"))
            pOut.put("type", dTypes.expand(reqValue(p, "typeId")))
            pOut.put("documentation", reqValue(p, "documentation"))
            pOut.put("defaultExpression", reqValue(p, "defaultExpression"))
            paramsOut.add(pOut)
        }
        let ret = reqValue(d, "returnTypeId")
        let retType = if (ret.isNull) { JsonNode.nullValue } else { dTypes.expand(ret) }
        let sourceObj = decodeRangeObject(dFiles, reqValue(d, "source"))
        let sourcePath = reqString(sourceObj, "path")
        match (validFiles) {
            case Some(allowed) => shardRequire(allowed.contains(sourcePath), "declaration source file '${sourcePath}' missing from files table")
            case None => shardRequire(false, "no files table entries for module '${modId}'")
        }

        let out = JsonObject()
        out.put("id", reqValue(d, "id"))
        out.put("kind", reqValue(d, "kind"))
        out.put("name", reqValue(d, "name"))
        out.put("qualifiedName", reqValue(d, "qualifiedName"))
        out.put("packageName", JsonNode.string(pkgName))
        out.put("moduleId", JsonNode.string(modId))
        out.put("ownerId", reqValue(d, "ownerId"))
        out.put("visibility", reqValue(d, "visibility"))
        out.put("genericParameters", reqValue(d, "genericParameters"))
        out.put("parameters", paramsOut)
        out.put("returnType", retType)
        out.put("annotations", reqValue(d, "annotations"))
        out.put("typeRelationships", match (typeRelsBySym.remove(sid)) {
            case Some(node) => node
            case None => JsonArray()
        })
        out.put("symbolRelationships", match (symbolRelsBySym.remove(sid)) {
            case Some(node) => node
            case None => JsonArray()
        })
        out.put("documentation", match (baseComments.remove(sid)) {
            case Some(node) => node
            case None => JsonNode.nullValue
        })
        out.put("source", sourceObj)
        out.put("headerSpelling", reqValue(d, "headerSpelling"))
        out.put("sourceApiSignature", dTypes.consumeSignature(reqObject(d, "sourceApiSignature")))
        out.put("semantic", reqValue(d, "semantic"))
        out.put("origin", reqValue(d, "origin"))
        out.put("enumNonExhaustive", reqValue(d, "enumNonExhaustive"))
        match (d.get("signatureHighlight")) {
            case Some(value) => out.put("signatureHighlight", value)
            case None => ()
        }
        materializer.addDeclaration(out)
    }

    func checkSymbols(symIndexEntries: JsonArray): Unit {
        shardRequire(symIndexEntries.size() == declMetaById.size, "indexes/symbols.json count mismatch")
        var prevSid: ?String = None
        for (index in 0..symIndexEntries.size()) {
            let entry = symIndexEntries.get(index).getOrThrow().asObject()
            let sid = reqString(entry, "symbolId")
            match (prevSid) {
                case Some(prev) => shardRequire(prev < sid, "indexes/symbols.json not strictly sorted at '${sid}'")
                case None => ()
            }
            prevSid = Some(sid)
            let meta = match (declMetaById.get(sid)) {
                case Some(value) => value
                case None => throw IllegalArgumentException("symbol index references unknown declaration '${sid}'")
            }
            shardRequire(reqString(entry, "moduleId") == meta.moduleId, "symbol index moduleId mismatch for '${sid}'")
            shardRequire(reqString(entry, "packageName") == meta.packageName, "symbol index packageName mismatch for '${sid}'")
            shardRequire(reqString(entry, "kind") == meta.kind, "symbol index kind mismatch for '${sid}'")
            shardRequire(reqString(entry, "declShard") == meta.declShard, "symbol index declShard mismatch for '${sid}'")
            let expectedRefs = match (commentRefsBySym.get(sid)) {
                case Some(list) => list
                case None => ArrayList<CommentShardRef>()
            }
            sort(expectedRefs, lessThan: { left, right => left.language < right.language }, stable: true)
            let actualRefs = reqArray(entry, "commentShards")
            shardRequire(actualRefs.size() == expectedRefs.size, "symbol index commentShards count mismatch for '${sid}'")
            for (ri in 0..expectedRefs.size) {
                let refObj = actualRefs.get(ri).getOrThrow().asObject()
                shardRequire(reqString(refObj, "language") == expectedRefs[ri].language, "symbol index comment language mismatch for '${sid}'")
                shardRequire(reqString(refObj, "shard") == expectedRefs[ri].shard, "symbol index comment shard mismatch for '${sid}'")
            }
        }
    }

}

internal func readDiagnostics(reader: BundleReader, diagPaths: ArrayList<String>,
    declMetaById: HashMap<String, DeclMeta>, header: JsonObject): Array<Diagnostic> {
    let diagRows = HashMap<Int64, Diagnostic>()
    var orphanDocComments = JsonArray()
    var macroInvocations = JsonArray()
    var unsupportedDeclarations = JsonArray()
    var unboundSemanticDeclarations = JsonArray()

    for (path in diagPaths) {
        let payload = reader.load(path, "diagnostics")
        let dgFiles = StoredFiles(payload)
        let orphans = reqArray(payload, "orphanDocComments")
        let macros = reqArray(payload, "macroInvocations")
        let unsupported = reqArray(payload, "unsupportedDeclarations")
        let unbound = reqArray(payload, "unboundSemanticDeclarations")
        if (path == GLOBAL_DIAGNOSTICS_PATH) {
            orphanDocComments = decodeSourceList(dgFiles, orphans)
            macroInvocations = decodeSourceList(dgFiles, macros)
            unsupportedDeclarations = decodeSourceList(dgFiles, unsupported)
            unboundSemanticDeclarations = unbound
        } else {
            shardRequire(orphans.size() == 0 && macros.size() == 0 && unsupported.size() == 0 && unbound.size() == 0,
                "non-global diagnostics shard '${path}' contains inventory entries")
        }
        let items = reqArray(payload, "diagnostics")
        reader.requireCount(path, items.size())
        for (index in 0..items.size()) {
            let item = items.get(index).getOrThrow().asObject()
            let sid = optString(item, "symbolId")
            let expectedPath = match (sid) {
                case None => GLOBAL_DIAGNOSTICS_PATH
                case Some(id) =>
                    let meta = match (declMetaById.get(id)) {
                        case Some(value) => value
                        case None => throw IllegalArgumentException("unknown diagnostic symbol '${id}'")
                    }
                    meta.declShard.replace("declarations/", "diagnostics/")
            }
            shardRequire(path == expectedPath, "misplaced diagnostic in '${path}' (expected '${expectedPath}')")
            let ordinal = reqInt64(item, "ordinal")
            shardRequire(ordinal >= 0 && !diagRows.contains(ordinal), "invalid or duplicate diagnostic ordinal ${ordinal}")
            let diagObj = JsonObject()
            diagObj.put("severity", reqValue(item, "severity"))
            diagObj.put("code", reqValue(item, "code"))
            diagObj.put("message", reqValue(item, "message"))
            diagObj.put("symbolId", reqValue(item, "symbolId"))
            let srcNode = reqValue(item, "source")
            if (sid.isSome() && srcNode.kind() != JsonKind.Null) {
                dgFiles.decodeFlat(diagObj, srcNode)
            } else {
                diagObj.put("source", dgFiles.decode(srcNode))
            }
            diagRows.add(ordinal, decodeShardDiagnostic(diagObj))
        }
    }

    let diagnosticsList = ArrayList<Diagnostic>()
    for (ordinal in 0..diagRows.size) {
        match (diagRows.get(ordinal)) {
            case Some(diag) => diagnosticsList.add(diag)
            case None => shardRequire(false, "missing diagnostic ordinal ${ordinal}")
        }
    }
    header.put("orphanDocComments", orphanDocComments)
    header.put("macroInvocations", macroInvocations)
    header.put("unsupportedDeclarations", unsupportedDeclarations)
    header.put("unboundSemanticDeclarations", unboundSemanticDeclarations)
    diagnosticsList.toArray()
}

internal func readAssets(reader: BundleReader, assetBlobPaths: HashSet<String>): JsonArray {
    let assetsIndex = reader.load(ASSETS_INDEX_PATH, "assets_index")
    let assetsMeta = reqArray(assetsIndex, "assets")
    reader.requireCount(ASSETS_INDEX_PATH, assetsMeta.size())
    let assetsOut = JsonArray()
    let usedBlobs = HashSet<String>()
    for (index in 0..assetsMeta.size()) {
        let am = assetsMeta.get(index).getOrThrow().asObject()
        let blobPath = reqString(am, "blobPath")
        shardRequire(assetBlobPaths.contains(blobPath), "missing asset_blob record for '${blobPath}'")
        shardRequire(usedBlobs.add(blobPath), "duplicate asset blob reference '${blobPath}'")
        let blob = reader.blob(blobPath)
        let actualHex = Sha256Digest.digestBytes(blob)
        shardRequire(reqString(am, "id") == "sha256-${actualHex}", "asset id mismatch for '${blobPath}'")
        shardRequire(blobPath == "assets/blobs/${actualHex}", "asset blobPath mismatch for '${blobPath}'")
        let out = JsonObject()
        out.put("id", reqValue(am, "id"))
        out.put("mediaType", reqValue(am, "mediaType"))
        out.put("sourcePath", reqValue(am, "sourcePath"))
        out.put("base64", JsonNode.string(encodeAssetBase64(blob)))
        assetsOut.add(out)
    }
    shardRequire(usedBlobs.size == assetBlobPaths.size, "unreferenced asset_blob shard(s)")
    assetsOut
}

internal func readPages(reader: BundleReader, pagePaths: ArrayList<String>): ArrayList<JsonObject> {
    let allPages = ArrayList<JsonObject>()
    for (path in pagePaths) {
        let record = reader.records[path]
        let ps = reader.load(path, "pages")
        let lang = reqString(ps, "language")
        shardRequire(optString(record, "language") == Some(lang), "pages shard language mismatch at '${path}'")
        shardRequire(path == "pages/${lang}/pages.json", "pages shard path mismatch at '${path}'")
        let pFiles = StoredFiles(ps)
        let pageArr = reqArray(ps, "pages")
        reader.requireCount(path, pageArr.size())
        for (index in 0..pageArr.size()) {
            let pg = pageArr.get(index).getOrThrow().asObject()
            let language = optString(pg, "language").getOrDefault({ =>
                optString(pg, "defaultLanguage").getOrDefault({ => "_base" })
            })
            shardRequire(lang == language, "misplaced page in ${path}")
            pg.put("markdown", pFiles.markdown(reqValue(pg, "markdown")))
            allPages.add(pg)
        }
    }
    // Page order is authored, including interleaved languages. Sorting by ID
    // would silently change the navigation order and the published snapshot ID.
    sort(allPages, lessThan: { a, b => reqInt64(a, "ordinal") < reqInt64(b, "ordinal") })
    for (i in 0..allPages.size) {
        shardRequire(reqInt64(allPages[i], "ordinal") == i, "page ordinals must be contiguous")
        let _ = allPages[i].remove("ordinal")
    }

    allPages
}

internal func decodeBundleContents(reader: BundleReader): DocumentationSet {
    let manifest = reader.manifest
    let extensions = reqArray(manifest, "extensions")
    let declaredExt = HashSet<String>()
    for (index in 0..extensions.size()) {
        let ext = extensions.get(index).getOrThrow().asObject()
        let extId = reqString(ext, "id")
        shardRequire(declaredExt.add(extId), "duplicate extension id '${extId}'")
        shardRequire(!reqBool(ext, "required"), "unknown required extension '${extId}'")
    }

    let policy = reqObject(manifest, "shardingPolicy")
    let maxShardBytes = reqInt64(policy, "maxShardBytes")
    shardRequire(reqInt64(policy, "targetShardBytes") <= maxShardBytes, "targetShardBytes exceeds maxShardBytes")

    let budgets = reqObject(manifest, "budgets")
    let maxAssetBytes = minInt64(reqInt64(budgets, "maxAssetBytes"), HARD_MAX_ASSET_BYTES)
    let maxTotalAssetBytes = minInt64(reqInt64(budgets, "maxTotalAssetBytes"), HARD_MAX_TOTAL_ASSET_BYTES)
    let maxStepsPerShard = minInt64(reqInt64(budgets, "maxExpansionStepsPerShard"), HARD_MAX_EXPANSION_STEPS_PER_SHARD)

    let declPaths = ArrayList<String>()
    let commentPaths = ArrayList<String>()
    let relFwdPaths = ArrayList<String>()
    let relRevPaths = ArrayList<String>()
    let diagPaths = ArrayList<String>()
    let pagePaths = ArrayList<String>()
    let assetBlobPaths = HashSet<String>()
    var totalShardBytes: Int64 = 0
    var totalAssetBytes: Int64 = 0

    for ((path, record) in reader.records) {
        let role = reqString(record, "role")
        let bytes = reqInt64(record, "bytes")
        totalShardBytes += bytes
        match (role) {
            case "files_table" => shardRequire(path == FILES_TABLE_PATH, "unexpected files_table path '${path}'")
            case "signature_vocab" => shardRequire(path == SIG_VOCAB_PATH, "unexpected signature_vocab path '${path}'")
            case "modules" => shardRequire(path == MODULES_PATH, "unexpected modules path '${path}'")
            case "assets_index" => shardRequire(path == ASSETS_INDEX_PATH, "unexpected assets_index path '${path}'")
            case "symbol_index" => shardRequire(path == SYMBOL_INDEX_PATH, "unexpected symbol_index path '${path}'")
            case "package_index" => shardRequire(path == PACKAGE_INDEX_PATH, "unexpected package_index path '${path}'")
            case "declarations" => declPaths.add(path)
            case "comments" => commentPaths.add(path)
            case "relations_forward" => relFwdPaths.add(path)
            case "relations_reverse" => relRevPaths.add(path)
            case "diagnostics" => diagPaths.add(path)
            case "pages" => pagePaths.add(path)
            case "asset_blob" =>
                shardRequire(bytes <= maxAssetBytes, "asset blob '${path}' exceeds maxAssetBytes")
                totalAssetBytes += bytes
                shardRequire(totalAssetBytes <= maxTotalAssetBytes, "total asset bytes exceed maxTotalAssetBytes")
                shardRequire(assetBlobPaths.add(path), "duplicate asset blob path '${path}'")
            case "extension" =>
                let extId = optString(record, "extensionId")
                match (extId) {
                    case Some(id) => shardRequire(declaredExt.contains(id), "extension shard '${path}' references undeclared extension '${id}'")
                    case None => shardRequire(false, "extension shard '${path}' missing extensionId")
                }
            case _ => shardRequire(false, "unknown shard role '${role}' at '${path}'")
        }
    }

    let summary = reqObject(manifest, "summary")
    shardRequire(reqInt64(summary, "totalShardBytes") == totalShardBytes, "summary.totalShardBytes mismatch")
    shardRequire(reader.records.contains(FILES_TABLE_PATH), "missing files_table shard")
    shardRequire(reader.records.contains(SIG_VOCAB_PATH), "missing signature_vocab shard")
    shardRequire(reader.records.contains(MODULES_PATH), "missing modules shard")
    shardRequire(reader.records.contains(ASSETS_INDEX_PATH), "missing assets_index shard")
    shardRequire(reader.records.contains(SYMBOL_INDEX_PATH), "missing symbol_index shard")
    shardRequire(reader.records.contains(PACKAGE_INDEX_PATH), "missing package_index shard")
    shardRequire(reader.records.contains(GLOBAL_DIAGNOSTICS_PATH), "missing global diagnostics shard")

    sort(declPaths, lessThan: { a, b => a < b }, stable: true)
    sort(commentPaths, lessThan: { a, b => a < b }, stable: true)
    sort(relFwdPaths, lessThan: { a, b => a < b }, stable: true)
    sort(relRevPaths, lessThan: { a, b => a < b }, stable: true)
    sort(diagPaths, lessThan: { a, b => a < b }, stable: true)
    sort(pagePaths, lessThan: { a, b => a < b }, stable: true)

    let filesTable = reader.load(FILES_TABLE_PATH, "files_table")
    let filesArr = reqArray(filesTable, "files")
    reader.requireCount(FILES_TABLE_PATH, filesArr.size())
    let sigVocab = reader.load(SIG_VOCAB_PATH, "signature_vocab")
    let expectedVocab = signatureVocabulary()
    shardRequire(reqString(sigVocab, "policy") == reqString(expectedVocab, "policy"), "signature vocabulary policy mismatch")
    let vocabTokens = reqArray(sigVocab, "tokens")
    let expectedTokens = reqArray(expectedVocab, "tokens")
    shardRequire(canonical(vocabTokens) == canonical(expectedTokens), "signature vocabulary tokens mismatch")
    reader.requireCount(SIG_VOCAB_PATH, vocabTokens.size())

    let mods = reader.load(MODULES_PATH, "modules")
    let modsFiles = StoredFiles(mods)
    let modulesArr = reqArray(mods, "modules")
    reader.requireCount(MODULES_PATH, modulesArr.size())

    let replay = DeclarationReplay(reader, maxStepsPerShard)
    let symIndexEntries = replay.readIndexes(filesArr)
    replay.readRelations(relFwdPaths, relRevPaths)
    replay.readPackages(declPaths, commentPaths)
    replay.checkSymbols(symIndexEntries)
    let header = JsonObject()
    let diagnosticsOut = readDiagnostics(reader, diagPaths, replay.declMetaById, header)
    let assetsOut = readAssets(reader, assetBlobPaths)
    let allPages = readPages(reader, pagePaths)
    // Packages: decode reExports[].source
    let rawPackages = reqArray(mods, "packages")
    let decPackages = JsonArray()
    for (index in 0..rawPackages.size()) {
        let pkg = rawPackages.get(index).getOrThrow().asObject()
        let copy = copyWithout(pkg, ["reExports"])
        copy.put("reExports", decodeSourceList(modsFiles, reqArray(pkg, "reExports")))
        decPackages.add(copy)
    }

    // Summary counts (all 7)
    shardRequire(reqInt64(summary, "moduleCount") == modulesArr.size(), "summary.moduleCount mismatch")
    shardRequire(reqInt64(summary, "packageCount") == decPackages.size(), "summary.packageCount mismatch")
    shardRequire(reqInt64(summary, "fileCount") == filesArr.size(), "summary.fileCount mismatch")
    shardRequire(reqInt64(summary, "declarationCount") == replay.declMetaById.size, "summary.declarationCount mismatch")
    shardRequire(reqInt64(summary, "diagnosticCount") == diagnosticsOut.size, "summary.diagnosticCount mismatch")
    shardRequire(reqInt64(summary, "assetCount") == assetsOut.size(), "summary.assetCount mismatch")

    // Reconstruct logical header with empty declarations and diagnostics
    header.put("schemaVersion", JsonNode.string(DOC_IR_SCHEMA_VERSION))
    header.put("generator", reqValue(manifest, "generator"))
    header.put("status", reqValue(manifest, "status"))
    header.put("apiCollectionState", reqValue(manifest, "apiCollectionState"))
    header.put("documentationRevision", reqValue(manifest, "documentationRevision"))
    header.put("project", reqValue(manifest, "project"))
    header.put("configuration", reqValue(manifest, "configuration"))
    header.put("metadata", reqValue(mods, "metadata"))
    header.put("dependencies", reqValue(mods, "dependencies"))
    header.put("documentSets", reqValue(mods, "documentSets"))
    header.put("providers", reqValue(manifest, "providers"))
    header.put("modules", modulesArr)
    header.put("packages", decPackages)
    header.put("files", filesArr)
    header.put("declarations", JsonArray())
    header.put("assets", assetsOut)
    header.put("diagnostics", JsonArray())

    let languages = reqObject(manifest, "languages")
    let langOpts = reqValue(languages, "languageOptions")
    if (langOpts.kind() != JsonKind.Null) {
        header.put("languageOptions", copyWithout(langOpts.asObject(), ["fallback"]))
    }
    let readingLang = reqValue(languages, "readingLanguage")
    if (readingLang.kind() != JsonKind.Null) {
        header.put("readingLanguage", readingLang)
    }
    let extDocs = reqArray(mods, "externalDocumentation")
    if (extDocs.size() > 0) {
        header.put("externalDocumentation", extDocs)
    }
    if (allPages.size > 0) {
        let pagesOut = JsonArray()
        for (pg in allPages) {
            pagesOut.add(pg)
        }
        header.put("pages", pagesOut)
    }

    replay.materializer.finish(header, diagnosticsOut)
}
