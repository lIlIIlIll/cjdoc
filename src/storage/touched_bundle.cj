protected package cjdoc.storage

import cjdoc.digest.Sha256Digest
import cjdoc.storage.wire.{shardRequire, canonical, shardKey, packageKey, bucketOf, bucketSuffix}
import cjdoc.model.*
import cjdoc.render.codec.{decodeShardDiagnostic, encodeAssetBase64}
import std.collection.*
import std.fs.Path
import std.sort.*
import yjson.*

private let TOUCHED_GLOBAL_DIAGNOSTICS_PATH = "diagnostics/diagnostics.json"
private let HARD_MAX_EXPANSION_STEPS_PER_QUERY: Int64 = 4194304

private class CommentRef {
    let language: String
    let shard: String

    init(language: String, shard: String) {
        this.language = language
        this.shard = shard
    }
}

private class SymbolIndexEntry {
    let moduleId: String
    let packageName: String
    let kind: String
    let declShard: String
    let commentShards: Array<CommentRef>

    init(moduleId: String, packageName: String, kind: String, declShard: String,
        commentShards: Array<CommentRef>) {
        this.moduleId = moduleId
        this.packageName = packageName
        this.kind = kind
        this.declShard = declShard
        this.commentShards = commentShards
    }
}

private class PackageIndexEntry {
    let moduleId: String
    let packageName: String
    let bucketCount: Int64
    let declShards: HashSet<String>
    let commentShards: HashSet<String>

    init(moduleId: String, packageName: String, bucketCount: Int64,
        declShards: HashSet<String>, commentShards: HashSet<String>) {
        this.moduleId = moduleId
        this.packageName = packageName
        this.bucketCount = bucketCount
        this.declShards = declShards
        this.commentShards = commentShards
    }
}

private class CachedDeclShard {
    let moduleId: String
    let packageName: String
    let bucket: ?Int64
    let files: StoredFiles
    let types: StoredTypes
    let declById: HashMap<String, JsonObject>

    init(moduleId: String, packageName: String, bucket: ?Int64, files: StoredFiles,
        types: StoredTypes, declById: HashMap<String, JsonObject>) {
        this.moduleId = moduleId
        this.packageName = packageName
        this.bucket = bucket
        this.files = files
        this.types = types
        this.declById = declById
    }
}

private class IndexedDiagnostic {
    let ordinal: Int64
    let value: Diagnostic

    init(ordinal: Int64, value: Diagnostic) {
        this.ordinal = ordinal
        this.value = value
    }
}

private class QueuedSymbol {
    let symbolId: String
    let expandRefs: Bool

    init(symbolId: String, expandRefs: Bool) {
        this.symbolId = symbolId
        this.expandRefs = expandRefs
    }
}

private func isOverloadableKind(kind: String): Bool {
    kind == "function" || kind == "constructor" || kind == "macro"
}

private func overloadFamilyPrefix(symbolId: String): String {
    match (symbolId.indexOf("#")) {
        case Some(idx) => symbolId[0..idx]
        case None => symbolId
    }
}

private class CachedFwdRelations {
    let path: String
    let types: StoredTypes
    let typeEdges: JsonArray
    let symbolEdges: JsonArray

    init(path: String, types: StoredTypes, typeEdges: JsonArray, symbolEdges: JsonArray) {
        this.path = path
        this.types = types
        this.typeEdges = typeEdges
        this.symbolEdges = symbolEdges
    }
}

private func collectNavigationRefs(node: JsonNode, localOut: ArrayList<String>,
    docSets: HashSet<String>, deps: HashSet<String>): Unit {
    match (node.kind()) {
        case JsonKind.Object =>
            let obj = node.asObject()
            if (let Some(tid) <- optString(obj, "targetSymbolId")) {
                localOut.add(tid)
            }
            for (navField in ["navigation", "semanticNavigation"]) {
                match (obj.get(navField)) {
                    case Some(nav) =>
                        if (nav.kind() == JsonKind.Object) {
                            let navObj = nav.asObject()
                            let docSetId = optString(navObj, "documentSetId").getOrDefault({ => "" })
                            if (!docSetId.isEmpty()) { let _ = docSets.add(docSetId) }
                            if (let Some(depId) <- optString(navObj, "dependencyInstanceId")) {
                                if (!depId.isEmpty()) { let _ = deps.add(depId) }
                            }
                            if (optString(navObj, "state") == Some("resolved") && docSetId.isEmpty()) {
                                if (let Some(key) <- optString(navObj, "symbolKey")) {
                                    if (!key.isEmpty()) {
                                        localOut.add(key)
                                    }
                                }
                            }
                        }
                    case None => ()
                }
            }
            for (i in 0..obj.size()) {
                let fieldName = obj.nameAt(i)
                if (fieldName != "navigation" && fieldName != "semanticNavigation") {
                    collectNavigationRefs(obj.valueAt(i), localOut, docSets, deps)
                }
            }
        case JsonKind.Array =>
            let arr = node.asArray()
            for (i in 0..arr.size()) {
                collectNavigationRefs(arr.get(i).getOrThrow(), localOut, docSets, deps)
            }
        case _ => ()
    }
}

private func collectImageAssetReferences(node: JsonNode, out: HashSet<String>): Unit {
    match (node.kind()) {
        case JsonKind.Object =>
            let obj = node.asObject()
            if (optString(obj, "kind") == Some("image")) {
                if (let Some(lit) <- optString(obj, "literal")) {
                    if (!lit.isEmpty()) {
                        let _ = out.add(lit)
                    }
                }
            }
            for (i in 0..obj.size()) {
                collectImageAssetReferences(obj.valueAt(i), out)
            }
        case JsonKind.Array =>
            let arr = node.asArray()
            for (i in 0..arr.size()) {
                collectImageAssetReferences(arr.get(i).getOrThrow(), out)
            }
        case _ => ()
    }
}

private func collectSourcePathsFromValue(node: JsonNode, modId: String, out: HashSet<String>): Unit {
    match (node.kind()) {
        case JsonKind.Object =>
            let obj = node.asObject()
            if (obj.size() == 3 && obj.contains("path") && obj.contains("start") && obj.contains("end")) {
                if (let Some(p) <- optString(obj, "path")) {
                    let _ = out.add(pkgMapKey(modId, p))
                }
                return
            }
            if (obj.contains("path") && obj.contains("startLine") && obj.contains("startByte")) {
                if (let Some(p) <- optString(obj, "path")) {
                    let _ = out.add(pkgMapKey(modId, p))
                }
            }
            for (i in 0..obj.size()) {
                collectSourcePathsFromValue(obj.valueAt(i), modId, out)
            }
        case JsonKind.Array =>
            let arr = node.asArray()
            for (i in 0..arr.size()) {
                collectSourcePathsFromValue(arr.get(i).getOrThrow(), modId, out)
            }
        case _ => ()
    }
}

private func filterPackageReExports(
    pkgObj: JsonObject,
    wanted: HashSet<String>
): JsonArray {
    let kept = JsonArray()
    let rawReExports = reqArray(pkgObj, "reExports")
    for (i in 0..rawReExports.size()) {
        let re = rawReExports.get(i).getOrThrow().asObject()
        let kind = reqString(re, "kind")
        let state = reqString(re, "state")
        if (kind == "packageAlias" || state != "resolved") {
            continue
        }
        let rawBindings = reqArray(re, "bindings")
        let keptBindings = JsonArray()
        for (bi in 0..rawBindings.size()) {
            let b = rawBindings.get(bi).getOrThrow().asObject()
            let rawTargets = reqArray(b, "targetSymbolIds")
            let keptTargets = JsonArray()
            for (ti in 0..rawTargets.size()) {
                let tid = rawTargets.get(ti).getOrThrow().asString()
                if (wanted.contains(tid)) {
                    keptTargets.add(JsonNode.string(tid))
                }
            }
            if (keptTargets.size() > 0) {
                let bCopy = copyWithout(b, ["targetSymbolIds"])
                bCopy.put("targetSymbolIds", keptTargets)
                keptBindings.add(bCopy)
            }
        }
        if (keptBindings.size() > 0) {
            let reCopy = copyWithout(re, ["bindings"])
            reCopy.put("bindings", keptBindings)
            kept.add(reCopy)
        }
    }
    kept
}

