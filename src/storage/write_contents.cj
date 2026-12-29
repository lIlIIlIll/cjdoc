protected package cjdoc.storage

import cjdoc.storage.wire.{shardRequire, parseStored, shardKey, packageKey, bucketOf, bucketSuffix, putStrings}
import cjdoc.model.*
import cjdoc.render.codec.{appendDiagnostic, appendSymbol}
import std.collection.*
import std.sort.sort
import yjson.*

private let TARGET_SHARD_BYTES: Int64 = 2 * 1024 * 1024
private let MAX_BUCKET_COUNT: Int64 = 32
private let GLOBAL_DIAGNOSTICS_PATH: String = "diagnostics/diagnostics.json"
private let DECLARATIONS_PREFIX: String = "declarations/"

private class CommentBucket {
    let files = LocalFiles()
    let entries = JsonArray()
}

private class ModuleRelations {
    let localTypes = LocalTypes()
    let typeEdges = JsonArray()
    let symbolEdges = JsonArray()
}

private struct PackageKeyEntry {
    let moduleId: String
    let packageName: String
    let indices: ArrayList<Int64>

    init(moduleId: String, packageName: String, indices: ArrayList<Int64>) {
        this.moduleId = moduleId
        this.packageName = packageName
        this.indices = indices
    }
}

private func byteCompare(left: String, right: String): Int64 {
    let shared = if (left.size < right.size) { left.size } else { right.size }
    for (index in 0..shared) {
        let diff = Int64(left[index]) - Int64(right[index])
        if (diff != 0) { return diff }
    }
    left.size - right.size
}

private func byteLess(left: String, right: String): Bool {
    byteCompare(left, right) < 0
}

private func requireObject(obj: JsonObject, key: String): JsonObject {
    let value = obj.get(key)
    shardRequire(value.isSome(), "missing required object field '${key}'")
    value.getOrThrow().asObject()
}

private func requireArray(obj: JsonObject, key: String): JsonArray {
    let value = obj.get(key)
    shardRequire(value.isSome(), "missing required array field '${key}'")
    value.getOrThrow().asArray()
}

private func requireNode(obj: JsonObject, key: String): JsonNode {
    let value = obj.get(key)
    shardRequire(value.isSome(), "missing required field '${key}'")
    value.getOrThrow()
}

private func nodeOrNull(obj: JsonObject, key: String): JsonNode {
    obj.get(key).getOrDefault({ => JsonNode.nullValue })
}

private func nonEmptyStringOrNone(obj: JsonObject, key: String): ?String {
    if (let Some(node) <- obj.get(key)) {
        if (!node.isNull) {
            let text = node.asString()
            if (!text.isEmpty()) { return Some(text) }
        }
    }
    None
}

private func sortedKeys<V>(map: HashMap<String, V>): ArrayList<String> {
    let keys = ArrayList<String>()
    for ((key, _) in map) { keys.add(key) }
    sort(keys, lessThan: { left, right => byteLess(left, right) }, stable: true)
    keys
}

private func baseLanguageOf(doc: DocumentationSet): String {
    if (let Some(options) <- doc.languageOptions) {
        if (!options.defaultLanguage.isEmpty()) { return options.defaultLanguage }
    }
    if (let Some(lang) <- doc.readingLanguage) {
        if (!lang.isEmpty()) { return lang }
    }
    "_base"
}

private func diagPathForDecl(declPath: String): String {
    shardRequire(declPath.startsWith(DECLARATIONS_PREFIX), "invalid declaration shard path '${declPath}'")
    "diagnostics/" + declPath[DECLARATIONS_PREFIX.size..]
}

private func getCommentBucket(map: HashMap<String, CommentBucket>, lang: String): CommentBucket {
    if (let Some(existing) <- map.get(lang)) { return existing }
    let created = CommentBucket()
    map.add(lang, created)
    created
}

