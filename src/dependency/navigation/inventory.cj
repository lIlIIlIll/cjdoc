protected package cjdoc.dependency.navigation

import cjdoc.dependency.graph.DependencyGraphIndex

import cjdoc.filesystem.readTextBounded
import cjdoc.filesystem.safeSourceRepositoryPath
import cjdoc.manifest.decodeTomlString
import std.collection.*
import std.fs.*
import oros.json.*
import cjdoc.model.*

internal let EXTERNAL_DOC_INDEX_MAX_BYTES: Int64 = 8 * 1024 * 1024
internal let EXTERNAL_DOC_CONFIG_MAX_BYTES: Int64 = 64 * 1024
internal let EXTERNAL_DOC_TOTAL_MAX_BYTES: Int64 = 32 * 1024 * 1024
internal let EXTERNAL_DOC_WARNING_LIMIT: Int64 = 4096

// One generation owns this budget, including catalogs and legacy inventories.
// Reservations survive failed reads/parses: malformed inputs cannot reset it.
protected class ExternalDocInventoryBudget {
    private var bytes: Int64 = 0
    private var inventories: Int64 = 0
    private var documentSets: Int64 = 0
    private var dependencyEdges: Int64 = 0
    private var invalidHrefBatches: Int64 = 0

    protected func reserveInventories(count: Int64): Unit {
        if (count < 0 || count > 256 - inventories || count > 256 - documentSets) {
            throw IllegalArgumentException("documentation set budget exceeded")
        }
        inventories += count
        documentSets += count
    }

    func reserveAdditionalDocumentSets(count: Int64): Unit {
        if (count < 0 || count > 256 - documentSets) {
            throw IllegalArgumentException("documentation set budget exceeded")
        }
        documentSets += count
    }

    func reserveDependencyEdges(count: Int64): Unit {
        if (count < 0 || count > 100000 - dependencyEdges) {
            throw IllegalArgumentException("external dependency graph edge budget exceeded")
        }
        dependencyEdges += count
    }

    func reserveHrefBatch(): Bool {
        // The binder folds overflow positions into the last warning for the index.
        if (invalidHrefBatches >= EXTERNAL_DOC_WARNING_LIMIT) { return false }
        invalidHrefBatches++
        true
    }

    func reserveFileBytes(path: Path): Int64 {
        let info = FileInfo(path)
        let size = info.size
        if (!info.isRegular() || info.isSymbolicLink() || size < 0 ||
            size > EXTERNAL_DOC_INDEX_MAX_BYTES || size > EXTERNAL_DOC_TOTAL_MAX_BYTES - bytes) {
            throw IllegalArgumentException("external inventory byte budget exceeded")
        }
        bytes += size
        size
    }
}

internal class ExternalDocInventory {
    let resolver: ExternalDocResolver
    let path: Path
    var readLimit: Int64 = -1
    init(resolver: ExternalDocResolver, path: Path) {
        this.resolver = resolver; this.path = path
    }
}

// A warning can carry several short record names within the same 512-byte
// label budget. Keep names separate until we know whether batching is needed.
internal class InvalidHrefBatch {
    let names = ArrayList<String>()
    private var bytes: Int64 = 0

    func append(name: String): Bool {
        let cost = name.size + if (names.isEmpty()) { 0 } else { 4 }
        if (bytes + cost > 512) { return false }
        bytes += cost
        names.add(name)
        true
    }
}

// Bound warnings, not record coverage. Compact safe names from this index
// into one buffer; anonymous rows only cost a range, never a user label.
internal class InvalidHrefOverflow {
    private let names = StringBuilder()
    private let ranges = StringBuilder()
    private var first: Int64 = 0
    private var last: Int64 = 0

    func add(position: Int64, label: String): Unit {
        if (!label.isEmpty()) {
            if (names.size > 0) { names.append("', '") }
            names.append(label)
        }
        if (first == 0 || position != last + 1) {
            if (first != 0) {
                ranges.append(current())
                ranges.append(", ")
            }
            first = position
        }
        last = position
    }

    private func current(): String {
        if (first == last) { "record #${first}" } else { "records #${first}-#${last}" }
    }

    func appendTo(tail: ArrayList<String>): Unit {
        if (names.size > 0) { tail.add(names.toString()) }
        tail.add(ranges.toString() + current())
    }
}

