protected package cjdoc.render.routes

import cjdoc.model.*
import std.collection.*
import std.sort.*
import std.unicode.*

// symbols/symbol- + at most 96 slug bytes + .html. The Windows transaction
// prefix already fits this budget; it must not grow with declaration depth.
internal let API_HTML_MAX_PATH = 116
internal let API_HTML_INDEX = "/index.html"
internal let API_HTML_DIGEST_START = 12
internal let API_HTML_COMPACT_TARGET_BYTES = 24
internal let API_HTML_SIGNATURE_PREFIX = "/signature-"
internal let API_HTML_COMPACT_SIGNATURE_BYTES = 24
internal let API_HTML_RESERVED_ROOTS = ["en", "zh-cn", "assets", "packages", "symbols", "agent",
    "schemas", "search", "api-surface", "coverage", "markdown", "html", "versions", "latest"]

protected enum ApiRouteProjection {
    | Historical | ReadableSymbols | ReadablePackagesV3 | ReadablePackages
}

// The first read/2 and read/3 publishers allocated flat extensions and
// digest signature pages. Later read/3 bundles used numbered signatures.
internal enum ApiSignatureLayout {
    | DigestPaths | NumberedPaths | StablePaths
}

protected class ApiHtmlChoice {
    protected let id: String
    protected let file: String
    protected let symbols: Array<SymbolDoc>
    protected let overloads: Bool

    init(identity: String, directory: String, symbols: Array<SymbolDoc>, overloads: Bool) {
        id = "api-choice:" + contractFingerprint(identity)
        file = directory + API_HTML_INDEX
        this.symbols = symbols
        this.overloads = overloads
    }
}

protected class ApiHtmlRoutes {
    private let files = HashMap<String, String>()
    private let choices = ArrayList<ApiHtmlChoice>()
    private let packageFiles = HashMap<String, String>()

    protected init(documentation: DocumentationSet, symbols: HashMap<String, SymbolDoc>,
        members: HashMap<String, ArrayList<SymbolDoc>>, packages: Array<PackageDoc>,
        projection: ApiRouteProjection, flatLegacyLayout!: Bool = false) {
        match (projection) {
            case ReadablePackagesV3 => allocatePackageHtmlRoutes(documentation, packages, packageFiles, false)
            case ReadablePackages => allocatePackageHtmlRoutes(documentation, packages, packageFiles, true)
            case _ =>
                for (source in packages) {
                    packageFiles[routeKey(source.moduleId, source.name)] =
                        historicalPackagePagePath(source.moduleId, source.name)
                }
        }
        if (let Historical <- projection) {
            for (symbol in symbols.values()) { files[symbol.id] = symbolPagePath(symbol) }
            return
        }
        let layout = match (projection) {
            case ReadablePackages => ApiSignatureLayout.StablePaths
            case _ => if (flatLegacyLayout) { ApiSignatureLayout.DigestPaths } else { ApiSignatureLayout.NumberedPaths }
        }
        let allocator = ApiRouteAllocator(documentation, files, choices, layout)
        let roots = ArrayList<SymbolDoc>()
        let extensions = ArrayList<SymbolDoc>()
        for (symbol in symbols.values() where symbol.ownerId.isNone()) {
            // Modern publications reserve the type's route before its extensions.
            // Some legacy publishers treated extensions as ordinary declarations.
            if (symbol.kind == "extend" && !flatLegacyLayout) { extensions.add(symbol) } else { roots.add(symbol) }
        }
        allocator.allocateOwnerTree(roots, members)
        allocator.allocateExtensions(extensions, members, symbols)
        if (files.size != symbols.size) {
            throw IllegalArgumentException("API routes require a visible declaration owner for every member")
        }
    }

    protected func filePath(symbolId: String): ?String { files.get(symbolId) }

    protected func fileHref(symbolId: String): String { apiHtmlFileHref(files[symbolId]) }

    protected func webPath(symbolId: String): String { apiHtmlWebPath(files[symbolId]) }

