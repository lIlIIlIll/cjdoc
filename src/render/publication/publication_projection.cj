protected package cjdoc.render.publication

import cjdoc.render.codec.{ShardMaterializer, appendSymbol, encodeDocIrParts, DOC_IR_CODEC_MAX_NESTING_DEPTH}
import std.io.InputStream
import cjdoc.render.foundation.renderabilityIndex
import cjdoc.model.*
import std.collection.*
import yjson.*

// Publication projection is one bounded, deterministic transform of captured
// Doc IR. It never introduces a second documentation schema: the result is
// strict Doc IR that the canonical codec, domain validation and renderers
// accept. The transform runs on the canonical encoded tree, which can drop
// identity-bearing facts without restating every typed constructor, and then
// decodes a detached typed value so the caller's DocumentationSet is never
// mutated (diagnostics are mutable after construction).

private let PUBLICATION_AUDIENCE_EXCLUDED = "target excluded by documentation audience"
private let PUBLICATION_AUDIENCE_SCOPE =
    "document set evidence belongs to a different documentation audience"
private let PUBLICATION_DIAGNOSTIC_OMITTED =
    "Details omitted because this diagnostic has no visible declaration binding."

private func publicationAudienceRank(audience: String): ?Int64 {
    match (audience) {
        case "external" => Some(0)
        case "package" => Some(1)
        case "all" => Some(2)
        case _ => None
    }
}

private func publicationAudienceOrFail(audience: String, what: String): String {
    match (publicationAudienceRank(audience)) {
        case Some(_) => audience
        case None => throw IllegalArgumentException(
            "${what} must be external, package, or all")
    }
}

/** Lookup shared by every published surface of one projection pass. */
private class PublicationContext {
    let audience: String
    let kept: HashSet<String>
    let hidden: HashSet<String>
    let documentSetAudiences: HashMap<String, String>
    let sources = PublicationSources()
    let assets = HashSet<String>()

    init(audience: String, kept: HashSet<String>, hidden: HashSet<String>,
        documentSetAudiences: HashMap<String, String>) {
        this.audience = audience
        this.kept = kept
        this.hidden = hidden
        this.documentSetAudiences = documentSetAudiences
    }
}

private class PublicationInput <: InputStream {
    private let parts: Array<String>
    private var index: Int64 = 0
    private var offset: Int64 = 0

    init(parts: Array<String>) { this.parts = parts }

    public func read(buffer: Array<Byte>): Int64 {
        if (index == parts.size) { return 0 }
        let part = parts[index]
        let available = part.size - offset
        let count = if (available < buffer.size) { available } else { buffer.size }
        for (i in 0..count) { buffer[i] = part[offset + i] }
        offset += count
        if (offset == part.size) { index++; offset = 0 }
        count
    }
}

private class PublicationTreeCodec <: JsonCodec<JsonNode> {
    public func read(reader: JsonReader): JsonNode { reader.readNode() }
    public func write(value: JsonNode, writer: JsonWriter): Unit { GeneratedSupportV1.writeValue(value, writer) }
}

private func publicationReadOptions(depth: Int64): JsonReadOptions {
    JsonReadOptions(duplicateKeyPolicy: JsonDuplicateKeyPolicy.Reject,
        maxDepth: depth,
        maxStringBytes: DOC_IR_MAX_JSON_STRING_BYTES,
        maxBufferedValueBytes: DOC_IR_MAX_JSON_DOCUMENT_BYTES,
        maxInputBytes: DOC_IR_MAX_JSON_DOCUMENT_BYTES)
}

private func publicationParse(parts: Array<String>): JsonNode {
    let options = publicationReadOptions(DOC_IR_CODEC_MAX_NESTING_DEPTH)
    if (parts.size == 1) { return JsonNode.parse(parts[0], config: options) }
    YJson.fromJson<JsonNode>(PublicationInput(parts), codec: PublicationTreeCodec(), options: options)
}

internal func publicationObject(node: JsonNode): ?JsonObject {
    if (node.kind() != JsonKind.Object) { return None }
    Some(node.asObject())
}