private func sortJsonObjects(items: ArrayList<JsonObject>, less: (JsonObject, JsonObject) -> Bool): JsonArray {
    sort(items, lessThan: less, stable: true)
    let out = JsonArray()
    for (item in items) { out.add(item) }
    out
}

private func encodeFilesAndVocab(writer: BundleWriter, header: JsonObject): Unit {
    let files = requireArray(header, "files")
    let filesPayload = JsonObject()
    filesPayload.put("schemaVersion", JsonNode.string("cjdoc.doc-ir-files/23"))
    filesPayload.put("files", files)
    writer.emit("files_table", "tables/files.json", filesPayload, files.size())
    let _ = header.remove("files")

    let vocabPayload = signatureVocabulary()
    let tokenCount = requireArray(vocabPayload, "tokens").size()
    writer.emit("signature_vocab", "tables/signature-vocab.json", vocabPayload, tokenCount)
}

private func emitModules(writer: BundleWriter, header: JsonObject): Unit {
    let mFiles = LocalFiles()
    let rawPackages = requireArray(header, "packages")
    let encPackages = JsonArray()
    for (index in 0..rawPackages.size()) {
        let pkg = rawPackages.get(index).getOrThrow().asObject()
        let reExports = requireArray(pkg, "reExports")
        for (rxIndex in 0..reExports.size()) {
            let rx = reExports.get(rxIndex).getOrThrow().asObject()
            rx.put("source", mFiles.encode(requireNode(rx, "source")))
        }
        encPackages.add(pkg)
    }
    let modules = requireArray(header, "modules")
    let externalDocs = match (header.get("externalDocumentation")) {
        case Some(node) => node
        case None => JsonArray()
    }
    let payload = JsonObject()
    payload.put("schemaVersion", JsonNode.string("cjdoc.doc-ir-modules/23"))
    payload.put("localFiles", putStrings(mFiles.paths.toArray()))
    payload.put("metadata", requireNode(header, "metadata"))
    payload.put("dependencies", requireNode(header, "dependencies"))
    payload.put("documentSets", requireNode(header, "documentSets"))
    payload.put("externalDocumentation", externalDocs)
    payload.put("modules", modules)
    payload.put("packages", encPackages)
    writer.emit("modules", "modules/modules.json", payload, modules.size())

    let _ = header.remove("metadata")
    let _ = header.remove("dependencies")
    let _ = header.remove("documentSets")
    let _ = header.remove("externalDocumentation")
    let _ = header.remove("modules")
    let _ = header.remove("packages")
}