    protected func packageFile(moduleId: String, name: String): String {
        packageFiles[routeKey(moduleId, name)]
    }

    protected prop selectionPages: ReadOnlyList<ApiHtmlChoice> { get() { choices } }
}

protected func apiHtmlFileHref(path: String): String {
    for (i in 0..path.size) {
        if (path[i] >= 0x80) { return percentEncodeRouteComponent(path, "") }
    }
    path
}

protected func apiHtmlWebPath(path: String): String {
    apiHtmlFileHref(path.removeSuffix("index.html"))
}

// Compare spelling independently of case, canonical Unicode normalization and
// the trailing dots/spaces ignored by Windows.
protected func portableFileNameKey(name: String): String {
    var end = name.size
    while (end > 0 && (name[end - 1] == b'.' || name[end - 1] == b' ')) { end-- }
    let stem = name[..end]
    for (i in 0..end) {
        if (stem[i] >= 0x80) {
            // Include case-insensitive filesystems that compare by upper case;
            // e.g. both Greek lower-case sigmas address the same directory.
            let canonical = portableCanonicalUnicode(stem)
            return portableCanonicalUnicode(canonical.toUpper().toLower().replace("ß", "ss"))
        }
    }
    stem.toLower()
}

internal func portableApiName(name: String, allowMarks!: Bool = false): Bool {
    if (name.isEmpty() || name.size > API_HTML_MAX_PATH) { return false }
    var initial = true
    for (rune in name.runes()) {
        if (rune != r'_' && !rune.isLetter() && !rune.isNumber() &&
            (initial || !allowMarks || !portableIdentifierMark(rune))) { return false }
        initial = false
    }
    let key = portableFileNameKey(name)
    if (["con", "prn", "aux", "nul"].contains(key)) { return false }
    if (key.startsWith("com") || key.startsWith("lpt")) {
        let suffix = key[3..]
        if (["0", "1", "2", "3", "4", "5", "6", "7", "8", "9", "¹", "²", "³"].contains(suffix)) {
            return false
        }
    }
    true
}

// Earlier read projections escaped all combining marks. Keep their exact
// filenames during replay; current names compete by portableFileNameKey.
internal func apiEscapedName(name: String, allowMarks!: Bool = false): String {
    if (portableApiName(name, allowMarks: allowMarks)) { return name }
    if (name.size <= 16) { return "~" + htmlStableSlug(name) }
    "~" + contractFingerprint(name)
}

internal func extensionMemberStem(name: String): String {
    if (!portableApiName(name, allowMarks: true)) { return apiEscapedName(name) }
    if (portableFileNameKey(name) == name) { return name }
    let out = StringBuilder()
    out.append(name)
    // Keep the name readable, but distinguish portable spellings even before
    // a second extension exists. Hyphens cannot occur in the source name.
    for (index in 0..name.size where name[index] >= 0x80) {
        out.append("-utf8-")
        for (offset in 0..name.size) { appendSlugByte(out, name[offset]) }
        return out.toString()
    }
    out.append("-case")
    for (index in 0..name.size where name[index] >= b'A' && name[index] <= b'Z') {
        out.append("-${index}")
    }
    out.toString()
}

internal func compactApiStem(name: String, bytes!: Int64 = 24): String {
    var end = if (name.size > bytes) { bytes } else { name.size }
    while (end < name.size && (name[end] & 0xC0) == 0x80) { end-- }
    let prefix = name[..end]
    if (portableApiName(prefix)) { prefix } else { "api" }
}

internal func compactOverloadStem(name: String, bytes: Int64): String {
    if (name.size <= bytes && portableApiName(name)) { return name }
    // Long names often share a prefix. Retain the ending so unrelated
    // overload families don't draw addresses from the same ordinal sequence.
    let head = compactApiStem(name, bytes: bytes / 2)
    let tailBytes = bytes - head.size - 1
    var start = if (name.size > tailBytes) { name.size - tailBytes } else { 0 }
    while (start < name.size && (name[start] & 0xC0) == 0x80) { start++ }
    let tail = name[start..]
    if (portableApiName(tail)) { "${head}-${tail}" } else { head }
}