private func copyHeaderBase(manifest: JsonObject): JsonObject {
    let header = JsonObject()
    header.put("schemaVersion", JsonNode.string(DOC_IR_SCHEMA_VERSION))
    header.put("generator", reqValue(manifest, "generator"))
    header.put("status", reqValue(manifest, "status"))
    header.put("apiCollectionState", reqValue(manifest, "apiCollectionState"))
    header.put("documentationRevision", reqValue(manifest, "documentationRevision"))
    header.put("project", reqValue(manifest, "project"))
    header.put("configuration", reqValue(manifest, "configuration"))
    header.put("providers", JsonArray())
    let languages = reqObject(manifest, "languages")
    let langOpts = reqValue(languages, "languageOptions")
    if (langOpts.kind() != JsonKind.Null) {
        header.put("languageOptions", copyWithout(langOpts.asObject(), ["fallback"]))
    }
    let readingLang = reqValue(languages, "readingLanguage")
    if (readingLang.kind() != JsonKind.Null) {
        header.put("readingLanguage", readingLang)
    }
    header.put("declarations", JsonArray())
    header.put("assets", JsonArray())
    header.put("diagnostics", JsonArray())
    header.put("orphanDocComments", JsonArray())
    header.put("macroInvocations", JsonArray())
    header.put("unsupportedDeclarations", JsonArray())
    header.put("unboundSemanticDeclarations", JsonArray())
    header
}

/**
 * On-demand Doc IR v23 bundle reader for single-symbol lookups.
 *
 * Validates the frozen manifest and startup indexes/tables upfront without
 * reading declaration, comment, diagnostic, relation, page, or asset shards.
 * Each lookup verifies only the touched shards against the frozen manifest,
 * enforces shared per-query expansion and byte ceilings, and returns a minimal
 * valid author DocumentationSet ready for existing publication projection.
 *
 * Not internally synchronized; callers share an instance under an external lock.
 */
protected class TouchedBundle {
    protected let digest: String
    protected let declarationCount: Int64
    protected let diagnosticCount: Int64
    protected let startupBytes: Int64
    protected let availableLanguages = HashSet<String>()
    private let reader: BundleReader
    private let maxStepsPerShard: Int64
    private let maxStepsPerQuery: Int64
    private let maxLookupBytes: Int64

    private let filesArr: JsonArray
    private let validFilesByMod = HashMap<String, HashSet<String>>()
    private let modulesById = HashMap<String, JsonObject>()
    private let packagesByKey = HashMap<String, JsonObject>()
    private let dependenciesArr: JsonArray
    private let documentSetsArr: JsonArray
    private let externalDocsArr: JsonArray
    private let metadataObj: JsonObject

    private let symbolIndex = HashMap<String, SymbolIndexEntry>()
    private let overloadSiblings = HashMap<String, ArrayList<String>>()
    private let pkgIndexByKey = HashMap<String, PackageIndexEntry>()
    private let relFwdByMod = HashMap<String, String>()