private func encodeDeclarationForShard(d: JsonObject, dFiles: LocalFiles, dTypes: LocalTypes,
    relMod: ModuleRelations): JsonObject {
    let symbolId = requireNode(d, "id").asString()

    let rawParams = requireArray(d, "parameters")
    let encParams = JsonArray()
    for (index in 0..rawParams.size()) {
        let p = rawParams.get(index).getOrThrow().asObject()
        let ep = JsonObject()
        ep.put("name", requireNode(p, "name"))
        ep.put("typeId", dTypes.intern(requireNode(p, "type")))
        ep.put("documentation", requireNode(p, "documentation"))
        ep.put("defaultExpression", requireNode(p, "defaultExpression"))
        encParams.add(ep)
    }

    let rawReturnType = requireNode(d, "returnType")
    let returnTypeId: JsonNode = if (rawReturnType.isNull) {
        JsonNode.nullValue
    } else {
        dTypes.intern(rawReturnType)
    }

    let docNode = requireNode(d, "documentation")
    let docState = if (docNode.isNull) { "missing" } else { "available" }

    let ed = JsonObject()
    ed.put("id", JsonNode.string(symbolId))
    ed.put("kind", requireNode(d, "kind"))
    ed.put("name", requireNode(d, "name"))
    ed.put("qualifiedName", requireNode(d, "qualifiedName"))
    ed.put("ownerId", requireNode(d, "ownerId"))
    ed.put("visibility", requireNode(d, "visibility"))
    ed.put("genericParameters", requireNode(d, "genericParameters"))
    ed.put("parameters", encParams)
    ed.put("returnTypeId", returnTypeId)
    ed.put("annotations", requireNode(d, "annotations"))
    ed.put("documentationState", JsonNode.string(docState))
    ed.put("source", dFiles.encode(requireNode(d, "source")))
    ed.put("headerSpelling", requireNode(d, "headerSpelling"))
    ed.put("sourceApiSignature", encodeSignature(requireObject(d, "sourceApiSignature")))
    ed.put("semantic", requireNode(d, "semantic"))
    ed.put("origin", requireNode(d, "origin"))
    ed.put("enumNonExhaustive", requireNode(d, "enumNonExhaustive"))
    if (let Some(highlight) <- d.get("signatureHighlight")) {
        ed.put("signatureHighlight", highlight)
    }

    let typeRels = requireArray(d, "typeRelationships")
    for (index in 0..typeRels.size()) {
        let tr = typeRels.get(index).getOrThrow().asObject()
        let edge = JsonObject()
        edge.put("fromSymbolId", JsonNode.string(symbolId))
        edge.put("kind", requireNode(tr, "kind"))
        edge.put("targetTypeId", relMod.localTypes.intern(requireNode(tr, "target")))
        relMod.typeEdges.add(edge)
    }

    let symbolRels = requireArray(d, "symbolRelationships")
    for (index in 0..symbolRels.size()) {
        let sr = symbolRels.get(index).getOrThrow().asObject()
        let edge = JsonObject()
        edge.put("fromSymbolId", JsonNode.string(symbolId))
        edge.put("kind", requireNode(sr, "kind"))
        edge.put("targetDisplay", requireNode(sr, "targetDisplay"))
        edge.put("bindingState", requireNode(sr, "state"))
        edge.put("targetSymbolId", requireNode(sr, "targetSymbolId"))
        edge.put("sourceEvidence", JsonNode.string("unknown"))
        edge.put("semanticState", JsonNode.string("unavailable"))
        edge.put("navigation", JsonNode.nullValue)
        edge.put("reason", JsonNode.nullValue)
        relMod.symbolEdges.add(edge)
    }

    ed
}