internal func hashedOverloadStem(name: String, bytes: Int64, identity: String): String {
    let key = contractFingerprint(identity)
    let stem = compactOverloadStem(name, bytes - API_HTML_DIGEST_START - 1)
    "${stem}-${key[..API_HTML_DIGEST_START]}"
}

internal func appendSignatureType(out: StringBuilder, spelling: String): Unit {
    if (spelling.isEmpty()) { out.append(".empty"); return }
    for (index in 0..spelling.size) {
        let byte = spelling[index]
        let wordStart = index == 0 || spelling[index - 1] == b'_'
        let literalLetter = if (wordStart) { byte >= b'A' && byte <= b'Z' }
            else { byte >= b'a' && byte <= b'z' }
        // Escape delimiters, non-ASCII bytes and noncanonical case. Two type
        // spellings must remain distinct even on a case-insensitive volume.
        if (literalLetter || (byte >= b'0' && byte <= b'9') || byte == b'_') {
            out.append(spelling[index..index + 1])
        } else {
            out.append(".")
            appendSlugByte(out, byte)
        }
    }
}

// Primitive spellings already identify their type. For named and generic
// types, source spelling alone can name different declarations.
internal func signatureType(typeRef: TypeRef): String {
    if (typeRef.kind != "primitive" && typeRef.semantic.state == "resolved" &&
        let Some(canonical) <- typeRef.semantic.canonical) {
        if (typeRef.arguments.isEmpty()) { return normalizeTypeSpelling(canonical) }
        let name = StringBuilder()
        name.append(normalizeTypeSpelling(canonical))
        name.append("<")
        for (index in 0..typeRef.arguments.size) {
            if (index > 0) { name.append(",") }
            name.append(signatureType(typeRef.arguments[index]))
        }
        name.append(">")
        return name.toString()
    }
    normalizeTypeSpelling(typeRef.spelling)
}

internal func appendExtensionRouteScope(out: StringBuilder, scope: ApiExtensionScope): Unit {
    // An origin or receiver specialization can independently define the same
    // member. Name that scope from the first publication, not on collision.
    if (!scope.receiver.isEmpty()) {
        out.append("-on-")
        appendSignatureType(out, scope.receiver)
    }
    if (!scope.origin.isEmpty()) {
        out.append("-from-")
        appendSignatureType(out, scope.origin)
    }
}

internal func overloadSignatureStem(symbol: SymbolDoc, extension: ?ApiExtensionScope, stable: Bool): String {
    if (symbol.parameters.isEmpty() && symbol.genericParameters.isEmpty()) {
        match (extension) {
            case None => return "no-args"
            case Some(scope) => if (scope.receiver.isEmpty() && scope.origin.isEmpty()) { return "no-args" }
        }
    }
    let names = StringBuilder()
    if (!symbol.genericParameters.isEmpty()) {
        names.append("g${symbol.genericParameters.size}-")
        if (stable) {
            // The same parameter types can refer to different binding slots.
            // Include their declaration order before claiming any route.
            for (parameter in symbol.genericParameters) {
                appendSignatureType(names, parameter)
                names.append("-")
            }
        }
    }
    if (symbol.parameters.isEmpty()) { names.append("no-args") }
    if (symbol.parameters.size > 1) { names.append("${symbol.parameters.size}-") }
    for (index in 0..symbol.parameters.size) {
        if (index > 0) { names.append("-") }
        let typeRef = symbol.parameters[index].typeRef
        appendSignatureType(names, if (stable) { signatureType(typeRef) } else { typeRef.spelling })
    }
    if (let Some(scope) <- extension) { appendExtensionRouteScope(names, scope) }
    names.toString()
}