    protected init(root: Path, maxDocumentBytes!: Int64 = DOC_IR_MAX_JSON_DOCUMENT_BYTES,
        expectedManifest!: ?String = None) {
        this.reader = BundleReader(root, maxDocumentBytes, expectedManifest)
        this.digest = reader.digest

        let manifest = reader.manifest
        let extensions = reqArray(manifest, "extensions")
        let declaredExt = HashSet<String>()
        for (i in 0..extensions.size()) {
            let ext = extensions.get(i).getOrThrow().asObject()
            let extId = reqString(ext, "id")
            shardRequire(declaredExt.add(extId), "duplicate extension id '${extId}'")
            shardRequire(!reqBool(ext, "required"), "unknown required extension '${extId}'")
        }

        let policy = reqObject(manifest, "shardingPolicy")
        let maxShardBytes = reqInt64(policy, "maxShardBytes")
        shardRequire(reqInt64(policy, "targetShardBytes") <= maxShardBytes, "targetShardBytes exceeds maxShardBytes")

        let budgets = reqObject(manifest, "budgets")
        this.maxStepsPerShard = minInt64(reqInt64(budgets, "maxExpansionStepsPerShard"), HARD_MAX_EXPANSION_STEPS_PER_SHARD)
        this.maxStepsPerQuery = match (optInt64(budgets, "maxExpansionStepsPerQuery")) {
            case Some(v) => minInt64(v, HARD_MAX_EXPANSION_STEPS_PER_QUERY)
            case None => this.maxStepsPerShard
        }
        this.maxLookupBytes = minInt64(reqInt64(budgets, "maxTotalBytes"), maxDocumentBytes)

        var totalShardBytes: Int64 = 0
        for ((path, record) in reader.records) {
            let role = reqString(record, "role")
            totalShardBytes += reqInt64(record, "bytes")
            match (role) {
                case "files_table" => shardRequire(path == FILES_TABLE_PATH, "unexpected files_table path '${path}'")
                case "signature_vocab" => shardRequire(path == SIG_VOCAB_PATH, "unexpected signature_vocab path '${path}'")
                case "modules" => shardRequire(path == MODULES_PATH, "unexpected modules path '${path}'")
                case "assets_index" => shardRequire(path == ASSETS_INDEX_PATH, "unexpected assets_index path '${path}'")
                case "symbol_index" => shardRequire(path == SYMBOL_INDEX_PATH, "unexpected symbol_index path '${path}'")
                case "package_index" => shardRequire(path == PACKAGE_INDEX_PATH, "unexpected package_index path '${path}'")
                case "declarations" => ()
                case "comments" =>
                    if (let Some(lang) <- optString(record, "language")) {
                        if (!lang.isEmpty() && lang != "_base") {
                            let _ = availableLanguages.add(lang)
                        }
                    }
                case "relations_forward" =>
                    let modId = match (optString(record, "moduleId")) {
                        case Some(id) => id
                        case None => throw IllegalArgumentException("forward relation shard '${path}' missing moduleId")
                    }
                    shardRequire(path == "relations/forward/${shardKey(modId)}.json", "forward relation path mismatch at '${path}'")
                    shardRequire(!relFwdByMod.contains(modId), "duplicate relations_forward shard for '${modId}'")
                    relFwdByMod.add(modId, path)
                case "relations_reverse" => ()
                case "diagnostics" => ()
                case "pages" =>
                    if (let Some(lang) <- optString(record, "language")) {
                        if (!lang.isEmpty() && lang != "_base") {
                            let _ = availableLanguages.add(lang)
                        }
                    }
                case "asset_blob" => ()
                case "extension" =>
                    let extId = optString(record, "extensionId")
                    match (extId) {
                        case Some(id) => shardRequire(declaredExt.contains(id), "extension shard '${path}' references undeclared extension '${id}'")
                        case None => shardRequire(false, "extension shard '${path}' missing extensionId")
                    }
                case _ => shardRequire(false, "unknown shard role '${role}' at '${path}'")
            }
        }

        let languagesObj = reqObject(manifest, "languages")
        let langOptsNode = reqValue(languagesObj, "languageOptions")
        if (!langOptsNode.isNull && langOptsNode.kind() == JsonKind.Object) {
            let langOpts = langOptsNode.asObject()
            if (let Some(defLang) <- optString(langOpts, "defaultLanguage")) {
                if (!defLang.isEmpty()) { let _ = availableLanguages.add(defLang) }
            }
            if (let Some(arrNode) <- langOpts.get("languages")) {
                if (arrNode.kind() == JsonKind.Array) {
                    let arr = arrNode.asArray()
                    for (i in 0..arr.size()) {
                        let item = arr.get(i).getOrThrow()
                        if (item.kind() == JsonKind.String && !item.asString().isEmpty()) {
                            let _ = availableLanguages.add(item.asString())
                        }
                    }
                }
            }
        }
        let summary = reqObject(manifest, "summary")
        shardRequire(reqInt64(summary, "totalShardBytes") == totalShardBytes, "summary.totalShardBytes mismatch")
        this.declarationCount = reqInt64(summary, "declarationCount")
        this.diagnosticCount = reqInt64(summary, "diagnosticCount")
        shardRequire(this.declarationCount >= 0, "summary.declarationCount must be non-negative")
        shardRequire(this.diagnosticCount >= 0, "summary.diagnosticCount must be non-negative")
        shardRequire(reader.records.contains(FILES_TABLE_PATH), "missing files_table shard")
        shardRequire(reader.records.contains(SIG_VOCAB_PATH), "missing signature_vocab shard")
        shardRequire(reader.records.contains(MODULES_PATH), "missing modules shard")
        shardRequire(reader.records.contains(ASSETS_INDEX_PATH), "missing assets_index shard")
        shardRequire(reader.records.contains(SYMBOL_INDEX_PATH), "missing symbol_index shard")
        shardRequire(reader.records.contains(PACKAGE_INDEX_PATH), "missing package_index shard")
        shardRequire(reader.records.contains(TOUCHED_GLOBAL_DIAGNOSTICS_PATH), "missing global diagnostics shard")

        var startup: Int64 = 0
        for (path in [FILES_TABLE_PATH, SIG_VOCAB_PATH, MODULES_PATH, PACKAGE_INDEX_PATH, SYMBOL_INDEX_PATH]) {
            startup += reqInt64(reader.records[path], "bytes")
        }
        this.startupBytes = startup
        // Startup table: files
        let filesTable = reader.loadChecked(FILES_TABLE_PATH, "files_table")
        this.filesArr = reqArray(filesTable, "files")
        reader.requireCount(FILES_TABLE_PATH, filesArr.size())
        for (i in 0..filesArr.size()) {
            let entry = filesArr.get(i).getOrThrow().asObject()
            let modId = reqString(entry, "moduleId")
            let set = match (validFilesByMod.get(modId)) {
                case Some(existing) => existing
                case None =>
                    let created = HashSet<String>()
                    validFilesByMod.add(modId, created)
                    created
            }
            let _ = set.add(reqString(entry, "path"))
        }

        // Startup table: signature vocab
        let sigVocab = reader.loadChecked(SIG_VOCAB_PATH, "signature_vocab")
        let expectedVocab = signatureVocabulary()
        shardRequire(reqString(sigVocab, "policy") == reqString(expectedVocab, "policy"), "signature vocabulary policy mismatch")
        let vocabTokens = reqArray(sigVocab, "tokens")
        let expectedTokens = reqArray(expectedVocab, "tokens")
        shardRequire(canonical(vocabTokens) == canonical(expectedTokens), "signature vocabulary tokens mismatch")
        reader.requireCount(SIG_VOCAB_PATH, vocabTokens.size())

        // Startup table: modules & packages
        let mods = reader.loadChecked(MODULES_PATH, "modules")
        let modsFiles = StoredFiles(mods)
        let modulesArr = reqArray(mods, "modules")
        reader.requireCount(MODULES_PATH, modulesArr.size())
        for (i in 0..modulesArr.size()) {
            let m = modulesArr.get(i).getOrThrow().asObject()
            let modId = reqString(m, "id")
            shardRequire(!modulesById.contains(modId), "duplicate module id '${modId}'")
            modulesById.add(modId, m)
        }
        let rawPackages = reqArray(mods, "packages")
        for (i in 0..rawPackages.size()) {
            let pkg = rawPackages.get(i).getOrThrow().asObject()
            let copy = copyWithout(pkg, ["reExports"])
            copy.put("reExports", decodeSourceList(modsFiles, reqArray(pkg, "reExports")))
            let key = pkgMapKey(reqString(pkg, "moduleId"), reqString(pkg, "name"))
            shardRequire(!packagesByKey.contains(key), "duplicate package entry '${key}'")
            packagesByKey.add(key, copy)
        }
        this.metadataObj = reqObject(mods, "metadata")
        this.dependenciesArr = reqArray(mods, "dependencies")
        this.documentSetsArr = reqArray(mods, "documentSets")
        this.externalDocsArr = reqArray(mods, "externalDocumentation")

        // Startup index: packages
        let pkgIndexObj = reader.loadChecked(PACKAGE_INDEX_PATH, "package_index")
        let pkgIndexEntries = reqArray(pkgIndexObj, "entries")
        reader.requireCount(PACKAGE_INDEX_PATH, pkgIndexEntries.size())
        for (i in 0..pkgIndexEntries.size()) {
            let entry = pkgIndexEntries.get(i).getOrThrow().asObject()
            let modId = reqString(entry, "moduleId")
            let pkgName = reqString(entry, "packageName")
            let bucketCount = reqInt64(entry, "bucketCount")
            let declArr = reqArray(entry, "declShards")
            shardRequire(bucketCount >= declArr.size(), "bucketCount smaller than shard count for '${pkgName}'")
            let declSet = HashSet<String>()
            for (j in 0..declArr.size()) {
                let dPath = declArr.get(j).getOrThrow().asString()
                shardRequire(reader.records.contains(dPath), "package index references missing declShard '${dPath}'")
                let rec = reader.records[dPath]
                shardRequire(reqString(rec, "role") == "declarations", "package index declShard '${dPath}' has wrong role")
                shardRequire(optString(rec, "moduleId") == Some(modId) && optString(rec, "packageName") == Some(pkgName),
                    "package index declShard '${dPath}' scope mismatch")
                shardRequire(declSet.add(dPath), "duplicate declShard '${dPath}' in package index")
            }
            let commentArr = reqArray(entry, "commentShards")
            let commentSet = HashSet<String>()
            for (j in 0..commentArr.size()) {
                let cObj = commentArr.get(j).getOrThrow().asObject()
                let cLang = reqString(cObj, "language")
                let cPath = reqString(cObj, "shard")
                shardRequire(reader.records.contains(cPath), "package index references missing comment shard '${cPath}'")
                let rec = reader.records[cPath]
                shardRequire(reqString(rec, "role") == "comments", "package index comment shard '${cPath}' has wrong role")
                shardRequire(optString(rec, "language") == Some(cLang) &&
                    optString(rec, "moduleId") == Some(modId) &&
                    optString(rec, "packageName") == Some(pkgName),
                    "package index comment shard '${cPath}' scope mismatch")
                let _ = commentSet.add("${cLang}\n${cPath}")
            }
            let key = pkgMapKey(modId, pkgName)
            shardRequire(!pkgIndexByKey.contains(key), "duplicate package entry in package index")
            pkgIndexByKey.add(key, PackageIndexEntry(modId, pkgName, bucketCount, declSet, commentSet))
        }

        // Startup index: symbols (validate sort order, uniqueness, and shard metadata only)
        let symIndexObj = reader.loadChecked(SYMBOL_INDEX_PATH, "symbol_index")
        let symIndexEntries = reqArray(symIndexObj, "entries")
        reader.requireCount(SYMBOL_INDEX_PATH, symIndexEntries.size())
        var prevSid: ?String = None
        for (i in 0..symIndexEntries.size()) {
            let entry = symIndexEntries.get(i).getOrThrow().asObject()
            let sid = reqString(entry, "symbolId")
            match (prevSid) {
                case Some(prev) => shardRequire(prev < sid, "indexes/symbols.json not strictly sorted at '${sid}'")
                case None => ()
            }
            prevSid = Some(sid)
            let modId = reqString(entry, "moduleId")
            let pkgName = reqString(entry, "packageName")
            let kind = reqString(entry, "kind")
            let declShard = reqString(entry, "declShard")
            let pKey = pkgMapKey(modId, pkgName)
            let pkgEntry = match (pkgIndexByKey.get(pKey)) {
                case Some(value) => value
                case None => throw IllegalArgumentException("symbol index references unknown package '${pkgName}' in '${modId}'")
            }
            shardRequire(pkgEntry.declShards.contains(declShard),
                "symbol index declShard '${declShard}' not in package '${pkgName}'")
            let cArr = reqArray(entry, "commentShards")
            let refs = ArrayList<CommentRef>(cArr.size())
            var prevLang: ?String = None
            for (j in 0..cArr.size()) {
                let cObj = cArr.get(j).getOrThrow().asObject()
                let cLang = reqString(cObj, "language")
                let cPath = reqString(cObj, "shard")
                match (prevLang) {
                    case Some(pl) => shardRequire(pl < cLang, "duplicate or unordered comment language '${cLang}' for '${sid}'")
                    case None => ()
                }
                prevLang = Some(cLang)
                shardRequire(pkgEntry.commentShards.contains("${cLang}\n${cPath}"),
                    "symbol index comment shard '${cPath}' not in package '${pkgName}'")
                refs.add(CommentRef(cLang, cPath))
            }
            shardRequire(!symbolIndex.contains(sid), "duplicate symbolId '${sid}' in symbol index")
            symbolIndex.add(sid, SymbolIndexEntry(modId, pkgName, kind, declShard, refs.toArray()))
            if (isOverloadableKind(kind)) {
                let prefix = overloadFamilyPrefix(sid)
                match (overloadSiblings.get(prefix)) {
                    case Some(list) => list.add(sid)
                    case None => overloadSiblings.add(prefix, ArrayList<String>([sid]))
                }
            }
        }
        shardRequire(this.declarationCount == symbolIndex.size, "summary.declarationCount mismatch")
    }