internal func publicationElements(node: JsonNode, key: String): ArrayList<JsonNode> {
    let result = ArrayList<JsonNode>()
    let object = match (publicationObject(node)) {
        case Some(value) => value
        case None => return result
    }
    match (object.get(key)) {
        case Some(items) => if (items.kind() == JsonKind.Array) {
            let array = items.asArray()
            var index: Int64 = 0
            while (index < array.size()) {
                result.add(array.get(index).getOrThrow())
                index++
            }
        }
        case None => ()
    }
    result
}

private func publicationString(node: JsonNode, key: String): ?String {
    let object = match (publicationObject(node)) {
        case Some(value) => value
        case None => return None
    }
    match (object.get(key)) {
        case Some(value) => if (value.kind() == JsonKind.String) { Some(value.asString()) } else { None }
        case None => None
    }
}

internal func publicationText(node: JsonNode, key: String): String {
    publicationString(node, key).getOrDefault({ => "" })
}

internal func publicationReplaceArray(node: JsonNode, key: String,
    items: ArrayList<JsonNode>): Unit {
    let array = JsonNode.array()
    for (item in items) { array.add(item) }
    match (publicationObject(node)) {
        case Some(object) => let _ = object.put(key, array)
        case None => ()
    }
}

// A declared symbol array keeps only published SymbolIds, preserving the
// captured order so deterministic publication stays stable.
private func publicationKeepSymbolIds(node: JsonNode, key: String,
    ids: HashSet<String>): ArrayList<JsonNode> {
    let result = ArrayList<JsonNode>()
    for (item in publicationElements(node, key)) {
        if (item.kind() == JsonKind.String && ids.contains(item.asString())) { result.add(item) }
    }
    result
}

private func publicationDocumentSetAudiences(root: JsonNode): HashMap<String, String> {
    let result = HashMap<String, String>()
    for (documentSet in publicationElements(root, "documentSets")) {
        let id = publicationText(documentSet, "id")
        if (!id.isEmpty()) { result[id] = publicationText(documentSet, "audience") }
    }
    result
}

private func publicationNavigationFailure(reason: String): JsonNode {
    let failure = JsonNode.array()
    failure.add(JsonNode.string("unavailable"))
    failure.add(JsonNode.string(reason))
    failure
}

// A captured navigation decision is retired to the canonical context-free
// failure when its selected evidence would disclose an unpublished declaration
// or was captured for a different documentation audience. No rejected decision
// is upgraded; it simply stops claiming a target.
private func publicationNavigationRejection(node: JsonNode,
    context: PublicationContext): ?String {
    let symbolKey = publicationText(node, "symbolKey")
    if (!symbolKey.isEmpty() && context.hidden.contains(symbolKey)) {
        return Some(PUBLICATION_AUDIENCE_EXCLUDED)
    }
    let matchLevel = publicationText(node, "matchLevel")
    if (matchLevel != "exact" && matchLevel != "compatible") { return None }
    let documentSetId = publicationText(node, "documentSetId")
    if (documentSetId.isEmpty()) { return None }
    match (context.documentSetAudiences.get(documentSetId)) {
        case Some(audience) => if (audience != context.audience) { return Some(PUBLICATION_AUDIENCE_SCOPE) }
        case None => ()
    }
    None
}

private func publicationSanitizeNavigation(node: JsonNode,
    context: PublicationContext): JsonNode {
    match (node.kind()) {
        case JsonKind.Array =>
            let array = node.asArray()
            var index: Int64 = 0
            while (index < array.size()) {
                array.set(index, publicationSanitizeNavigation(array.get(index).getOrThrow(), context))
                index++
            }
            node
        case JsonKind.Object =>
            let object = node.asObject()
            if (object.contains("matchLevel") && object.contains("reason")) {
                match (publicationNavigationRejection(node, context)) {
                    case Some(reason) => return publicationNavigationFailure(reason)
                    case None => ()
                }
            }
            var index: Int64 = 0
            while (index < object.size()) {
                let key = object.nameAt(index)
                object.put(key, publicationSanitizeNavigation(object.valueAt(index), context))
                index++
            }
            node
        case _ => node
    }
}

private func publicationSanitizeNavigationTree(root: JsonNode,
    context: PublicationContext): Unit {
    match (publicationObject(root)) {
        case Some(object) =>
            var index: Int64 = 0
            while (index < object.size()) {
                let key = object.nameAt(index)
                object.put(key, publicationSanitizeNavigation(object.valueAt(index), context))
                index++
            }
        case None => ()
    }
}