internal func compactTargetStem(path: String): String {
    if (path.size <= API_HTML_COMPACT_TARGET_BYTES) {
        var portable = true
        for (part in path.split("/")) {
            if (!portableApiName(part)) {
                portable = false
                break
            }
        }
        if (portable) { return path }
    }
    // Keep the actual type label readable; include its full package/type
    // path in the compaction so a different owner cannot take the old space.
    let start = path.lastIndexOf("/").getOrDefault({ => -1 }) + 1
    let title = compactOverloadStem(path[start..], API_HTML_COMPACT_TARGET_BYTES - API_HTML_DIGEST_START - 1)
    let key = contractFingerprint(path)
    "${title}-${key[..API_HTML_DIGEST_START]}"
}

internal func apiPackageDirectory(name: String, stable: Bool): String {
    // A long segment is not a reserved name. Let the current allocator
    // compact the whole family; old publishers escaped the segment first.
    if (name.isEmpty() || (stable && name.size >= API_HTML_MAX_PATH)) { return "" }
    let out = StringBuilder()
    let segments = name.split(".")
    for (i in 0..segments.size) {
        let segment = segments[i]
        if (i == 0 && API_HTML_RESERVED_ROOTS.contains(portableFileNameKey(segment))) {
            out.append("~" + htmlStableSlug(segment))
        } else {
            out.append(apiEscapedName(segment, allowMarks: stable))
        }
        out.append("/")
        if (out.size > API_HTML_MAX_PATH) { return "" }
    }
    out.toString()
}

internal func routeIdentityPart(value: String): String { "${value.size}:${value}" }

internal func apiFamilyKey(symbol: SymbolDoc, extension: ?ApiExtensionScope): String {
    if (let Some(scope) <- extension) {
        // A resolved target owns overloads from all its extending packages.
        // An unbound target key already includes its declaring module and package.
        return "extend:" + routeIdentityPart(scope.targetKey) +
            routeIdentityPart(symbol.kind) + routeIdentityPart(symbol.name)
    }
    let owner = symbol.ownerId.getOrDefault({ => "" })
    routeIdentityPart(symbol.moduleId) + routeIdentityPart(symbol.packageName) +
        routeIdentityPart(owner) +
        routeIdentityPart(symbol.kind) + routeIdentityPart(symbol.name)
}

internal func canOverloadApiRoute(symbol: SymbolDoc): Bool {
    ["function", "constructor", "macro"].contains(symbol.kind)
}

internal func declaredBefore(a: SymbolDoc, b: SymbolDoc): Bool {
    if (a.source.path != b.source.path) { return a.source.path < b.source.path }
    if (a.source.start.byteOffset != b.source.start.byteOffset) {
        return a.source.start.byteOffset < b.source.start.byteOffset
    }
    a.id < b.id
}

// The resolved owner supplies identity when available. Otherwise the source
// spelling names a nominal type without arguments, or a whole structural type.
internal func extensionTargetId(symbol: SymbolDoc): ?String {
    for (relationship in symbol.symbolRelationships) {
        if (relationship.kind != "extensionTarget" || relationship.state != "resolved") { continue }
        if (let Some(targetId) <- relationship.targetSymbolId) { return Some(targetId) }
    }
    None
}

internal func extensionTargetHead(symbol: SymbolDoc): String {
    if (symbol.name.startsWith("(")) { return normalizeTypeSpelling(symbol.name) }
    symbol.name.split("(", 2)[0].split("<", 2)[0].trimAscii()
        .replace(" ", "").replace("\n", "").replace("\r", "").replace("\t", "")
}

internal func extensionTargetKey(symbol: SymbolDoc, boundId: ?String): String {
    if (let Some(targetId) <- boundId) { return targetId }
    let head = extensionTargetHead(symbol)
    routeIdentityPart(symbol.moduleId) + routeIdentityPart(symbol.packageName) +
        routeIdentityPart(head)
}

internal func extensionReceiver(symbol: SymbolDoc): String {
    // The Doc IR name is the source AST's normalized receiver spelling.
    let name = symbol.name
    if (name.startsWith("(")) { return name }
    if (name.endsWith(">") && let Some(start) <- name.indexOf("<")) {
        return name[start + 1..name.size - 1].trimAscii()
    }
    ""
}