private func encodeCommentsForSymbol(c: JsonObject, symbolId: String, baseLang: String,
    pkgKey: String, suffix: String, langComments: HashMap<String, CommentBucket>): JsonArray {
    let refList = ArrayList<JsonObject>()
    let baseBucket = getCommentBucket(langComments, baseLang)
    let baseShardPath = "comments/${baseLang}/${pkgKey}${suffix}.json"

    if (c.contains("plainSummary")) {
        let entry = JsonObject()
        entry.put("symbolId", JsonNode.string(symbolId))
        entry.put("form", JsonNode.string("plainSummary"))
        entry.put("rawText", requireNode(c, "rawText"))
        entry.put("plainSummary", requireNode(c, "plainSummary"))
        entry.put("defaultLanguage", requireNode(c, "defaultLanguage"))
        entry.put("fieldId", requireNode(c, "fieldId"))
        entry.put("translationState", requireNode(c, "translationState"))
        entry.put("source", baseBucket.files.encodeFlat(c))
        baseBucket.entries.add(entry)

        let cref = JsonObject()
        cref.put("language", JsonNode.string(baseLang))
        cref.put("shard", JsonNode.string(baseShardPath))
        refList.add(cref)
    } else {
        let encTags = requireArray(c, "tags")
        for (index in 0..encTags.size()) {
            let tag = encTags.get(index).getOrThrow().asObject()
            if (let Some(src) <- tag.get("source")) {
                if (!src.isNull) {
                    tag.put("source", baseBucket.files.encode(src))
                }
            }
            if (let Some(exMd) <- tag.get("exampleMarkdown")) {
                tag.put("exampleMarkdown", baseBucket.files.markdown(exMd))
            }
            if (let Some(descMd) <- tag.get("descriptionMarkdown")) {
                tag.put("descriptionMarkdown", baseBucket.files.markdown(descMd))
            }
        }

        let baseLoc = JsonArray()
        let extraLocByLang = HashMap<String, JsonArray>()
        if (let Some(locNode) <- c.get("localizedTexts")) {
            let localized = locNode.asArray()
            for (ordinal in 0..localized.size()) {
                let elt = localized.get(ordinal).getOrThrow().asObject()
                let targetLang = nonEmptyStringOrNone(elt, "language").getOrDefault({ => baseLang })
                elt.put("ordinal", JsonNode.int64(ordinal))
                elt.put("baseTextDigest", JsonNode.nullValue)
                if (targetLang == baseLang) {
                    elt.put("markdown", baseBucket.files.markdown(requireNode(elt, "markdown")))
                    if (let Some(src) <- elt.get("source")) {
                        if (!src.isNull) {
                            elt.put("source", baseBucket.files.encode(src))
                        }
                    }
                    baseLoc.add(elt)
                } else {
                    let targetBucket = getCommentBucket(langComments, targetLang)
                    elt.put("markdown", targetBucket.files.markdown(requireNode(elt, "markdown")))
                    if (let Some(src) <- elt.get("source")) {
                        if (!src.isNull) {
                            elt.put("source", targetBucket.files.encode(src))
                        }
                    }
                    let items = match (extraLocByLang.get(targetLang)) {
                        case Some(existing) => existing
                        case None =>
                            let created = JsonArray()
                            extraLocByLang.add(targetLang, created)
                            created
                    }
                    items.add(elt)
                }
            }
        }

        let entry = JsonObject()
        entry.put("symbolId", JsonNode.string(symbolId))
        entry.put("form", JsonNode.string("full"))
        entry.put("rawText", requireNode(c, "rawText"))
        entry.put("summary", requireNode(c, "summary"))
        entry.put("description", requireNode(c, "description"))
        entry.put("markdown", baseBucket.files.markdown(requireNode(c, "markdown")))
        entry.put("tags", encTags)
        entry.put("localizationScope", requireNode(c, "localizationScope"))
        entry.put("defaultLanguage", nodeOrNull(c, "defaultLanguage"))
        entry.put("localizedTexts", baseLoc)
        baseBucket.entries.add(entry)

        let baseRef = JsonObject()
        baseRef.put("language", JsonNode.string(baseLang))
        baseRef.put("shard", JsonNode.string(baseShardPath))
        refList.add(baseRef)

        for (tlang in sortedKeys(extraLocByLang)) {
            let targetBucket = getCommentBucket(langComments, tlang)
            let locEntry = JsonObject()
            locEntry.put("symbolId", JsonNode.string(symbolId))
            locEntry.put("form", JsonNode.string("localized"))
            locEntry.put("localizedTexts", extraLocByLang.get(tlang).getOrThrow())
            targetBucket.entries.add(locEntry)

            let tref = JsonObject()
            tref.put("language", JsonNode.string(tlang))
            tref.put("shard", JsonNode.string("comments/${tlang}/${pkgKey}${suffix}.json"))
            refList.add(tref)
        }
    }

    sortJsonObjects(refList, { left, right =>
        byteLess(requireNode(left, "language").asString(), requireNode(right, "language").asString())
    })
}