private func publicationRetireSelected(node: JsonNode): JsonNode {
    match (node.kind()) {
        case JsonKind.Array =>
            let array = node.asArray()
            var index: Int64 = 0
            while (index < array.size()) {
                array.set(index, publicationRetireSelected(array.get(index).getOrThrow()))
                index++
            }
            node
        case JsonKind.Object =>
            let object = node.asObject()
            let matchLevel = publicationText(node, "matchLevel")
            if ((matchLevel == "exact" || matchLevel == "compatible") &&
                object.contains("reason")) {
                // A selected link whose page lost its occurrence context can no
                // longer prove its module association, so it stops claiming one.
                return publicationNavigationFailure(PUBLICATION_AUDIENCE_SCOPE)
            }
            var index: Int64 = 0
            while (index < object.size()) {
                let key = object.nameAt(index)
                object.put(key, publicationRetireSelected(object.valueAt(index)))
                index++
            }
            node
        case _ => node
    }
}

private func publicationRetireSelectedNavigation(page: JsonNode): Unit {
    match (publicationObject(page)) {
        case Some(object) =>
            var index: Int64 = 0
            while (index < object.size()) {
                let key = object.nameAt(index)
                object.put(key, publicationRetireSelected(object.valueAt(index)))
                index++
            }
        case None => ()
    }
}

// A local reference identity embeds the hidden target SymbolId. Replace it with
// the same opaque identifier for every language variant and projected tag so
// that translation pairing survives without disclosing the hidden identity.
private func publicationRedactFieldIds(declaration: JsonNode, hidden: HashSet<String>): Unit {
    let declarationObject = match (publicationObject(declaration)) {
        case Some(value) => value
        case None => return
    }
    let comment = match (declarationObject.get("documentation")) {
        case Some(value) => value
        case None => return
    }
    if (comment.kind() != JsonKind.Object) { return }
    let declarationId = publicationText(declaration, "id")
    let fields = ArrayList<JsonNode>()
    fields.add(all: publicationElements(comment, "localizedTexts"))
    fields.add(all: publicationElements(comment, "tags"))
    let reserved = HashSet<String>()
    for (field in fields) {
        let identity = publicationText(field, "fieldId")
        if (!identity.isEmpty()) { let _ = reserved.add(identity) }
    }
    let replacements = HashMap<String, String>()
    for (field in fields) {
        // A projected tag names its kind with `name`; a localized field uses `kind`.
        let kind = match (publicationString(field, "kind")) {
            case Some(value) => value
            case None => publicationText(field, "name")
        }
        if (kind != "see" && kind != "throws") { continue }
        let identity = publicationText(field, "fieldId")
        let prefix = declarationId + ":doc:" + kind + ":"
        if (!identity.startsWith(prefix)) { continue }
        if (!hidden.contains(identity[prefix.size..])) { continue }
        if (replacements.contains(identity)) { continue }
        // Full SHA-256 over the identity string keeps the mapping opaque while
        // the scratch-padded helper avoids copying the whole input.
        let base = prefix + "opaque:" + contractFingerprint(identity)
        var candidate = base
        var suffix: Int64 = 0
        while (reserved.contains(candidate)) {
            suffix++
            candidate = base + ":" + suffix.toString()
        }
        let _ = reserved.add(candidate)
        replacements[identity] = candidate
    }
    if (replacements.isEmpty()) { return }
    for (field in fields) {
        match (replacements.get(publicationText(field, "fieldId"))) {
            case Some(candidate) => match (publicationObject(field)) {
                case Some(object) => object.put("fieldId", JsonNode.string(candidate))
                case None => ()
            }
            case None => ()
        }
    }
}