internal func extensionOrigin(symbol: SymbolDoc, target: ?SymbolDoc): String {
    if (let Some(owner) <- target) {
        if (owner.moduleId != symbol.moduleId) { return "${symbol.moduleId}:${symbol.packageName}" }
        if (owner.packageName != symbol.packageName) { return symbol.packageName }
    }
    ""
}

// A directory's spelling is part of the route, even if it has no index.
// Multiple authored spellings may be valid in independent locales; none of
// those conflicting subtrees is safe for a route shared by both locales.
internal class ApiRouteClaims {
    private let files = HashSet<String>()
    private let directories = HashMap<String, String>()

    func reserve(path: String): Unit {
        var prefix = ""
        let parts = path.split("/")
        for (i in 0..parts.size - 1) {
            let part = parts[i]
            prefix += portableFileNameKey(part) + "/"
            match (directories.get(prefix)) {
                case Some(previous) => if (previous != part) { directories[prefix] = "" }
                case None => directories[prefix] = part
            }
        }
        let _ = files.add(prefix + portableFileNameKey(parts[parts.size - 1]))
    }

    func free(path: String): Bool {
        var prefix = ""
        let parts = path.split("/")
        for (i in 0..parts.size - 1) {
            let part = parts[i]
            let key = prefix + portableFileNameKey(part)
            if (files.contains(key)) { return false }
            prefix = key + "/"
            if (let Some(previous) <- directories.get(prefix)) {
                if (previous != part) { return false }
            }
        }
        let key = prefix + portableFileNameKey(parts[parts.size - 1])
        !files.contains(key) && !directories.contains(key + "/")
    }

    func claim(path: String): Bool {
        if (path.size > API_HTML_MAX_PATH || !free(path)) { return false }
        reserve(path)
        true
    }
}

private func packageHtmlDirectory(name: String, stable: Bool): String {
    if (name.isEmpty() || name.size > API_HTML_MAX_PATH) { return "" }
    let out = StringBuilder()
    out.append("packages")
    for (segment in name.split(".")) {
        out.append("/")
        out.append(apiEscapedName(segment, allowMarks: stable))
        if (out.size + API_HTML_INDEX.size > API_HTML_MAX_PATH) { return "" }
    }
    out.toString()
}

// Detect portable conflicts before making any claims: neither of two packages
// that differ only by case at a shared ancestor gets to pick its spelling.
private class PackageRouteCandidates {
    private let directories = HashMap<String, String>()
    private let names = HashMap<String, Int64>()
    private let files = HashMap<String, Int64>()

    func add(name: String, candidate: String): Unit {
        let key = portableFileNameKey(name)
        names[key] = names.get(key).getOrDefault({ => 0 }) + 1
        let file = portableFileNameKey(candidate)
        files[file] = files.get(file).getOrDefault({ => 0 }) + 1
        let _ = visitDirectories(name, { spelling =>
            let folded = portableFileNameKey(spelling)
            if (let Some(previous) <- directories.get(folded)) {
                if (previous != spelling) { directories[folded] = "" }
            } else { directories[folded] = spelling }
            true
        })
        if (let Some(previous) <- directories.get(key)) {
            if (previous != name) { directories[key] = "" }
        } else { directories[key] = name }
    }

    func unique(name: String, candidate: String): Bool {
        names[portableFileNameKey(name)] == 1 && files[portableFileNameKey(candidate)] == 1 &&
            !directories[portableFileNameKey(name)].isEmpty() && consistentParents(name)
    }

    func consistentParents(name: String): Bool {
        visitDirectories(name, { spelling => !directories[portableFileNameKey(spelling)].isEmpty() })
    }

    private func visitDirectories(name: String, visit: (String) -> Bool): Bool {
        for (i in 1..name.size) {
            if (name[i] == b'.' && !visit(name[..i])) { return false }
        }
        true
    }
}