private func emitModuleRelations(writer: BundleWriter, modId: String, rm: ModuleRelations): Unit {
    let mkey = shardKey(modId)
    let fwd = JsonObject()
    fwd.put("schemaVersion", JsonNode.string("cjdoc.doc-ir-relations/23"))
    fwd.put("scope", JsonNode.string("declarations_and_docs_only"))
    fwd.put("moduleId", JsonNode.string(modId))
    fwd.put("localTypes", rm.localTypes.nodes)
    fwd.put("typeEdges", rm.typeEdges)
    fwd.put("symbolEdges", rm.symbolEdges)
    writer.emit("relations_forward", "relations/forward/${mkey}.json", fwd,
        rm.typeEdges.size() + rm.symbolEdges.size(), moduleId: Some(modId))

    let revList = ArrayList<JsonObject>()
    for (index in 0..rm.symbolEdges.size()) {
        let e = rm.symbolEdges.get(index).getOrThrow().asObject()
        let targetNode = requireNode(e, "targetSymbolId")
        if (!targetNode.isNull) {
            let rev = JsonObject()
            rev.put("toSymbolId", targetNode)
            rev.put("kind", requireNode(e, "kind"))
            rev.put("fromSymbolId", requireNode(e, "fromSymbolId"))
            rev.put("bindingState", requireNode(e, "bindingState"))
            rev.put("sourceEvidence", requireNode(e, "sourceEvidence"))
            rev.put("semanticState", requireNode(e, "semanticState"))
            revList.add(rev)
        }
    }
    let revEdges = sortJsonObjects(revList, { left, right =>
        let c1 = byteCompare(requireNode(left, "toSymbolId").asString(), requireNode(right, "toSymbolId").asString())
        if (c1 != 0) { return c1 < 0 }
        let c2 = byteCompare(requireNode(left, "kind").asString(), requireNode(right, "kind").asString())
        if (c2 != 0) { return c2 < 0 }
        byteLess(requireNode(left, "fromSymbolId").asString(), requireNode(right, "fromSymbolId").asString())
    })
    let revPayload = JsonObject()
    revPayload.put("schemaVersion", JsonNode.string("cjdoc.doc-ir-relations-reverse/23"))
    revPayload.put("scope", JsonNode.string("declarations_and_docs_only"))
    revPayload.put("moduleId", JsonNode.string(modId))
    revPayload.put("symbolEdges", revEdges)
    writer.emit("relations_reverse", "relations/reverse/${mkey}.json", revPayload,
        revEdges.size(), moduleId: Some(modId))
}

private func emitDiagnostics(writer: BundleWriter, doc: DocumentationSet, header: JsonObject,
    declLocations: HashMap<String, String>): Unit {
    let groups = HashMap<String, ArrayList<Int64>>()
    groups.add(GLOBAL_DIAGNOSTICS_PATH, ArrayList<Int64>())

    let diagnostics = doc.diagnostics
    for (ordinal in 0..diagnostics.size) {
        let diag = diagnostics[ordinal]
        let path = match (diag.symbolId) {
            case None => GLOBAL_DIAGNOSTICS_PATH
            case Some(sid) =>
                let loc = declLocations.get(sid)
                shardRequire(loc.isSome(), "diagnostic references unknown symbol '${sid}'")
                diagPathForDecl(loc.getOrThrow())
        }
        let bucket = match (groups.get(path)) {
            case Some(existing) => existing
            case None =>
                let created = ArrayList<Int64>()
                groups.add(path, created)
                created
        }
        bucket.add(ordinal)
    }

    let sourceLists = ["orphanDocComments", "macroInvocations", "unsupportedDeclarations"]
    for (path in sortedKeys(groups)) {
        let dgFiles = LocalFiles()
        let group = groups.get(path).getOrThrow()
        let diagArray = JsonArray()
        for (ordinal in group) {
            let sb = StringBuilder()
            appendDiagnostic(sb, diagnostics[ordinal])
            let row = parseStored(sb.toString()).asObject()
            row.put("source", dgFiles.encode(requireNode(row, "source")))
            row.put("ordinal", JsonNode.int64(ordinal))
            diagArray.add(row)
        }
        let isGlobal = path == GLOBAL_DIAGNOSTICS_PATH
        let payload = JsonObject()
        payload.put("schemaVersion", JsonNode.string("cjdoc.doc-ir-diagnostics/23"))
        payload.put("unboundSemanticDeclarations",
            if (isGlobal) { requireArray(header, "unboundSemanticDeclarations") } else { JsonArray() })
        payload.put("diagnostics", diagArray)
        for (field in sourceLists) {
            if (isGlobal) {
                let items = requireArray(header, field)
                for (index in 0..items.size()) {
                    let item = items.get(index).getOrThrow().asObject()
                    item.put("source", dgFiles.encode(requireNode(item, "source")))
                }
                payload.put(field, items)
            } else {
                payload.put(field, JsonArray())
            }
        }
        payload.put("localFiles", putStrings(dgFiles.paths.toArray()))
        writer.emit("diagnostics", path, payload, group.size)
    }

    let _ = header.remove("unboundSemanticDeclarations")
    for (field in sourceLists) {
        let _ = header.remove(field)
    }
}