// Drop identity-bearing references to unpublished declarations. Author text,
// source attribution and selected language stay untouched: only evidence is
// removed, and no unknown state is upgraded into a resolved claim.
private func publicationSanitizeReferences(node: JsonNode, hidden: HashSet<String>,
    assets: HashSet<String>): Unit {
    match (node.kind()) {
        case JsonKind.Array =>
            let array = node.asArray()
            var index: Int64 = 0
            while (index < array.size()) {
                publicationSanitizeReferences(array.get(index).getOrThrow(), hidden, assets)
                index++
            }
        case JsonKind.Object =>
            let object = node.asObject()
            if (publicationText(node, "kind") == "image") {
                let literal = publicationText(node, "literal")
                if (!literal.isEmpty()) { let _ = assets.add(literal) }
            }
            if (let Some(macroId) <- publicationString(node, "macroSymbolId")) {
                if (hidden.contains(macroId)) { object.put("macroSymbolId", JsonNode.nullValue) }
            }
            // Semantic-link metadata encodes its local target as `targetSymbolId`
            // next to `externalUrl` and `semanticNavigation`.
            let semanticLink = object.contains("semanticNavigation") && object.contains("externalUrl")
            if (let Some(targetId) <- publicationString(node, "targetSymbolId")) {
                if (hidden.contains(targetId)) {
                    object.put("targetSymbolId", JsonNode.nullValue)
                    if (semanticLink) {
                        object.put("state", JsonNode.string("unavailable"))
                        object.put("externalUrl", JsonNode.nullValue)
                        object.put("semanticNavigation", JsonNode.nullValue)
                    } else if (object.contains("referenceState")) {
                        object.put("referenceState", JsonNode.string("unavailable"))
                    } else {
                        object.put("state", JsonNode.string("unavailable"))
                    }
                }
            }
            var index: Int64 = 0
            while (index < object.size()) {
                publicationSanitizeReferences(object.valueAt(index), hidden, assets)
                index++
            }
        case _ => ()
    }
}

private func publicationProjectDeclarations(kept: Array<SymbolDoc>, context: PublicationContext,
    redact: Bool, bundle!: Bool = false): ShardMaterializer {
    let decoder = ShardMaterializer(bundle: bundle)
    let hidden = context.hidden
    // The document object and declarations array account for two outer levels.
    let options = publicationReadOptions(DOC_IR_CODEC_MAX_NESTING_DEPTH - 2)
    for (symbol in kept) {
        let out = StringBuilder()
        appendSymbol(out, symbol)
        let declaration = JsonNode.parse(out.toString(), config: options)
        if (!hidden.isEmpty()) {
            if (redact) { publicationRedactFieldIds(declaration, hidden) }
            // A reverse display is generated from the hidden declaration itself.
            // Clearing its ID alone would still publish the name on replay.
            let relations = declaration.asObject().get("symbolRelationships").getOrThrow().asArray()
            if (relations.size() > 0) {
                let visible = ArrayList<JsonNode>()
                for (i in 0..relations.size()) {
                    let relation = relations.get(i).getOrThrow()
                    if (isReverseTypeKind(publicationText(relation, "kind")) &&
                        hidden.contains(publicationText(relation, "targetSymbolId"))) { continue }
                    visible.add(relation)
                }
                if (visible.size != relations.size()) {
                    publicationReplaceArray(declaration, "symbolRelationships", visible)
                }
            }
        }
        context.sources.remember(declaration)
        publicationSanitizeReferences(declaration, hidden, context.assets)
        publicationSanitizeNavigationTree(declaration, context)
        decoder.addDeclaration(declaration)
    }
    decoder
}

private func publicationProjectExternalDocumentation(root: JsonNode, kept: HashSet<String>): Unit {
    let object = match (publicationObject(root)) {
        case Some(value) => value
        case None => return
    }
    // Absent metadata stays absent instead of becoming an empty published array.
    if (!object.contains("externalDocumentation")) { return }
    let retained = ArrayList<JsonNode>()
    for (reference in publicationElements(root, "externalDocumentation")) {
        if (kept.contains(publicationText(reference, "symbolId"))) { retained.add(reference) }
    }
    publicationReplaceArray(root, "externalDocumentation", retained)
}

private func publicationProjectDiagnostics(documentation: DocumentationSet, kept: HashSet<String>,
    redact: Bool): Array<Diagnostic> {
    let retained = ArrayList<Diagnostic>()
    for (item in documentation.diagnostics) {
        if (let Some(id) <- item.symbolId) {
            if (!kept.contains(id)) { continue }
        }
        // Unbound details have no proven audience. Copy even unchanged rows:
        // the producer's private highlight failure flag is not a captured fact.
        let message = if (redact && item.symbolId.isNone()) { PUBLICATION_DIAGNOSTIC_OMITTED } else { item.message }
        retained.add(Diagnostic(item.severity, item.code, message, source: item.source, symbolId: item.symbolId))
    }
    retained.toArray()
}