protected class ExternalDocResolver {
    protected let name: String
    protected let baseUrl: String
    protected let version: ?String
    protected let indexPath: String
    protected var fingerprint: String
    protected var format: String
    protected var state: String
    protected var reason: String
    protected var legacyReference: Bool = false
    var expectedFingerprint: String = ""
    protected var inventoryPinned: Bool = false
    protected var sourceGraph: ?DependencyGraphIndex = None
    private let targets = HashMap<String, String>()
    protected let documentSets = ArrayList<DocumentSetIdentity>()
    protected let entries = HashMap<String, ArrayList<ExternalDocEntry>>()
    protected let documentSetIds = HashMap<String, String>()
    let entryKeys = HashSet<String>()
    protected var priority: Int64 = 0
    protected let compatibilityMappings = HashMap<String, String>()
    let invalidHrefRecords = ArrayList<InvalidHrefBatch>()
    var invalidHrefOverflow: ?InvalidHrefOverflow = None
    var invalidHrefCount: Int64 = 0

    protected init(name: String, baseUrl: String, state!: String = "available", reason!: String = "",
        version!: ?String = None, indexPath!: String = "", fingerprint!: String = "", format!: String = "") {
        this.name = name
        this.baseUrl = baseUrl
        this.version = version
        // Only ExternalDocInventory needs the host path. The resolver label
        // is shared by diagnostics and published references, even on failure.
        this.indexPath = externalIndexLabel(indexPath)
        this.fingerprint = fingerprint
        this.format = format
        this.state = state
        this.reason = reason
    }

    func addTarget(key: String, url: String): Unit {
        if (key.isEmpty()) { return }
        match (targets.get(key)) {
            case Some(existing) => if (existing != url) { targets[key] = "" }
            case None => targets[key] = url
        }
    }

    protected func matchTarget(target: String): (String, Bool) {
        // Parsing can record diagnostics before a later entry invalidates the
        // inventory. Its partially read URLs are not available for navigation.
        if (state != "available") { return ("", false) }
        match (targets.get(target)) {
            case Some(url) => (url, url.isEmpty())
            case None => ("", false)
        }
    }
}

private func externalTomlValue(value: String, isIndex: Bool): String {
    var cleaned = value.trimAscii()
    if (isIndex && (cleaned.startsWith("\"") || cleaned.startsWith("'"))) {
        let decoded = decodeTomlString(cleaned, 0)
        if (!decoded.invalid) {
            let tail = cleaned[decoded.nextOffset..].trimAscii()
            if (tail.isEmpty() || tail.startsWith("#")) {
                return decoded.value.getOrDefault({ => "" })
            }
        }
    }
    // Keep legacy unquoted values and old index spellings that use a raw backslash.
    match (cleaned.indexOf("#")) {
        case Some(index) => cleaned = cleaned[..index].trimAscii()
        case None => ()
    }
    if (cleaned.startsWith("\"") && cleaned.endsWith("\"") && cleaned.size >= 2) {
        return cleaned.removePrefix("\"").removeSuffix("\"")
    }
    cleaned
}


private func safeExternalBaseUrl(value: String): Bool {
    safeDependencyExternalBase(value)
}

internal func safeExternalHref(baseUrl: String, href: String): ?String {
    safeDependencyExternalHref(baseUrl, href)
}

private func externalDocFingerprint(value: String): String {
    contractFingerprint(value)
}

private func jsonObjectField(object: JsonObject, key: String): ?JsonNode {
    object.get(key)
}

private func jsonStringField(object: JsonObject, key: String): ?String {
    match (jsonObjectField(object, key)) {
        case Some(value) => try { Some(value.asString()) } catch (_: Exception) { None }
        case None => None
    }
}

// Never publish the rejected URL or let a record name split a diagnostic line.
private func externalRecordLabel(object: JsonObject, index: Int64): String {
    var prefix = ""
    for (field in ["qualifiedName", "name", "id", "canonicalId"]) {
        if (let Some(value) <- jsonStringField(object, field)) {
            if (value.isEmpty() || value.contains("/") || value.contains("\\") ||
                hasExternalDiagnosticControl(value)) { continue }
            if (value.size <= 512) { return value }
            if (prefix.isEmpty()) {
                // Leave room for the array position without splitting a UTF-8 rune.
                var end = 480
                while ((value[end] & 0xC0) == 0x80) { end-- }
                prefix = value[..end] + "... "
            }
        }
    }
    if (prefix.isEmpty()) { "" } else { "${prefix}(record #${index + 1})" }
}

private func hasExternalDiagnosticControl(value: String): Bool {
    for (rune in value.runes()) {
        let code = UInt32(rune)
        if (code < 0x20 || (code >= 0x7f && code <= 0x9f) ||
            code == 0x2028 || code == 0x2029) { return true }
    }
    false
}