private func emitPages(writer: BundleWriter, header: JsonObject): Unit {
    if (let Some(pagesNode) <- header.get("pages")) {
        let pages = pagesNode.asArray()
        let byLang = HashMap<String, ArrayList<JsonObject>>()
        for (index in 0..pages.size()) {
            let pg = pages.get(index).getOrThrow().asObject()
            pg.put("ordinal", JsonNode.int64(index))
            let plang = match (nonEmptyStringOrNone(pg, "language")) {
                case Some(lang) => lang
                case None => nonEmptyStringOrNone(pg, "defaultLanguage").getOrDefault({ => "_base" })
            }
            let list = match (byLang.get(plang)) {
                case Some(existing) => existing
                case None =>
                    let created = ArrayList<JsonObject>()
                    byLang.add(plang, created)
                    created
            }
            list.add(pg)
        }
        for (plang in sortedKeys(byLang)) {
            let pf = LocalFiles()
            let encPages = JsonArray()
            for (pg in byLang.get(plang).getOrThrow()) {
                pg.put("markdown", pf.markdown(requireNode(pg, "markdown")))
                encPages.add(pg)
            }
            let payload = JsonObject()
            payload.put("schemaVersion", JsonNode.string("cjdoc.doc-ir-pages/23"))
            payload.put("language", JsonNode.string(plang))
            payload.put("localFiles", putStrings(pf.paths.toArray()))
            payload.put("pages", encPages)
            writer.emit("pages", "pages/${plang}/pages.json", payload, encPages.size(), language: Some(plang))
        }
        let _ = header.remove("pages")
    }
}