private func publicationProjectPackages(root: JsonNode, kept: HashSet<String>): Unit {
    for (pkg in publicationElements(root, "packages")) {
        publicationReplaceArray(pkg, "symbolIds", publicationKeepSymbolIds(pkg, "symbolIds", kept))
        let reExports = ArrayList<JsonNode>()
        for (reExport in publicationElements(pkg, "reExports")) {
            let capturedBindings = publicationElements(reExport, "bindings")
            let bindings = ArrayList<JsonNode>()
            for (binding in capturedBindings) {
                let targets = publicationKeepSymbolIds(binding, "targetSymbolIds", kept)
                if (targets.isEmpty()) { continue }
                publicationReplaceArray(binding, "targetSymbolIds", targets)
                bindings.add(binding)
            }
            publicationReplaceArray(reExport, "bindings", bindings)
            // Losing every captured binding removes the evidence behind a
            // resolved symbol re-export; an `all` re-export never listed
            // bindings and keeps its captured state.
            if (publicationText(reExport, "kind") != "packageAlias" &&
                !capturedBindings.isEmpty() && bindings.isEmpty()) {
                match (publicationObject(reExport)) {
                    case Some(object) => object.put("state", JsonNode.string("unavailable"))
                    case None => ()
                }
            }
            reExports.add(reExport)
        }
        publicationReplaceArray(pkg, "reExports", reExports)
    }
}

// Mirrors the validator's page occurrence context: captured target modules
// first, then the single root module (or the sole module). Without one, selected
// navigation evidence has no provable module association.
private func publicationPageRootModule(root: JsonNode): String {
    var rootModule = ""
    var rootCount: Int64 = 0
    var moduleCount: Int64 = 0
    var soleModule = ""
    for (module in publicationElements(root, "modules")) {
        soleModule = publicationText(module, "id")
        moduleCount++
        if (publicationText(module, "role") == "root") {
            rootModule = soleModule
            rootCount++
        }
    }
    if (rootCount == 1) { return rootModule }
    if (rootCount == 0 && moduleCount == 1) { return soleModule }
    ""
}

private func publicationPageModule(root: JsonNode, page: JsonNode,
    modules: HashMap<String, String>): String {
    var moduleId = ""
    var hasTarget = false
    for (id in publicationElements(page, "targetSymbolIds")) {
        if (id.kind() != JsonKind.String) { continue }
        let declarationModule = modules.get(id.asString())
        if (declarationModule.isNone()) { continue }
        let selected = declarationModule.getOrThrow()
        if (!hasTarget) {
            hasTarget = true
            moduleId = selected
        } else if (moduleId != selected) {
            return ""
        }
    }
    if (!hasTarget) { return publicationPageRootModule(root) }
    moduleId
}

private func publicationProjectPages(root: JsonNode, context: PublicationContext): Unit {
    let object = match (publicationObject(root)) {
        case Some(value) => value
        case None => return
    }
    // Pages are an optional additive property; an absent list stays absent.
    if (!object.contains("pages")) { return }
    let modules = context.sources.moduleBySymbol
    let kept = context.kept
    for (page in publicationElements(root, "pages")) {
        let capturedTargets = publicationElements(page, "targetSymbolIds").size
        publicationReplaceArray(page, "targetSymbolIds",
            publicationKeepSymbolIds(page, "targetSymbolIds", kept))
        let retainedTargets = publicationElements(page, "targetSymbolIds").size
        // Losing every captured target moves the page onto the fallback module
        // context, so selected evidence tied to the dropped targets can no longer
        // prove a module association.
        if ((capturedTargets > 0 && retainedTargets == 0) ||
            publicationPageModule(root, page, modules).isEmpty()) {
            publicationRetireSelectedNavigation(page)
        }
        for (binding in publicationElements(page, "bindings")) {
            let target = publicationString(binding, "targetSymbolId")
            var missingTarget = false
            if (let Some(targetId) <- target) { missingTarget = !kept.contains(targetId) }
            if (publicationText(binding, "state") != "unavailable" && !missingTarget) { continue }
            // The page keeps its captured content; the local association loses
            // the target and selector. A resolved navigation cannot describe an
            // unavailable association, so it is retired to its canonical failure
            // instead of naming a declaration that is no longer published.
            match (publicationObject(binding)) {
                case Some(object) =>
                    object.put("target", JsonNode.string(""))
                    object.put("selector", JsonNode.string(""))
                    object.put("state", JsonNode.string("unavailable"))
                    object.put("targetSymbolId", JsonNode.nullValue)
                    let navigation = object.get("navigation")
                    match (navigation) {
                        case Some(value) => if (publicationText(value, "state") == "resolved") {
                            object.put("navigation", publicationNavigationFailure(
                                PUBLICATION_AUDIENCE_EXCLUDED))
                        }
                        case None => ()
                    }
                case None => ()
            }
        }
    }
}