    private func chargeShardBytes(path: String, loadedBytes: Array<Int64>): Unit {
        let size = reqInt64(reader.records[path], "bytes")
        loadedBytes[0] += size
        shardRequire(loadedBytes[0] <= maxLookupBytes,
            "touched lookup byte budget exceeded (${loadedBytes[0]} > ${maxLookupBytes})")
    }

    private func emptyDocument(): DocumentationSet {
        let header = copyHeaderBase(reader.manifest)
        let metadata = JsonObject()
        metadata.put("groups", JsonArray())
        metadata.put("tags", JsonArray())
        metadata.put("fields", JsonArray())
        header.put("metadata", metadata)
        header.put("dependencies", JsonArray())
        header.put("documentSets", JsonArray())
        header.put("modules", JsonArray())
        header.put("packages", JsonArray())
        header.put("files", JsonArray())
        let replay = DeclarationReplay(reader, maxStepsPerShard)
        replay.materializer.finish(header, [])
    }

    protected func summary(): DocumentationSet {
        emptyDocument()
    }

    private func loadDeclShard(
        path: String,
        cache: HashMap<String, CachedDeclShard>,
        querySteps: Array<Int64>,
        loadedBytes: Array<Int64>
    ): CachedDeclShard {
        if (let Some(existing) <- cache.get(path)) { return existing }
        chargeShardBytes(path, loadedBytes)
        let rec = reader.records[path]
        let ds = reader.loadChecked(path, "declarations")
        let modId = reqString(ds, "moduleId")
        let pkgName = reqString(ds, "packageName")
        let bucket = optInt64(ds, "bucket")
        shardRequire(optString(rec, "moduleId") == Some(modId), "declaration shard moduleId mismatch at '${path}'")
        shardRequire(optString(rec, "packageName") == Some(pkgName), "declaration shard packageName mismatch at '${path}'")
        shardRequire(optSame(optInt64(rec, "bucket"), bucket), "declaration shard bucket mismatch at '${path}'")
        let expectedPath = "declarations/${packageKey(modId, pkgName)}${bucketSuffix(bucket)}.json"
        shardRequire(path == expectedPath, "declaration shard path mismatch: '${path}' vs '${expectedPath}'")

        let pKey = pkgMapKey(modId, pkgName)
        let pkgEntry = match (pkgIndexByKey.get(pKey)) {
            case Some(value) => value
            case None => throw IllegalArgumentException("missing package index entry for '${pkgName}'")
        }
        let bucketCount = pkgEntry.bucketCount
        if (bucketCount == 1) {
            shardRequire(bucket.isNone(), "non-bucketed package '${pkgName}' has non-null bucket")
        } else {
            match (bucket) {
                case Some(b) => shardRequire(b >= 0 && b < bucketCount, "bucket ${b} out of range for '${pkgName}'")
                case None => shardRequire(false, "bucketed package '${pkgName}' has null bucket")
            }
        }

        let dFiles = StoredFiles(ds)
        let dTypes = StoredTypes(ds, stepLimit: maxStepsPerShard,
            querySteps: querySteps, queryStepLimit: maxStepsPerQuery)
        let declarations = reqArray(ds, "declarations")
        reader.requireCount(path, declarations.size())
        let declById = HashMap<String, JsonObject>(declarations.size())
        for (i in 0..declarations.size()) {
            let d = declarations.get(i).getOrThrow().asObject()
            let sid = reqString(d, "id")
            shardRequire(!declById.contains(sid), "duplicate declaration symbolId '${sid}' in '${path}'")
            if (bucketCount > 1) {
                let expectedBucket = bucketOf(sid, bucketCount)
                shardRequire(Some(expectedBucket) == bucket, "symbol '${sid}' in '${path}' has wrong bucket")
            }
            declById.add(sid, d)
        }
        let cached = CachedDeclShard(modId, pkgName, bucket, dFiles, dTypes, declById)
        cache.add(path, cached)
        cached
    }