internal func writeBundleContents(writer: BundleWriter, doc: DocumentationSet, header: JsonObject): Unit {
    encodeFilesAndVocab(writer, header)
    emitModules(writer, header)

    let decls = doc.declarations
    let pkgMap = HashMap<String, PackageKeyEntry>()
    for (index in 0..decls.size) {
        let decl = decls[index]
        let key = "${decl.moduleId}\n${decl.packageName}"
        match (pkgMap.get(key)) {
            case Some(entry) => entry.indices.add(index)
            case None =>
                let list = ArrayList<Int64>()
                list.add(index)
                pkgMap.add(key, PackageKeyEntry(decl.moduleId, decl.packageName, list))
        }
    }

    let packages = ArrayList<PackageKeyEntry>()
    for ((_, entry) in pkgMap) { packages.add(entry) }
    sort(packages, lessThan: { left, right =>
        let c = byteCompare(left.moduleId, right.moduleId)
        if (c != 0) { return c < 0 }
        byteLess(left.packageName, right.packageName)
    }, stable: true)

    let baseLang = baseLanguageOf(doc)
    let declLocations = HashMap<String, String>()
    let symbolIndexList = ArrayList<JsonObject>()
    let packageIndexEntries = JsonArray()

    var currentModId: ?String = None
    var currentRel: ?ModuleRelations = None

    for (pkg in packages) {
        let modId = pkg.moduleId
        let pkgName = pkg.packageName
        if (currentModId != Some(modId)) {
            if (let Some(prevMod) <- currentModId) {
                emitModuleRelations(writer, prevMod, currentRel.getOrThrow())
            }
            currentModId = Some(modId)
            currentRel = Some(ModuleRelations())
        }
        let relMod = currentRel.getOrThrow()

        sort(pkg.indices, lessThan: { left, right =>
            byteLess(decls[left].id, decls[right].id)
        }, stable: true)

        // Compute bucketCount from actual compact encoded bytes of this package's declarations.
        var estBytes: Int64 = 2
        var first = true
        for (idx in pkg.indices) {
            let sb = StringBuilder()
            appendSymbol(sb, decls[idx])
            if (!first) { estBytes += 1 }
            first = false
            estBytes += sb.size
        }
        var bucketCount: Int64 = 1
        while (estBytes > TARGET_SHARD_BYTES * bucketCount && bucketCount < MAX_BUCKET_COUNT) {
            bucketCount *= 2
        }

        let bucketMap = HashMap<Int64, ArrayList<Int64>>()
        let bucketIds = ArrayList<Int64>()
        if (bucketCount == 1) {
            bucketMap.add(-1, pkg.indices)
            bucketIds.add(-1)
        } else {
            for (idx in pkg.indices) {
                let bid = bucketOf(decls[idx].id, bucketCount)
                match (bucketMap.get(bid)) {
                    case Some(list) => list.add(idx)
                    case None =>
                        let list = ArrayList<Int64>()
                        list.add(idx)
                        bucketMap.add(bid, list)
                        bucketIds.add(bid)
                }
            }
            sort(bucketIds, lessThan: { left, right => left < right }, stable: true)
        }

        let pKey = packageKey(modId, pkgName)
        let pkgDeclShards = ArrayList<String>()
        let pkgCommentShards = ArrayList<JsonObject>()

        for (bid in bucketIds) {
            let bucketOpt: ?Int64 = if (bid < 0) { None } else { Some(bid) }
            let suffix = bucketSuffix(bucketOpt)
            let declPath = "${DECLARATIONS_PREFIX}${pKey}${suffix}.json"
            pkgDeclShards.add(declPath)

            let dFiles = LocalFiles()
            let dTypes = LocalTypes()
            let encodedDecls = JsonArray()
            let langComments = HashMap<String, CommentBucket>()

            for (idx in bucketMap.get(bid).getOrThrow()) {
                let decl = decls[idx]
                let sb = StringBuilder()
                appendSymbol(sb, decl)
                let raw = parseStored(sb.toString()).asObject()
                let symbolId = requireNode(raw, "id").asString()
                shardRequire(!declLocations.contains(symbolId), "duplicate symbolId '${symbolId}'")
                declLocations.add(symbolId, declPath)

                let ed = encodeDeclarationForShard(raw, dFiles, dTypes, relMod)
                encodedDecls.add(ed)

                let docNode = requireNode(raw, "documentation")
                let commRefs = if (docNode.isNull) {
                    JsonArray()
                } else {
                    encodeCommentsForSymbol(docNode.asObject(), symbolId, baseLang, pKey, suffix, langComments)
                }

                let symEntry = JsonObject()
                symEntry.put("symbolId", JsonNode.string(symbolId))
                symEntry.put("moduleId", JsonNode.string(modId))
                symEntry.put("packageName", JsonNode.string(pkgName))
                symEntry.put("kind", requireNode(raw, "kind"))
                symEntry.put("declShard", JsonNode.string(declPath))
                symEntry.put("commentShards", commRefs)
                symbolIndexList.add(symEntry)
            }

            let bucketJson: JsonNode = match (bucketOpt) {
                case Some(value) => JsonNode.int64(value)
                case None => JsonNode.nullValue
            }

            let declPayload = JsonObject()
            declPayload.put("schemaVersion", JsonNode.string("cjdoc.doc-ir-decl-shard/23"))
            declPayload.put("moduleId", JsonNode.string(modId))
            declPayload.put("packageName", JsonNode.string(pkgName))
            declPayload.put("bucket", bucketJson)
            declPayload.put("localFiles", putStrings(dFiles.paths.toArray()))
            declPayload.put("localTypes", dTypes.nodes)
            declPayload.put("declarations", encodedDecls)
            writer.emit("declarations", declPath, declPayload, encodedDecls.size(),
                moduleId: Some(modId), packageName: Some(pkgName), bucket: bucketOpt)

            for (lang in sortedKeys(langComments)) {
                let cb = langComments.get(lang).getOrThrow()
                let cpath = "comments/${lang}/${pKey}${suffix}.json"
                let commentPayload = JsonObject()
                commentPayload.put("schemaVersion", JsonNode.string("cjdoc.doc-ir-comment-shard/23"))
                commentPayload.put("language", JsonNode.string(lang))
                commentPayload.put("moduleId", JsonNode.string(modId))
                commentPayload.put("packageName", JsonNode.string(pkgName))
                commentPayload.put("bucket", bucketJson)
                commentPayload.put("localFiles", putStrings(cb.files.paths.toArray()))
                commentPayload.put("entries", cb.entries)
                writer.emit("comments", cpath, commentPayload, cb.entries.size(),
                    moduleId: Some(modId), packageName: Some(pkgName), bucket: bucketOpt, language: Some(lang))

                let pkgRef = JsonObject()
                pkgRef.put("language", JsonNode.string(lang))
                pkgRef.put("shard", JsonNode.string(cpath))
                pkgCommentShards.add(pkgRef)
            }
        }

        sort(pkgDeclShards, lessThan: { left, right => byteLess(left, right) }, stable: true)
        let sortedPkgCommentShards = sortJsonObjects(pkgCommentShards, { left, right =>
            let c = byteCompare(requireNode(left, "language").asString(), requireNode(right, "language").asString())
            if (c != 0) { return c < 0 }
            byteLess(requireNode(left, "shard").asString(), requireNode(right, "shard").asString())
        })
        let pkgEntry = JsonObject()
        pkgEntry.put("moduleId", JsonNode.string(modId))
        pkgEntry.put("packageName", JsonNode.string(pkgName))
        pkgEntry.put("bucketCount", JsonNode.int64(bucketCount))
        pkgEntry.put("declShards", putStrings(pkgDeclShards.toArray()))
        pkgEntry.put("commentShards", sortedPkgCommentShards)
        packageIndexEntries.add(pkgEntry)
    }

    if (let Some(lastMod) <- currentModId) {
        emitModuleRelations(writer, lastMod, currentRel.getOrThrow())
    }

    emitDiagnostics(writer, doc, header, declLocations)
    emitPages(writer, header)

    let sortedSymbols = sortJsonObjects(symbolIndexList, { left, right =>
        byteLess(requireNode(left, "symbolId").asString(), requireNode(right, "symbolId").asString())
    })
    let symIndexPayload = JsonObject()
    symIndexPayload.put("schemaVersion", JsonNode.string("cjdoc.doc-ir-symbol-index/23"))
    symIndexPayload.put("entries", sortedSymbols)
    writer.emit("symbol_index", "indexes/symbols.json", symIndexPayload, sortedSymbols.size())

    let pkgIndexPayload = JsonObject()
    pkgIndexPayload.put("schemaVersion", JsonNode.string("cjdoc.doc-ir-package-index/23"))
    pkgIndexPayload.put("entries", packageIndexEntries)
    writer.emit("package_index", "indexes/packages.json", pkgIndexPayload, packageIndexEntries.size())
}