private func publicationProjectAssets(root: JsonNode, assets: HashSet<String>): Unit {
    let retained = ArrayList<JsonNode>()
    for (asset in publicationElements(root, "assets")) {
        if (assets.contains(publicationText(asset, "id")) ||
            assets.contains(publicationText(asset, "sourcePath"))) {
            retained.add(asset)
        }
    }
    publicationReplaceArray(root, "assets", retained)
}

private func publicationProjectMetadata(root: JsonNode, retained: DocumentationMetadata,
    kept: HashSet<String>): Unit {
    let metadataNode = root.asObject().get("metadata").getOrThrow()
    let retainedGroups = HashSet<String>()
    for (group in retained.groups) {
        let _ = retainedGroups.add(documentationMetadataGroupKey(group.moduleId, group.packageName,
            group.ownerId, group.id))
    }
    let groups = ArrayList<JsonNode>()
    for (groupNode in publicationElements(metadataNode, "groups")) {
        let groupObject = groupNode.asObject()
        let ownerNode = groupObject.get("ownerId").getOrThrow()
        let ownerId = if (ownerNode.isNull) { None<String> } else { Some(ownerNode.asString()) }
        let key = documentationMetadataGroupKey(publicationText(groupNode, "moduleId"),
            publicationText(groupNode, "packageName"), ownerId, publicationText(groupNode, "id"))
        if (retainedGroups.contains(key)) { groups.add(groupNode) }
    }
    publicationReplaceArray(metadataNode, "groups", groups)

    let retainedTags = HashSet<String>()
    for (tag in retained.tags) {
        let _ = retainedTags.add(documentationMetadataTagKey(tag.moduleId, tag.id))
    }
    let tags = ArrayList<JsonNode>()
    for (tagNode in publicationElements(metadataNode, "tags")) {
        let key = documentationMetadataTagKey(publicationText(tagNode, "moduleId"),
            publicationText(tagNode, "id"))
        if (retainedTags.contains(key)) { tags.add(tagNode) }
    }
    publicationReplaceArray(metadataNode, "tags", tags)

    let fields = ArrayList<JsonNode>()
    for (field in publicationElements(metadataNode, "fields")) {
        let uses = ArrayList<JsonNode>()
        for (use in publicationElements(field, "uses")) {
            if (kept.contains(publicationText(use, "symbolId"))) { uses.add(use) }
        }
        if (uses.isEmpty()) { continue }
        publicationReplaceArray(field, "uses", uses)
        fields.add(field)
    }
    publicationReplaceArray(metadataNode, "fields", fields)
}

private func publicationProjectTree(root: JsonNode, context: PublicationContext,
    redact: Bool, metadata: DocumentationMetadata, diagnostics: Array<Diagnostic>): Unit {
    let hidden = context.hidden
    if (redact) {
        // Unbound author surfaces have no declaration whose audience is proven.
        for (key in ["orphanDocComments", "unsupportedDeclarations", "macroInvocations",
            "unboundSemanticDeclarations"]) {
            publicationReplaceArray(root, key, ArrayList<JsonNode>())
        }
    }
    publicationProjectExternalDocumentation(root, context.kept)
    publicationProjectPackages(root, context.kept)
    publicationProjectPages(root, context)
    publicationProjectFileProvenance(root, redact, diagnostics, context.sources)
    publicationSanitizeReferences(root, hidden, context.assets)
    publicationProjectAssets(root, context.assets)
    publicationSanitizeNavigationTree(root, context)
    publicationProjectMetadata(root, metadata, context.kept)
}