private func allocatePackageHtmlRoutes(documentation: DocumentationSet,
    packages: Array<PackageDoc>, files: HashMap<String, String>, stable: Bool): Unit {
    if (packages.isEmpty()) { return }
    let claims = ApiRouteClaims()
    for (page in documentation.pages) { claims.reserve(page.route) }
    let ordered = ArrayList<PackageDoc>(packages)
    sort(ordered, lessThan: { a, b =>
        if (a.moduleId == b.moduleId) { a.name < b.name } else { a.moduleId < b.moduleId }
    })
    let candidates = PackageRouteCandidates()
    let pending = ArrayList<(String, String, String)>()
    for (source in ordered) {
        let alias = historicalPackagePagePath(source.moduleId, source.name)
        if (!claims.free(alias)) {
            throw IllegalArgumentException("cannot retain historical package route for '${source.moduleId}:${source.name}'")
        }
        claims.reserve(alias)
        let candidate = packageHtmlDirectory(source.name, stable)
        if (!candidate.isEmpty()) { candidates.add(source.name, candidate) }
        pending.add((routeKey(source.moduleId, source.name), source.name, candidate))
    }
    // Claim ordinary routes first, so a disambiguated path cannot steal one.
    for ((key, name, candidate) in pending where !candidate.isEmpty()) {
        let file = candidate + API_HTML_INDEX
        if (candidates.unique(name, candidate) && claims.claim(file)) { files[key] = file }
    }
    for ((key, name, candidate) in pending where !files.contains(key)) {
        let digest = contractFingerprint(key)
        let prefixes = if (!candidate.isEmpty() && candidates.consistentParents(name)) {
            [candidate + "~", "packages/~package~"]
        } else { ["packages/~package~"] }
        for (prefix in prefixes) {
            for (length in API_HTML_DIGEST_START..=digest.size) {
                let file = prefix + digest[..length] + API_HTML_INDEX
                if (file.size > API_HTML_MAX_PATH) { break }
                if (claims.claim(file)) {
                    files[key] = file
                    break
                }
            }
            if (files.contains(key)) { break }
        }
        if (!files.contains(key)) {
            throw IllegalArgumentException("cannot allocate distinct portable package route for '${key}'")
        }
    }
}

internal class ApiRouteFamily {
    let key: String
    let symbols = ArrayList<SymbolDoc>()
    let candidate: String
    let extensionSignatures: Bool
    var directory: String = ""

    init(key: String, candidate: String, extensionSignatures: Bool) {
        this.key = key
        this.candidate = candidate
        this.extensionSignatures = extensionSignatures
    }

    prop overloaded: Bool { get() { symbols.size > 1 } }
    prop hasSignaturePages: Bool { get() { extensionSignatures || overloaded } }
    prop legacySignatureBudget: Int64 {
        get() { if (extensionSignatures) { API_HTML_COMPACT_SIGNATURE_BYTES } else { 19 } }
    }
}

internal struct ApiExtensionScope {
    let memberParent: String
    let target: String
    let targetKey: String
    let receiver: String
    let origin: String

    init(memberParent: String, target: String, targetKey: String, receiver: String, origin: String) {
        this.memberParent = memberParent
        this.target = target
        this.targetKey = targetKey
        this.receiver = receiver
        this.origin = origin
    }
}

// A package prefix names a namespace, not a claim on a particular block.
// Keep it lossless when it fits; otherwise retain the package identity from
// the first publication, even when no other package exists yet.
internal func compactExtensionPackage(scope: SymbolDoc, budget: Int64): String {
    let name = scope.packageName
    if (name.isEmpty()) { return "" }
    if (name.size < budget) {
        let encoded = name.replace("_", "_u").replace(".", "_p")
        if (encoded.size < budget && portableApiName(encoded, allowMarks: true)) {
            let stem = extensionMemberStem(encoded)
            if (stem.size < budget) { return stem + "-" }
        }
    }
    hashedOverloadStem(name, API_HTML_COMPACT_TARGET_BYTES, routeKey(scope.moduleId, name)) + "-"
}