internal func checkedExternalEntryHref(resolver: ExternalDocResolver, object: JsonObject,
    index: Int64, budget: ExternalDocInventoryBudget): ?String {
    let href: ?String = match (jsonObjectField(object, "href")) {
        case Some(node) => try { Some(node.asString()) } catch (_: Exception) { None }
        case None => None
    }
    let url: ?String = match (href) {
        case Some(value) => safeExternalHref(resolver.baseUrl, value)
        case None => None
    }
    if (url.isNone()) {
        resolver.invalidHrefCount++
        let name = externalRecordLabel(object, index)
        if (let Some(overflow) <- resolver.invalidHrefOverflow) {
            overflow.add(index + 1, name)
            return None
        }
        let batches = resolver.invalidHrefRecords
        let label = if (name.isEmpty()) { "(record #${index + 1})" } else { name }
        if (!batches.isEmpty() && batches[batches.size - 1].append(label)) { return None }
        if (budget.reserveHrefBatch()) {
            let batch = InvalidHrefBatch()
            let _ = batch.append(label)
            batches.add(batch)
        } else {
            let overflow = InvalidHrefOverflow()
            overflow.add(index + 1, name)
            resolver.invalidHrefOverflow = Some(overflow)
        }
    }
    url
}

private func safeExternalDiagnosticPath(path: String): Bool {
    // This label is text, not an href: filenames can contain spaces or Unicode.
    path.size <= 512 && !path.contains(":") && safeSourceRepositoryPath(path) &&
        !hasExternalDiagnosticControl(path)
}

private func externalDiagnosticDriveLabel(name: String): Bool {
    if (name.size < 2 || name[1] != b':') { return false }
    let initial = name[0]
    (initial >= b'A' && initial <= b'Z') || (initial >= b'a' && initial <= b'z')
}

private func externalIndexLabel(value: String): String {
    if (value.isEmpty() || safeExternalDiagnosticPath(value.removePrefix("./"))) { return value }
    let name = Path(value).fileName
    // On POSIX a backslash can be part of a real leaf, but a whole Windows
    // drive or rooted path can also survive fileName unchanged.
    if (!name.isEmpty() && name.size <= 512 && name != "." && name != ".." &&
        !name.startsWith("\\") && !name.contains("/") && !externalDiagnosticDriveLabel(name) &&
        !hasExternalDiagnosticControl(name)) { return name }
    "configured index"
}

internal func externalDiagnosticIndexLabel(resolver: ExternalDocResolver): String {
    if (resolver.indexPath.isEmpty()) { return "configured index" }
    resolver.indexPath.removePrefix("./")
}


private func addExternalEntry(resolver: ExternalDocResolver, object: JsonObject,
    index: Int64, budget: ExternalDocInventoryBudget): Unit {
    let url = match (checkedExternalEntryHref(resolver, object, index, budget)) {
        case Some(value) => value
        case None => return
    }
    for (key in ["id", "canonicalId", "qualifiedName", "name"]) {
        match (jsonStringField(object, key)) {
            case Some(value) => resolver.addTarget(value, url)
            case None => ()
        }
    }
}

private func parseExternalIndex(resolver: ExternalDocResolver, indexText: String,
    budget: ExternalDocInventoryBudget): Unit {
    resolver.fingerprint = externalDocFingerprint(indexText)
    if (!resolver.expectedFingerprint.isEmpty() && resolver.fingerprint != resolver.expectedFingerprint) {
        resolver.state = "unavailable"
        resolver.reason = "inventory SHA-256 does not match the independently supplied host pin"
        return
    }
    resolver.inventoryPinned = !resolver.expectedFingerprint.isEmpty()
    let parsed = JsonNode.parse(indexText,
        config: JsonReadOptions(duplicateKeyPolicy: JsonDuplicateKeyPolicy.Reject,
            maxDepth: 32, maxStringBytes: EXTERNAL_DOC_INDEX_MAX_BYTES,
            maxBufferedValueBytes: EXTERNAL_DOC_INDEX_MAX_BYTES,
            maxInputBytes: EXTERNAL_DOC_INDEX_MAX_BYTES))
    let object = parsed.asObject()
    let schemaVersion = jsonStringField(object, "schemaVersion").getOrDefault({ => "" })
    resolver.format = schemaVersion
    if (schemaVersion != "cjdoc.symbol-index/1" && schemaVersion != "cjdoc.symbol-index/2") {
        resolver.state = "unavailable"
        resolver.reason = "external documentation index schema is stale"
        return
    }
    if (schemaVersion == "cjdoc.symbol-index/2") { readExternalDocumentSets(resolver, object, budget) }
    if (schemaVersion == "cjdoc.symbol-index/2") { readExternalDependencyGraph(resolver, object, budget) }
    if (let Some(version) <- resolver.version) {
        if (jsonStringField(object, "version") != Some(version)) {
            resolver.state = "unavailable"
            resolver.reason = "external documentation index version is stale"
            return
        }
    }
    let entries = match (jsonObjectField(object, "symbols")) {
        case Some(value) => value.asArray()
        case None => object.get("entries").getOrThrow().asArray()
    }
    if (entries.size() > 32768) { throw IllegalArgumentException("external index entry budget exceeded") }
    let structured = schemaVersion == "cjdoc.symbol-index/2"
    var malformed = false
    for (index in 0..entries.size()) {
        let entry = entries.get(index).getOrThrow()
        if (entry.kind() != JsonKind.Object) {
            malformed = true
            continue
        }
        if (structured) {
            // One malformed row invalidates admission, not the diagnostics for later rows.
            try {
                addDependencyExternalEntry(resolver, entry.asObject(), index, budget)
            } catch (_: Exception) {
                malformed = true
            }
        } else {
            addExternalEntry(resolver, entry.asObject(), index, budget)
        }
    }
    if (malformed || (structured && resolver.invalidHrefCount > 0)) {
        throw IllegalArgumentException("invalid external inventory entry")
    }
}