/**
 * Project captured documentation into an audience-safe detached publication.
 *
 * The caller's documentation set is never mutated: selection runs on its
 * canonical encoding and a freshly decoded value is returned, so a later
 * change to the caller's own set cannot alter a projection. Renderability and
 * extension-container visibility come from the renderer's own projection, so
 * publication and rendering cannot disagree. Hidden declarations, their package
 * listings, re-export targets, page associations, macro provenance and
 * reference identities are removed or left unsatisfied; visible declarations
 * keep their captured documentation, source attribution, selected language,
 * semantic states and navigation facts. Author-visible prose is preserved
 * exactly as captured, even when the author named a non-public declaration,
 * because publishing author text is not an identity claim.
 *
 * @param documentation Captured documentation to project.
 * @param audience Optional equal or narrower audience. Widening the captured
 * audience is rejected; absent keeps the captured configuration.
 * @return Strict, detached Doc IR valid for the existing codec and renderer.
 */
private func projectPublicationTree(documentation: DocumentationSet,
    configured: String, selected: String, bundle!: Bool = false): DocumentationSet {
    let root = publicationParse(encodeDocIrParts(documentation, publicationBody: true,
        bundleValidation: bundle))
    let documentSetAudiences = publicationDocumentSetAudiences(root)
    let redact = publicationAudienceRank(selected).getOrThrow() < 2
    // Select against the requested audience before changing the detached JSON.
    // Strict decoding only sees the final tree, never a narrowed configuration
    // alongside field uses (or link evidence) from the wider audience.
    let renderable = renderabilityIndex(documentation, indexSymbols(documentation), selected)
    if (selected != configured) {
        root.asObject().get("configuration").getOrThrow().asObject()
            .put("audience", JsonNode.string(selected))
    }
    let kept = HashSet<String>()
    for ((id, visible) in renderable where visible) { let _ = kept.add(id) }
    let hidden = HashSet<String>()
    for (declaration in documentation.declarations) {
        if (!kept.contains(declaration.id)) { let _ = hidden.add(declaration.id) }
    }
    let context = PublicationContext(selected, kept, hidden, documentSetAudiences)
    let keptDeclarations = ArrayList<SymbolDoc>()
    for (declaration in documentation.declarations where kept.contains(declaration.id)) {
        keptDeclarations.add(declaration)
    }
    let visible = keptDeclarations.toArray()
    let metadata = documentationMetadataForDeclarations(documentation.metadata, visible)
    let diagnostics = publicationProjectDiagnostics(documentation, kept, redact)
    let decoder = publicationProjectDeclarations(visible, context, redact, bundle: bundle)
    publicationProjectTree(root, context, redact, metadata, diagnostics)
    decoder.finish(root, diagnostics)
}

private func selectPublicationAudience(documentation: DocumentationSet,
    audience: ?String): (String, String) {
    let configured = publicationAudienceOrFail(documentation.configuration.audience,
        "documentation audience")
    let selected = match (audience) {
        case Some(requested) =>
            let requestedRank = match (publicationAudienceRank(requested)) {
                case Some(rank) => rank
                case None => throw IllegalArgumentException(
                    "publication audience must be external, package, or all")
            }
            if (requestedRank > publicationAudienceRank(configured).getOrThrow()) {
                throw IllegalArgumentException(
                    "publication projection cannot widen the captured audience '${configured}'")
            }
            requested
        case None => configured
    }
    (configured, selected)
}

public func projectPublicationDocumentation(documentation: DocumentationSet,
    audience!: ?String = None): DocumentationSet {
    let (configured, selected) = selectPublicationAudience(documentation, audience)
    // Projection owns this detached DOM. Validate that exact tree rather than
    // allocating a second contiguous document just to parse it back.
    projectPublicationTree(documentation, configured, selected)
}

/** Audience-safe publication projection validated under sharded bundle budgets. */
protected func projectBundlePublicationDocumentation(documentation: DocumentationSet,
    audience!: ?String = None): DocumentationSet {
    let (configured, selected) = selectPublicationAudience(documentation, audience)
    projectPublicationTree(documentation, configured, selected, bundle: true)
}