    private func loadCommentShardWithFiles(
        path: String,
        cache: HashMap<String, (StoredFiles, String, ?Int64, String, String, HashMap<String, JsonObject>)>,
        loadedBytes: Array<Int64>
    ): (StoredFiles, String, ?Int64, String, String, HashMap<String, JsonObject>) {
        if (let Some(existing) <- cache.get(path)) { return existing }
        chargeShardBytes(path, loadedBytes)
        let rec = reader.records[path]
        let cs = reader.loadChecked(path, "comments")
        let lang = reqString(cs, "language")
        let modId = reqString(cs, "moduleId")
        let pkgName = reqString(cs, "packageName")
        let bucket = optInt64(cs, "bucket")
        shardRequire(optString(rec, "language") == Some(lang), "comment shard language mismatch at '${path}'")
        shardRequire(optString(rec, "moduleId") == Some(modId), "comment shard moduleId mismatch at '${path}'")
        shardRequire(optString(rec, "packageName") == Some(pkgName), "comment shard packageName mismatch at '${path}'")
        shardRequire(optSame(optInt64(rec, "bucket"), bucket), "comment shard bucket mismatch at '${path}'")
        let expectedPath = "comments/${lang}/${packageKey(modId, pkgName)}${bucketSuffix(bucket)}.json"
        shardRequire(path == expectedPath, "comment shard path mismatch: '${path}' vs '${expectedPath}'")

        let pKey = pkgMapKey(modId, pkgName)
        let pkgEntry = match (pkgIndexByKey.get(pKey)) {
            case Some(value) => value
            case None => throw IllegalArgumentException("missing package index entry for '${pkgName}'")
        }
        shardRequire(pkgEntry.commentShards.contains("${lang}\n${path}"),
            "comment shard '${path}' not registered in package '${pkgName}'")

        let cFiles = StoredFiles(cs)
        let entries = reqArray(cs, "entries")
        reader.requireCount(path, entries.size())
        let bySym = HashMap<String, JsonObject>(entries.size())
        for (i in 0..entries.size()) {
            let e = entries.get(i).getOrThrow().asObject()
            let sid = reqString(e, "symbolId")
            shardRequire(!bySym.contains(sid), "duplicate comment entry for '${sid}' in '${path}'")
            bySym.add(sid, e)
        }
        let result = (cFiles, lang, bucket, modId, pkgName, bySym)
        cache.add(path, result)
        result
    }

    private func decodeSymbolComment(
        sid: String,
        idxEntry: SymbolIndexEntry,
        declBucket: ?Int64,
        commentCache: HashMap<String, (StoredFiles, String, ?Int64, String, String, HashMap<String, JsonObject>)>,
        loadedBytes: Array<Int64>
    ): ?JsonObject {
        var baseObj: ?JsonObject = None
        let localized = ArrayList<IndexedLocalized>()
        for (cref in idxEntry.commentShards) {
            let (cFiles, lang, bucket, modId, pkgName, bySym) = loadCommentShardWithFiles(
                cref.shard, commentCache, loadedBytes)
            shardRequire(lang == cref.language, "comment shard language mismatch for '${sid}'")
            shardRequire(modId == idxEntry.moduleId && pkgName == idxEntry.packageName &&
                optSame(bucket, declBucket),
                "comment shard '${cref.shard}' scope mismatch for '${sid}'")
            let entry = match (bySym.get(sid)) {
                case Some(value) => value
                case None => throw IllegalArgumentException("symbol index references missing comment for '${sid}' in '${cref.shard}'")
            }
            let form = reqString(entry, "form")
            if (form == "plainSummary") {
                shardRequire(baseObj.isNone(), "duplicate base comment for '${sid}'")
                baseObj = Some(decodePlainSummaryCommentEntry(entry, cFiles))
            } else if (form == "full") {
                shardRequire(baseObj.isNone(), "duplicate base comment for '${sid}'")
                let (obj, locPairs) = decodeFullCommentEntry(entry, cFiles, lang, cref.shard)
                for (pair in locPairs) { localized.add(pair) }
                baseObj = Some(obj)
            } else if (form == "localized") {
                let locPairs = decodeLocalizedArray(
                    reqArray(entry, "localizedTexts"), cFiles, lang, false, cref.shard)
                for (pair in locPairs) { localized.add(pair) }
            } else {
                shardRequire(false, "unknown comment entry form '${form}' in '${cref.shard}'")
            }
        }
        match (baseObj) {
            case Some(obj) =>
                if (!localized.isEmpty()) {
                    shardRequire(obj.contains("localizedTexts"),
                        "localized comment attached to plainSummary for '${sid}'")
                    obj.put("localizedTexts", mergeLocalizedOrdinals(localized, sid))
                }
                Some(obj)
            case None =>
                shardRequire(localized.isEmpty(), "orphan localized comment for '${sid}'")
                None
        }
    }