internal func loadExternalInventories(inventories: ArrayList<ExternalDocInventory>,
    budget: ExternalDocInventoryBudget): Array<ExternalDocResolver> {
    // Preflight every admitted inventory before opening any of them. A missing
    // or oversized index leaves later, independent inventories eligible.
    for (inventory in inventories where inventory.resolver.state == "available") {
        try {
            inventory.readLimit = budget.reserveFileBytes(inventory.path)
        } catch (_: Exception) {
            inventory.resolver.state = "unavailable"
            inventory.resolver.reason = "external documentation index is missing, unsafe or over budget"
        }
    }
    let result = ArrayList<ExternalDocResolver>()
    for (inventory in inventories) {
        let resolver = inventory.resolver
        if (resolver.state == "available") {
            try {
                parseExternalIndex(resolver, readTextBounded(inventory.path, inventory.readLimit), budget)
            } catch (_: Exception) {
                resolver.state = "unavailable"
                resolver.reason = "external documentation index is invalid or over budget"
            }
        }
        result.add(resolver)
    }
    result.toArray()
}

private func appendExternalInventory(result: ArrayList<ExternalDocInventory>, projectRoot: String,
    name: String, indexPath: String, baseUrl: String, version: ?String): Unit {
    if (name.isEmpty() || result.size > 256) { return }
    let resolver = ExternalDocResolver(name, baseUrl, version: version, indexPath: indexPath)
    resolver.legacyReference = true
    if (result.size == 256) {
        resolver.state = "unavailable"
        resolver.reason = "documentation set budget exceeded"
    } else if (indexPath.isEmpty() || baseUrl.isEmpty()) {
        resolver.state = "unavailable"
        resolver.reason = "external documentation configuration is incomplete"
    } else if (!safeExternalBaseUrl(baseUrl)) {
        resolver.state = "unavailable"
        resolver.reason = "external documentation base URL is unsafe"
    }
    let path = if (Path(indexPath).isAbsolute()) { Path(indexPath) }
        else { Path(projectRoot).join(indexPath) }
    result.add(ExternalDocInventory(resolver, path))
}

internal func configuredExternalInventories(projectRoot: String,
    budget: ExternalDocInventoryBudget): ArrayList<ExternalDocInventory> {
    let result = ArrayList<ExternalDocInventory>()
    let path = Path(projectRoot).join("cjdoc.toml")
    if (!exists(path)) { return result }
    let text = readTextBounded(path, EXTERNAL_DOC_CONFIG_MAX_BYTES)
    var section = ""
    var name = ""
    var indexPath = ""
    var baseUrl = ""
    var version: ?String = None
    for (rawLine in text.split("\n")) {
        let line = rawLine.trimAscii()
        if (line.isEmpty() || line.startsWith("#")) { continue }
        if (line.startsWith("[") && line.endsWith("]")) {
            if (section.startsWith("external-docs.")) {
                appendExternalInventory(result, projectRoot, name, indexPath, baseUrl, version)
                name = ""
                indexPath = ""
                baseUrl = ""
                version = None
            }
            section = line.removePrefix("[").removeSuffix("]").trimAscii()
            if (section.startsWith("external-docs.")) { name = section.removePrefix("external-docs.") }
            continue
        }
        if (!section.startsWith("external-docs.")) { continue }
        let parts = line.split("=", 2)
        if (parts.size != 2) { continue }
        let key = parts[0].trimAscii()
        let value = externalTomlValue(parts[1], key == "index")
        match (key) {
            case "index" => indexPath = value
            case "base-url" => baseUrl = if (value.endsWith("/")) { value[..value.size - 1] } else { value }
            case "version" => version = Some(value)
            case _ => ()
        }
    }
    if (section.startsWith("external-docs.")) {
        appendExternalInventory(result, projectRoot, name, indexPath, baseUrl, version)
    }
    budget.reserveInventories(if (result.size > 256) { 256 } else { result.size })
    result
}

protected func loadExternalDocResolvers(projectRoot: String): Array<ExternalDocResolver> {
    let budget = ExternalDocInventoryBudget()
    loadExternalInventories(configuredExternalInventories(projectRoot, budget), budget)
}