    protected func lookup(symbolId: String): DocumentationSet {
        if (!symbolIndex.contains(symbolId)) {
            return emptyDocument()
        }

        let querySteps: Array<Int64> = [0]
        let loadedBytes: Array<Int64> = [0]
        let declCache = HashMap<String, CachedDeclShard>()
        let commentCache = HashMap<String, (StoredFiles, String, ?Int64, String, String, HashMap<String, JsonObject>)>()
        let relFwdCache = HashMap<String, CachedFwdRelations>()
        let referencedDocSets = HashSet<String>()
        let referencedDeps = HashSet<String>()

        let wanted = HashSet<String>()
        let queue = ArrayList<QueuedSymbol>()
        let replay = DeclarationReplay(reader, maxStepsPerShard)
        let enqueue = { id: String, expandRefs: Bool =>
            shardRequire(symbolIndex.contains(id), "conflicting index reference to unknown symbol '${id}'")
            if (wanted.add(id)) {
                queue.add(QueuedSymbol(id, expandRefs))
            }
        }
        enqueue(symbolId, true)

        let ownerOf = HashMap<String, ?String>()
        let decodedComments = HashMap<String, ?JsonObject>()
        let touchedDeclPaths = ArrayList<String>()
        let touchedDeclPathSet = HashSet<String>()
        var qIdx: Int64 = 0
        while (qIdx < queue.size) {
            let item = queue[qIdx]
            qIdx += 1
            let sid = item.symbolId
            let idxEntry = symbolIndex[sid]
            let declPath = idxEntry.declShard
            let cached = loadDeclShard(declPath, declCache, querySteps, loadedBytes)
            if (touchedDeclPathSet.add(declPath)) {
                touchedDeclPaths.add(declPath)
            }
            let d = match (cached.declById.get(sid)) {
                case Some(value) => value
                case None => throw IllegalArgumentException("symbol index references missing declaration '${sid}' in '${declPath}'")
            }
            shardRequire(cached.moduleId == idxEntry.moduleId, "symbol index moduleId mismatch for '${sid}'")
            shardRequire(cached.packageName == idxEntry.packageName, "symbol index packageName mismatch for '${sid}'")
            shardRequire(reqString(d, "kind") == idxEntry.kind, "symbol index kind mismatch for '${sid}'")

            let ownerId = optString(d, "ownerId")
            ownerOf.add(sid, ownerId)
            if (let Some(oid) <- ownerId) {
                enqueue(oid, false)
            }
            if (isOverloadableKind(idxEntry.kind)) {
                if (let Some(siblings) <- overloadSiblings.get(overloadFamilyPrefix(sid))) {
                    if (siblings.size > 1) {
                        for (siblingId in siblings) {
                            enqueue(siblingId, false)
                        }
                    }
                }
            }
            if (let Some(originNode) <- d.get("origin")) {
                if (originNode.kind() == JsonKind.Object) {
                    if (let Some(macroId) <- optString(originNode.asObject(), "macroSymbolId")) {
                        enqueue(macroId, false)
                    }
                }
            }

            // Collect local navigation targets from parameter/return types (without expanding twice)
            // and comments so materialized closure passes NavigationEvidence.validate.
            let paramsIn = reqArray(d, "parameters")
            let navTargets = ArrayList<String>()
            let navVisited = HashSet<Int64>()
            for (pi in 0..paramsIn.size()) {
                let p = paramsIn.get(pi).getOrThrow().asObject()
                cached.types.collectNavigationTargets(
                    reqValue(p, "typeId"), navTargets, navVisited, referencedDocSets, referencedDeps)
            }
            let ret = reqValue(d, "returnTypeId")
            if (!ret.isNull) {
                cached.types.collectNavigationTargets(
                    ret, navTargets, navVisited, referencedDocSets, referencedDeps)
            }
            let symComment = decodeSymbolComment(sid, idxEntry, cached.bucket, commentCache, loadedBytes)
            decodedComments.add(sid, symComment)
            if (let Some(cObj) <- symComment) {
                collectNavigationRefs(cObj, navTargets, referencedDocSets, referencedDeps)
            }
            for (tid in navTargets) {
                enqueue(tid, false)
            }

            // Expand forward relations for the requested symbol and for extension
            // containers so audience projection retains extensionTarget receivers.
            if (item.expandRefs || idxEntry.kind == "extend") {
                let modId = idxEntry.moduleId
                if (let Some(relPath) <- relFwdByMod.get(modId)) {
                    let cachedRel = match (relFwdCache.get(modId)) {
                        case Some(existing) => existing
                        case None =>
                            chargeShardBytes(relPath, loadedBytes)
                            let rel = reader.loadChecked(relPath, "relations_forward")
                            shardRequire(reqString(rel, "moduleId") == modId,
                                "forward relation module mismatch at '${relPath}'")
                            let relTypes = StoredTypes(rel, stepLimit: maxStepsPerShard,
                                querySteps: querySteps, queryStepLimit: maxStepsPerQuery)
                            let typeEdges = reqArray(rel, "typeEdges")
                            let symbolEdges = reqArray(rel, "symbolEdges")
                            reader.requireCount(relPath, typeEdges.size() + symbolEdges.size())
                            for (i in 0..typeEdges.size()) {
                                let te = typeEdges.get(i).getOrThrow().asObject()
                                let fromId = reqString(te, "fromSymbolId")
                                let fromEntry = match (symbolIndex.get(fromId)) {
                                    case Some(e) => e
                                    case None => throw IllegalArgumentException("unknown relation source '${fromId}' in '${relPath}'")
                                }
                                shardRequire(fromEntry.moduleId == modId,
                                    "misplaced relation source '${fromId}' in '${relPath}'")
                            }
                            for (i in 0..symbolEdges.size()) {
                                let se = symbolEdges.get(i).getOrThrow().asObject()
                                let fromId = reqString(se, "fromSymbolId")
                                let fromEntry = match (symbolIndex.get(fromId)) {
                                    case Some(e) => e
                                    case None => throw IllegalArgumentException("unknown relation source '${fromId}' in '${relPath}'")
                                }
                                shardRequire(fromEntry.moduleId == modId,
                                    "misplaced relation source '${fromId}' in '${relPath}'")
                                if (let Some(tid) <- optString(se, "targetSymbolId")) {
                                    shardRequire(symbolIndex.contains(tid),
                                        "unknown relation target '${tid}' in '${relPath}'")
                                }
                            }
                            let loaded = CachedFwdRelations(relPath, relTypes, typeEdges, symbolEdges)
                            relFwdCache.add(modId, loaded)
                            loaded
                    }
                    let relNavTargets = ArrayList<String>()
                    for (i in 0..cachedRel.typeEdges.size()) {
                        let te = cachedRel.typeEdges.get(i).getOrThrow().asObject()
                        let fromId = reqString(te, "fromSymbolId")
                        if (fromId == sid) {
                            let target = cachedRel.types.expand(reqValue(te, "targetTypeId"))
                            collectNavigationRefs(target, relNavTargets, referencedDocSets, referencedDeps)
                            let outEdge = JsonObject()
                            outEdge.put("kind", reqValue(te, "kind"))
                            outEdge.put("target", target)
                            let list = match (replay.typeRelsBySym.get(fromId)) {
                                case Some(existing) => existing
                                case None =>
                                    let created = JsonArray()
                                    replay.typeRelsBySym.add(fromId, created)
                                    created
                            }
                            list.add(outEdge)
                        }
                    }
                    for (i in 0..cachedRel.symbolEdges.size()) {
                        let se = cachedRel.symbolEdges.get(i).getOrThrow().asObject()
                        let fromId = reqString(se, "fromSymbolId")
                        if (fromId == sid) {
                            if (let Some(tid) <- optString(se, "targetSymbolId")) {
                                enqueue(tid, false)
                            }
                            let outEdge = JsonObject()
                            outEdge.put("kind", reqValue(se, "kind"))
                            outEdge.put("targetDisplay", reqValue(se, "targetDisplay"))
                            outEdge.put("state", reqValue(se, "bindingState"))
                            outEdge.put("targetSymbolId", reqValue(se, "targetSymbolId"))
                            let list = match (replay.symbolRelsBySym.get(fromId)) {
                                case Some(existing) => existing
                                case None =>
                                    let created = JsonArray()
                                    replay.symbolRelsBySym.add(fromId, created)
                                    created
                            }
                            list.add(outEdge)
                        }
                    }
                    for (tid in relNavTargets) {
                        enqueue(tid, false)
                    }
                }
            }
        }

        // Detect ownerId cycles across the loaded closure.
        for ((startId, _) in ownerOf) {
            let chain = HashSet<String>()
            var current: ?String = Some(startId)
            while (let Some(cur) <- current) {
                shardRequire(chain.add(cur), "ownerId cycle detected at '${cur}'")
                current = ownerOf.get(cur).getOrDefault({ => None })
            }
        }

        // Populate validFilesByMod for touched modules only and decode wanted symbols via DeclarationReplay.
        let touchedModules = HashSet<String>()
        let touchedPackages = HashSet<String>()
        let usedFileKeys = HashSet<String>()
        let wantedByPkg = HashMap<String, HashSet<String>>()
        for (item in queue) {
            let sid = item.symbolId
            let idxEntry = symbolIndex[sid]
            let modId = idxEntry.moduleId
            let pkgName = idxEntry.packageName
            let pKey = pkgMapKey(modId, pkgName)
            let _ = touchedModules.add(modId)
            let _ = touchedPackages.add(pKey)
            let set = match (wantedByPkg.get(pKey)) {
                case Some(existing) => existing
                case None =>
                    let created = HashSet<String>()
                    wantedByPkg.add(pKey, created)
                    created
            }
            let _ = set.add(sid)
            if (!replay.validFilesByMod.contains(modId)) {
                if (let Some(allowed) <- validFilesByMod.get(modId)) {
                    replay.validFilesByMod.add(modId, allowed)
                }
            }
        }

        for (item in queue) {
            let sid = item.symbolId
            let idxEntry = symbolIndex[sid]
            let cached = declCache[idxEntry.declShard]
            let d = cached.declById[sid]
            let comment = match (decodedComments.get(sid)) {
                case Some(existing) => existing
                case None => decodeSymbolComment(sid, idxEntry, cached.bucket, commentCache, loadedBytes)
            }
            match (comment) {
                case Some(obj) =>
                    collectSourcePathsFromValue(obj, idxEntry.moduleId, usedFileKeys)
                    replay.baseComments.add(sid, obj)
                case None => ()
            }
            let pKey = pkgMapKey(idxEntry.moduleId, idxEntry.packageName)
            let pkgEntry = pkgIndexByKey[pKey]
            let shardInfo = PackageDeclShard(idxEntry.declShard, cached.bucket)
            replay.decodeDeclaration(d, cached.files, cached.types, shardInfo,
                PackageKey(idxEntry.moduleId, idxEntry.packageName), pkgEntry.bucketCount)
            let decodedSource = cached.files.decode(reqValue(d, "source"))
            collectSourcePathsFromValue(decodedSource, idxEntry.moduleId, usedFileKeys)
        }

        // Load diagnostics only from touched declaration buckets.
        let diagRows = ArrayList<IndexedDiagnostic>()
        let seenOrdinals = HashSet<Int64>()
        sort(touchedDeclPaths, lessThan: { a, b => a < b }, stable: true)
        for (declPath in touchedDeclPaths) {
            let diagPath = declPath.replace("declarations/", "diagnostics/")
            if (!reader.records.contains(diagPath)) { continue }
            chargeShardBytes(diagPath, loadedBytes)
            let payload = reader.loadChecked(diagPath, "diagnostics")
            let dgFiles = StoredFiles(payload)
            let orphans = reqArray(payload, "orphanDocComments")
            let macros = reqArray(payload, "macroInvocations")
            let unsupported = reqArray(payload, "unsupportedDeclarations")
            let unbound = reqArray(payload, "unboundSemanticDeclarations")
            shardRequire(orphans.size() == 0 && macros.size() == 0 &&
                unsupported.size() == 0 && unbound.size() == 0,
                "non-global diagnostics shard '${diagPath}' contains inventory entries")
            let items = reqArray(payload, "diagnostics")
            reader.requireCount(diagPath, items.size())
            for (i in 0..items.size()) {
                let row = items.get(i).getOrThrow().asObject()
                let sid = match (optString(row, "symbolId")) {
                    case Some(id) => id
                    case None => throw IllegalArgumentException("unbound diagnostic in non-global shard '${diagPath}'")
                }
                let symEntry = match (symbolIndex.get(sid)) {
                    case Some(value) => value
                    case None => throw IllegalArgumentException("unknown diagnostic symbol '${sid}' in '${diagPath}'")
                }
                let expectedPath = symEntry.declShard.replace("declarations/", "diagnostics/")
                shardRequire(diagPath == expectedPath,
                    "misplaced diagnostic in '${diagPath}' (expected '${expectedPath}')")
                let ordinal = reqInt64(row, "ordinal")
                shardRequire(ordinal >= 0 && ordinal < diagnosticCount && seenOrdinals.add(ordinal),
                    "invalid or duplicate diagnostic ordinal ${ordinal}")
                if (wanted.contains(sid)) {
                    let diagObj = JsonObject()
                    diagObj.put("severity", reqValue(row, "severity"))
                    diagObj.put("code", reqValue(row, "code"))
                    diagObj.put("message", reqValue(row, "message"))
                    diagObj.put("symbolId", reqValue(row, "symbolId"))
                    let srcNode = reqValue(row, "source")
                    if (srcNode.kind() != JsonKind.Null) {
                        dgFiles.decodeFlat(diagObj, srcNode)
                        if (let Some(p) <- optString(diagObj, "path")) {
                            let _ = usedFileKeys.add(pkgMapKey(symEntry.moduleId, p))
                        }
                    } else {
                        diagObj.put("source", JsonNode.nullValue)
                    }
                    diagRows.add(IndexedDiagnostic(ordinal, decodeShardDiagnostic(diagObj)))
                }
            }
        }
        sort(diagRows, lessThan: { left, right => left.ordinal < right.ordinal }, stable: true)
        let diagnosticsOut = Array<Diagnostic>(diagRows.size, { i => diagRows[i].value })

        // Preserve valid exposed re-export bindings for wanted symbols, including across packages.
        let keptReExportsByPkg = HashMap<String, JsonArray>()
        let allPkgKeys = ArrayList<String>()
        for ((pKey, _) in packagesByKey) { allPkgKeys.add(pKey) }
        sort(allPkgKeys, lessThan: { a, b => a < b }, stable: true)
        for (pKey in allPkgKeys) {
            let pkgObj = packagesByKey[pKey]
            let filtered = filterPackageReExports(pkgObj, wanted)
            if (filtered.size() > 0) {
                keptReExportsByPkg.add(pKey, filtered)
                let _ = touchedPackages.add(pKey)
                let modId = reqString(pkgObj, "moduleId")
                let _ = touchedModules.add(modId)
                collectSourcePathsFromValue(filtered, modId, usedFileKeys)
            }
        }

        // Close touchedModules transitively over module.dependencyIds.
        let modQueue = ArrayList<String>()
        for (modId in touchedModules) { modQueue.add(modId) }
        var mIdx: Int64 = 0
        while (mIdx < modQueue.size) {
            let cur = modQueue[mIdx]
            mIdx += 1
            if (let Some(modObj) <- modulesById.get(cur)) {
                let deps = reqArray(modObj, "dependencyIds")
                for (di in 0..deps.size()) {
                    let depId = deps.get(di).getOrThrow().asString()
                    if (modulesById.contains(depId) && touchedModules.add(depId)) {
                        modQueue.add(depId)
                    }
                }
            }
        }

        // Reconstruct minimal consistent header without mutating shared startup state.
        let header = copyHeaderBase(reader.manifest)

        let sortedPkgKeys = ArrayList<String>()
        for (pKey in touchedPackages) { sortedPkgKeys.add(pKey) }
        sort(sortedPkgKeys, lessThan: { a, b => a < b }, stable: true)

        let keptPkgNamesByMod = HashMap<String, HashSet<String>>()
        for (pKey in sortedPkgKeys) {
            let pkgObj = packagesByKey[pKey]
            let modId = reqString(pkgObj, "moduleId")
            let pkgName = reqString(pkgObj, "name")
            let names = match (keptPkgNamesByMod.get(modId)) {
                case Some(existing) => existing
                case None =>
                    let created = HashSet<String>()
                    keptPkgNamesByMod.add(modId, created)
                    created
            }
            let _ = names.add(pkgName)
        }

        let sortedModules = ArrayList<String>()
        for (modId in touchedModules) { sortedModules.add(modId) }
        sort(sortedModules, lessThan: { a, b => a < b }, stable: true)

        let modulesOut = JsonArray()
        for (modId in sortedModules) {
            let modObj = modulesById[modId]
            let modCopy = copyWithout(modObj, ["packageNames", "dependencyIds"])
            let allowedPkgs = keptPkgNamesByMod.get(modId)
            let rawPkgNames = reqArray(modObj, "packageNames")
            let filteredPkgNames = JsonArray()
            if (let Some(allowed) <- allowedPkgs) {
                for (i in 0..rawPkgNames.size()) {
                    let nameNode = rawPkgNames.get(i).getOrThrow()
                    if (allowed.contains(nameNode.asString())) {
                        filteredPkgNames.add(nameNode)
                    }
                }
            }
            modCopy.put("packageNames", filteredPkgNames)
            let rawDepIds = reqArray(modObj, "dependencyIds")
            let filteredDepIds = JsonArray()
            for (i in 0..rawDepIds.size()) {
                let depNode = rawDepIds.get(i).getOrThrow()
                if (touchedModules.contains(depNode.asString())) {
                    filteredDepIds.add(depNode)
                }
            }
            modCopy.put("dependencyIds", filteredDepIds)
            modulesOut.add(modCopy)
        }
        header.put("modules", modulesOut)

        let providersOut = JsonArray()
        let rawProviders = reqArray(reader.manifest, "providers")
        for (i in 0..rawProviders.size()) {
            let p = rawProviders.get(i).getOrThrow().asObject()
            if (touchedModules.contains(reqString(p, "moduleId"))) {
                providersOut.add(copyWithout(p, []))
            }
        }
        header.put("providers", providersOut)

        let filesOut = JsonArray()
        let emittedFilesByPkg = HashMap<String, HashSet<String>>()
        for (i in 0..filesArr.size()) {
            let entry = filesArr.get(i).getOrThrow().asObject()
            let modId = reqString(entry, "moduleId")
            let pkgName = reqString(entry, "packageName")
            let filePath = reqString(entry, "path")
            let pKey = pkgMapKey(modId, pkgName)
            if (touchedPackages.contains(pKey) && usedFileKeys.contains(pkgMapKey(modId, filePath))) {
                filesOut.add(copyWithout(entry, []))
                let set = match (emittedFilesByPkg.get(pKey)) {
                    case Some(existing) => existing
                    case None =>
                        let created = HashSet<String>()
                        emittedFilesByPkg.add(pKey, created)
                        created
                }
                let _ = set.add(filePath)
            }
        }
        header.put("files", filesOut)

        let packagesOut = JsonArray()
        for (pKey in sortedPkgKeys) {
            let pkgObj = packagesByKey[pKey]
            let pkgCopy = copyWithout(pkgObj, ["symbolIds", "sourceFiles", "reExports"])
            let symSet = wantedByPkg.get(pKey)
            let rawSymIds = reqArray(pkgObj, "symbolIds")
            let filteredSymIds = JsonArray()
            if (let Some(allowedSyms) <- symSet) {
                for (i in 0..rawSymIds.size()) {
                    let sidNode = rawSymIds.get(i).getOrThrow()
                    if (allowedSyms.contains(sidNode.asString())) {
                        filteredSymIds.add(sidNode)
                    }
                }
            }
            pkgCopy.put("symbolIds", filteredSymIds)
            let allowedFiles = emittedFilesByPkg.get(pKey)
            let rawSourceFiles = reqArray(pkgObj, "sourceFiles")
            let filteredSourceFiles = JsonArray()
            if (let Some(filesSet) <- allowedFiles) {
                for (i in 0..rawSourceFiles.size()) {
                    let pathNode = rawSourceFiles.get(i).getOrThrow()
                    if (filesSet.contains(pathNode.asString())) {
                        filteredSourceFiles.add(pathNode)
                    }
                }
            }
            pkgCopy.put("sourceFiles", filteredSourceFiles)
            pkgCopy.put("reExports", match (keptReExportsByPkg.get(pKey)) {
                case Some(arr) => arr
                case None => JsonArray()
            })
            packagesOut.add(pkgCopy)
        }
        header.put("packages", packagesOut)

        let docSetsOut = JsonArray()
        for (i in 0..documentSetsArr.size()) {
            let ds = documentSetsArr.get(i).getOrThrow().asObject()
            let dsId = reqString(ds, "id")
            let modId = optString(ds, "moduleId").getOrDefault({ => "" })
            if (modId.isEmpty() || touchedModules.contains(modId) || referencedDocSets.contains(dsId)) {
                docSetsOut.add(copyWithout(ds, []))
            }
        }

        let depsOut = JsonArray()
        for (i in 0..dependenciesArr.size()) {
            let dep = dependenciesArr.get(i).getOrThrow().asObject()
            let depId = reqString(dep, "instanceId")
            let modId = reqString(dep, "moduleId")
            let compModId = optString(dep, "componentModuleId").getOrDefault({ => "" })
            if (referencedDeps.contains(depId) ||
                (touchedModules.contains(modId) && (compModId.isEmpty() || touchedModules.contains(compModId)))) {
                depsOut.add(copyWithout(dep, []))
            }
        }
        header.put("dependencies", depsOut)
        header.put("documentSets", docSetsOut)

        let extDocsOut = JsonArray()
        for (i in 0..externalDocsArr.size()) {
            let refObj = externalDocsArr.get(i).getOrThrow().asObject()
            if (wanted.contains(reqString(refObj, "symbolId"))) {
                extDocsOut.add(copyWithout(refObj, []))
            }
        }
        if (extDocsOut.size() > 0) {
            header.put("externalDocumentation", extDocsOut)
        }

        // Filter metadata to touched declarations/packages only.
        let groupsOut = JsonArray()
        let rawGroups = reqArray(metadataObj, "groups")
        for (i in 0..rawGroups.size()) {
            let g = rawGroups.get(i).getOrThrow().asObject()
            let pKey = pkgMapKey(reqString(g, "moduleId"), reqString(g, "packageName"))
            let owner = optString(g, "ownerId")
            let ownerMatch = match (owner) {
                case None => true
                case Some(oid) => wanted.contains(oid)
            }
            if (touchedPackages.contains(pKey) && ownerMatch) {
                groupsOut.add(copyWithout(g, []))
            }
        }
        let tagsOut = JsonArray()
        let rawTags = reqArray(metadataObj, "tags")
        for (i in 0..rawTags.size()) {
            let t = rawTags.get(i).getOrThrow().asObject()
            if (touchedModules.contains(reqString(t, "moduleId"))) {
                tagsOut.add(copyWithout(t, []))
            }
        }
        let fieldsOut = JsonArray()
        let rawFields = reqArray(metadataObj, "fields")
        for (i in 0..rawFields.size()) {
            let f = rawFields.get(i).getOrThrow().asObject()
            let uses = reqArray(f, "uses")
            let keptUses = JsonArray()
            for (j in 0..uses.size()) {
                let u = uses.get(j).getOrThrow().asObject()
                if (wanted.contains(reqString(u, "symbolId"))) {
                    keptUses.add(u)
                }
            }
            if (keptUses.size() > 0) {
                let fCopy = copyWithout(f, ["uses"])
                fCopy.put("uses", keptUses)
                fieldsOut.add(fCopy)
            }
        }
        let metadataOut = JsonObject()
        metadataOut.put("groups", groupsOut)
        metadataOut.put("tags", tagsOut)
        metadataOut.put("fields", fieldsOut)
        header.put("metadata", metadataOut)

        // Retain and verify only assets referenced by loaded comments.
        let referencedImages = HashSet<String>()
        for ((_, maybeComment) in decodedComments) {
            if (let Some(cObj) <- maybeComment) {
                collectImageAssetReferences(cObj, referencedImages)
            }
        }
        if (!referencedImages.isEmpty() && reqInt64(reader.records[ASSETS_INDEX_PATH], "entryCount") > 0) {
            chargeShardBytes(ASSETS_INDEX_PATH, loadedBytes)
            let assetsIndex = reader.loadChecked(ASSETS_INDEX_PATH, "assets_index")
            let assetsMeta = reqArray(assetsIndex, "assets")
            reader.requireCount(ASSETS_INDEX_PATH, assetsMeta.size())
            let assetsOut = JsonArray()
            let loadedAssetIds = HashSet<String>()
            for (i in 0..assetsMeta.size()) {
                let am = assetsMeta.get(i).getOrThrow().asObject()
                let aid = reqString(am, "id")
                let srcPath = reqString(am, "sourcePath")
                if (!referencedImages.contains(aid) && !referencedImages.contains(srcPath)) {
                    continue
                }
                let blobPath = reqString(am, "blobPath")
                shardRequire(reader.records.contains(blobPath), "missing asset_blob record for '${blobPath}'")
                shardRequire(loadedAssetIds.add(aid), "duplicate asset id '${aid}'")
                chargeShardBytes(blobPath, loadedBytes)
                let blob = reader.blobChecked(blobPath)
                let actualHex = Sha256Digest.digestBytes(blob)
                shardRequire(aid == "sha256-${actualHex}", "asset id mismatch for '${blobPath}'")
                shardRequire(blobPath == "assets/blobs/${actualHex}", "asset blobPath mismatch for '${blobPath}'")
                let out = JsonObject()
                out.put("id", reqValue(am, "id"))
                out.put("mediaType", reqValue(am, "mediaType"))
                out.put("sourcePath", reqValue(am, "sourcePath"))
                out.put("base64", JsonNode.string(encodeAssetBase64(blob)))
                assetsOut.add(out)
            }
            header.put("assets", assetsOut)
        }

        replay.materializer.finish(header, diagnosticsOut)
    }
}
