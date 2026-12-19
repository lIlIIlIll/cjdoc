protected package cjdoc.render.routes

import cjdoc.model.*
import std.collection.*
import std.sort.*
import std.unicode.*

// symbols/symbol- + at most 96 slug bytes + .html. The Windows transaction
// prefix already fits this budget; it must not grow with declaration depth.
private let API_HTML_MAX_PATH = 116
private let API_HTML_INDEX = "/index.html"
private let API_HTML_DIGEST_START = 12
private let API_HTML_COMPACT_TARGET_BYTES = 24
private let API_HTML_SIGNATURE_PREFIX = "/signature-"
private let API_HTML_COMPACT_SIGNATURE_BYTES = 24
private let API_HTML_RESERVED_ROOTS = ["en", "zh-cn", "assets", "packages", "symbols", "agent",
    "schemas", "search", "api-surface", "coverage", "markdown", "html", "versions", "latest"]

protected enum ApiRouteProjection {
    | Historical | ReadableSymbols | ReadablePackagesV3 | ReadablePackages
}

// The first read/2 and read/3 publishers allocated flat extensions and
// digest signature pages. Later read/3 bundles used numbered signatures.
private enum ApiSignatureLayout {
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

private func portableApiName(name: String, allowMarks!: Bool = false): Bool {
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
private func apiEscapedName(name: String, allowMarks!: Bool = false): String {
    if (portableApiName(name, allowMarks: allowMarks)) { return name }
    if (name.size <= 16) { return "~" + htmlStableSlug(name) }
    "~" + contractFingerprint(name)
}

private func extensionMemberStem(name: String): String {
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

private func compactApiStem(name: String, bytes!: Int64 = 24): String {
    var end = if (name.size > bytes) { bytes } else { name.size }
    while (end < name.size && (name[end] & 0xC0) == 0x80) { end-- }
    let prefix = name[..end]
    if (portableApiName(prefix)) { prefix } else { "api" }
}

private func compactOverloadStem(name: String, bytes: Int64): String {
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

private func hashedOverloadStem(name: String, bytes: Int64, identity: String): String {
    let key = contractFingerprint(identity)
    let stem = compactOverloadStem(name, bytes - API_HTML_DIGEST_START - 1)
    "${stem}-${key[..API_HTML_DIGEST_START]}"
}

private func appendSignatureType(out: StringBuilder, spelling: String): Unit {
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
private func signatureType(typeRef: TypeRef): String {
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

private func appendExtensionRouteScope(out: StringBuilder, scope: ApiExtensionScope): Unit {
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

private func overloadSignatureStem(symbol: SymbolDoc, extension: ?ApiExtensionScope, stable: Bool): String {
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

private func compactTargetStem(path: String): String {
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

private func apiPackageDirectory(name: String, stable: Bool): String {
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

private func routeIdentityPart(value: String): String { "${value.size}:${value}" }

private func apiFamilyKey(symbol: SymbolDoc, extension: ?ApiExtensionScope): String {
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

private func canOverloadApiRoute(symbol: SymbolDoc): Bool {
    ["function", "constructor", "macro"].contains(symbol.kind)
}

private func declaredBefore(a: SymbolDoc, b: SymbolDoc): Bool {
    if (a.source.path != b.source.path) { return a.source.path < b.source.path }
    if (a.source.start.byteOffset != b.source.start.byteOffset) {
        return a.source.start.byteOffset < b.source.start.byteOffset
    }
    a.id < b.id
}

// The resolved owner supplies identity when available. Otherwise the source
// spelling names a nominal type without arguments, or a whole structural type.
private func extensionTargetId(symbol: SymbolDoc): ?String {
    for (relationship in symbol.symbolRelationships) {
        if (relationship.kind != "extensionTarget" || relationship.state != "resolved") { continue }
        if (let Some(targetId) <- relationship.targetSymbolId) { return Some(targetId) }
    }
    None
}

private func extensionTargetHead(symbol: SymbolDoc): String {
    if (symbol.name.startsWith("(")) { return normalizeTypeSpelling(symbol.name) }
    symbol.name.split("(", 2)[0].split("<", 2)[0].trimAscii()
        .replace(" ", "").replace("\n", "").replace("\r", "").replace("\t", "")
}

private func extensionTargetKey(symbol: SymbolDoc, boundId: ?String): String {
    if (let Some(targetId) <- boundId) { return targetId }
    let head = extensionTargetHead(symbol)
    routeIdentityPart(symbol.moduleId) + routeIdentityPart(symbol.packageName) +
        routeIdentityPart(head)
}

private func extensionReceiver(symbol: SymbolDoc): String {
    // The Doc IR name is the source AST's normalized receiver spelling.
    let name = symbol.name
    if (name.startsWith("(")) { return name }
    if (name.endsWith(">") && let Some(start) <- name.indexOf("<")) {
        return name[start + 1..name.size - 1].trimAscii()
    }
    ""
}

private func extensionOrigin(symbol: SymbolDoc, target: ?SymbolDoc): String {
    if (let Some(owner) <- target) {
        if (owner.moduleId != symbol.moduleId) { return "${symbol.moduleId}:${symbol.packageName}" }
        if (owner.packageName != symbol.packageName) { return symbol.packageName }
    }
    ""
}

// A directory's spelling is part of the route, even if it has no index.
// Multiple authored spellings may be valid in independent locales; none of
// those conflicting subtrees is safe for a route shared by both locales.
private class ApiRouteClaims {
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

private class ApiRouteFamily {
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

private struct ApiExtensionScope {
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
private func compactExtensionPackage(scope: SymbolDoc, budget: Int64): String {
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

private class ApiRouteAllocator {
    private let files: HashMap<String, String>
    private let choices: ArrayList<ApiHtmlChoice>
    private let claims = ApiRouteClaims()
    private let packages = HashMap<String, String>()
    private let extensionsById = HashMap<String, ApiExtensionScope>()
    private let compactOwners = HashMap<String, String>()
    private let compactTargets = HashMap<String, ArrayList<SymbolDoc>>()
    private let compactBlocks = HashMap<String, ArrayList<SymbolDoc>>()
    private let privateScopes = HashMap<String, ApiExtensionScope>()
    private let privateChoices = HashMap<String, ArrayList<SymbolDoc>>()
    private let fallbackRoot: String
    private let stableSignatures: Bool
    private let digestSignatures: Bool

    init(documentation: DocumentationSet, files: HashMap<String, String>,
        choices: ArrayList<ApiHtmlChoice>, layout: ApiSignatureLayout) {
        stableSignatures = match (layout) {
            case StablePaths => true
            case _ => false
        }
        digestSignatures = match (layout) {
            case DigestPaths => true
            case _ => false
        }
        this.files = files
        this.choices = choices
        for (page in documentation.pages) { claims.reserve(page.route) }
        for (file in ["index.html", "validation.html", "style.css", "search.js", "search-index.js",
            "search-index.json", "sidebar-index.js", "theme-bootstrap.js", "symbol-alias.js",
            "symbol-index.json", "llms.txt", "llms-full.txt", "machine-manifest.json",
            "site-manifest.json", "language-routes.js", "version-routes.js"]) {
            claims.reserve(file)
        }
        // These are generator-owned subtrees in at least one publication mode.
        for (root in API_HTML_RESERVED_ROOTS) { claims.reserve(root) }
        var root = "~api"
        var ordinal = 0
        while (!claims.free(root)) {
            ordinal++
            root = "~api~${ordinal}"
        }
        fallbackRoot = root
    }

    private func candidateOf(symbol: SymbolDoc, extension: ?ApiExtensionScope): String {
        let parent: String
        if (let Some(owner) <- symbol.ownerId) {
            parent = match (extension) {
                case Some(scope) =>
                    if (scope.memberParent.isEmpty()) { return "" }
                    scope.memberParent
                case _ => files[owner].removeSuffix("index.html")
            }
        } else {
            parent = match (packages.get(symbol.packageName)) {
                case Some(path) => path
                case None =>
                    let path = apiPackageDirectory(symbol.packageName, stableSignatures)
                    packages[symbol.packageName] = path
                    path
            }
            if (parent.isEmpty() && !symbol.packageName.isEmpty()) { return "" }
        }
        if (parent.size + symbol.name.size + API_HTML_INDEX.size > API_HTML_MAX_PATH) { return "" }
        let stem = if (stableSignatures && let Some(scope) <- extension) {
            let name = extensionMemberStem(symbol.name)
            if (canOverloadApiRoute(symbol) || (scope.origin.isEmpty() && scope.receiver.isEmpty())) {
                name
            } else {
                let scoped = StringBuilder()
                scoped.append(name)
                appendExtensionRouteScope(scoped, scope)
                scoped.toString()
            }
        } else { apiEscapedName(symbol.name, allowMarks: stableSignatures) }
        if (stableSignatures && parent.size + stem.size + API_HTML_INDEX.size > API_HTML_MAX_PATH) { return "" }
        parent + stem
    }

    private func extensionScope(symbol: SymbolDoc): ?ApiExtensionScope {
        let owner = symbol.ownerId.getOrDefault({ => "" })
        if (stableSignatures && symbol.visibility == "private") { return privateScopes.get(symbol.id) }
        extensionsById.get(owner)
    }

    func allocateLevel(level: ArrayList<SymbolDoc>): Unit {
        sort(level, lessThan: { a, b => a.id < b.id })
        let byFamily = HashMap<String, ApiRouteFamily>()
        let byCandidate = HashMap<String, ArrayList<ApiRouteFamily>>()
        let families = ArrayList<ApiRouteFamily>()
        for (symbol in level) {
            let overloadable = canOverloadApiRoute(symbol)
            let scope = extensionScope(symbol)
            let key = if (overloadable) { apiFamilyKey(symbol, scope) } else { symbol.id }
            if (let Some(family) <- byFamily.get(key)) {
                family.symbols.add(symbol)
                continue
            }
            let family = ApiRouteFamily(key, candidateOf(symbol, scope), overloadable && scope.isSome())
            family.symbols.add(symbol)
            byFamily[key] = family
            families.add(family)
            if (family.candidate.isEmpty()) { continue }
            let candidateKey = portableFileNameKey(family.candidate)
            match (byCandidate.get(candidateKey)) {
                case Some(group) => group.add(family)
                case None => byCandidate[candidateKey] = ArrayList<ApiRouteFamily>([family])
            }
        }
        for (family in families where !family.candidate.isEmpty()) {
            let group = byCandidate[portableFileNameKey(family.candidate)]
            if (group.size == 1) {
                let _ = claimFamily(family.candidate, family)
            } else if (group[0].key == family.key) {
                claimModuleChoice(family.candidate, group)
            }
        }
        for (family in families) { allocateFamily(family) }
    }

    func allocateOwnerTree(roots: ArrayList<SymbolDoc>,
        members: HashMap<String, ArrayList<SymbolDoc>>): Unit {
        var level = roots
        while (!level.isEmpty()) {
            allocateLevel(level)
            let next = ArrayList<SymbolDoc>()
            for (symbol in level) {
                if (let Some(children) <- members.get(symbol.id)) { next.add(all: children) }
            }
            level = next
        }
    }

    /**
     * Extensions live under the type they augment, as `<type>/extensions/<n>/`.
     *
     * Block indexes follow declaration order. Member routes belong to the
     * target type, not to a block's place in that order. Collision suffixes
     * use target identity plus ordinal, never the block's member-dependent ID.
     */
    func allocateExtensions(extensions: ArrayList<SymbolDoc>,
        members: HashMap<String, ArrayList<SymbolDoc>>, symbols: HashMap<String, SymbolDoc>): Unit {
        // The counter is per target; the sort only needs declaration order.
        sort(extensions, lessThan: { a, b => declaredBefore(a, b) })
        if (stableSignatures && !extensions.isEmpty()) { indexCompactTargets(symbols, extensions) }
        let ordinals = HashMap<String, Int64>()
        // Compact paths also use this per-target ordinal, never a global counter.
        for (symbol in extensions) {
            let targetId = extensionTargetId(symbol)
            let targetDirectory = extensionTargetDirectory(symbol, targetId)
            let root = targetDirectory + "/extensions"
            let key = extensionTargetKey(symbol, targetId)
            let ordinal = ordinals.get(key).getOrDefault({ => 0 }) + 1
            ordinals[key] = ordinal
            let memberParent = if (targetDirectory.isEmpty()) { "" } else { targetDirectory + "/" }
            let target = if (targetDirectory.isEmpty()) {
                apiPackageDirectory(symbol.packageName, stableSignatures) + extensionTargetHead(symbol)
            } else { targetDirectory }
            let identity = extensionBlockIdentity(symbol, key, ordinal)
            let owner = targetId.flatMap({ id => symbols.get(id) })
            let origin = if (stableSignatures) { extensionOrigin(symbol, owner) } else { "" }
            let receiver = if (stableSignatures) { extensionReceiver(symbol) } else { "" }
            extensionsById[symbol.id] = ApiExtensionScope(memberParent, target, key, receiver, origin)
            let directory = if (ordinal == 1) { root } else { root + "/" + ordinal.toString() }
            if (stableSignatures && let Some(scope) <- owner) {
                reserveCompactOwner(scope, directory[targetDirectory.size..], ordinal)
            }
            let nested = if (targetDirectory.isEmpty()) { "" } else { claimIndexDirectory(directory, identity) }
            let claimed = if (!nested.isEmpty()) {
                nested
            } else if (stableSignatures) {
                claimCompactExtension(symbol, owner.getOrDefault({ => symbol }), ordinal, identity)
            } else {
                let compact = "${fallbackRoot}/extensions/${compactTargetStem(target)}/extension-${ordinal}"
                claimIndexDirectory(compact, identity)
            }
            if (claimed.isEmpty()) {
                throw IllegalArgumentException("cannot allocate distinct extension route for '${symbol.id}'")
            }
            files[symbol.id] = claimed + API_HTML_INDEX
        }
        // Distinct blocks can add overloads to the same method on the target.
        // Treat them as one family, with member URLs independent of block order.
        let next = ArrayList<SymbolDoc>()
        let privateOrdinals = HashMap<String, Int64>()
        for (symbol in extensions) {
            if (let Some(children) <- members.get(symbol.id)) {
                next.add(all: children)
                if (stableSignatures) { registerPrivateScopes(symbol, children, privateOrdinals) }
            }
        }
        allocateOwnerTree(next, members)
        for ((key, group) in privateChoices) {
            let first = group[0]
            let scope = Some(privateScope(extensionsById[first.ownerId.getOrThrow()], key))
            let family = ApiRouteFamily(apiFamilyKey(first, scope), candidateOf(first, scope), true)
            family.symbols.add(all: group)
            claimOverloadChoice(family.candidate, "", family, scope)
        }
    }

    private func privateScope(base: ApiExtensionScope, identity: String): ApiExtensionScope {
        let parent = if (base.memberParent.isEmpty()) { "" } else {
            base.memberParent + "private-" + contractFingerprint(identity)[..API_HTML_DIGEST_START] + "/"
        }
        ApiExtensionScope(parent, base.target, identity, base.receiver, base.origin)
    }

    private func registerPrivateScopes(block: SymbolDoc, children: ArrayList<SymbolDoc>,
        ordinals: HashMap<String, Int64>): Unit {
        let base = extensionsById[block.id]
        let groups = HashMap<String, ArrayList<SymbolDoc>>()
        for (child in children where child.visibility == "private") {
            let name = routeIdentityPart(child.kind) + routeIdentityPart(child.name)
            match (groups.get(name)) {
                case Some(group) => group.add(child)
                case None => groups[name] = ArrayList<SymbolDoc>([child])
            }
        }
        if (groups.isEmpty()) { return }
        let prefix = "private:" + routeIdentityPart(block.moduleId) + routeIdentityPart(block.packageName) +
            routeIdentityPart(block.source.path) + routeIdentityPart(base.targetKey) + routeIdentityPart(base.receiver)
        // Private methods can repeat even in the same file. Use the source
        // declaration, not a line number or the block's changing member list.
        let context = privateDeclarationKey(block)
        for ((name, group) in groups) {
            let key = prefix + name
            let overloaded = group.size > 1 && canOverloadApiRoute(group[0])
            if (overloaded) {
                // One selector per file and receiver, with one list per block.
                match (privateChoices.get(key)) {
                    case Some(choicesForFile) => choicesForFile.add(all: group)
                    case None => privateChoices[key] = group
                }
            }
            for (child in group) {
                let slot = key + context + privateDeclarationKey(child)
                let ordinal = ordinals.get(slot).getOrDefault({ => 0 }) + 1
                ordinals[slot] = ordinal
                privateScopes[child.id] = privateScope(base, slot + ordinal.toString())
            }
        }
    }

    private func privateDeclarationKey(symbol: SymbolDoc): String {
        // Two otherwise identical private declarations can carry different
        // documentation. The raw source, unlike a translation, is locale independent.
        let comment = symbol.documentation.map({ doc => doc.rawText }).getOrDefault({ => "" })
        contractFingerprint(routeIdentityPart(symbol.headerSpelling) + comment)
    }

    private func extensionBlockIdentity(symbol: SymbolDoc, key: String, ordinal: Int64): String {
        routeIdentityPart(symbol.moduleId) + routeIdentityPart(symbol.packageName) +
            routeIdentityPart(key) + ordinal.toString()
    }

    private func compactTargetKey(owner: SymbolDoc): String {
        let stem = compactOverloadStem(owner.name, API_HTML_COMPACT_TARGET_BYTES)
        routeIdentityPart(owner.packageName) + portableFileNameKey(stem)
    }

    private func indexCompactTargets(symbols: HashMap<String, SymbolDoc>, extensions: ArrayList<SymbolDoc>): Unit {
        for (owner in symbols.values() where owner.ownerId.isNone()) {
            if (owner.kind != "class" && owner.kind != "struct" && owner.kind != "enum" &&
                owner.kind != "interface" && owner.kind != "typeAlias") { continue }
            let key = compactTargetKey(owner)
            match (compactTargets.get(key)) {
                case Some(group) => group.add(owner)
                case None => compactTargets[key] = ArrayList<SymbolDoc>([owner])
            }
        }
        // An extension may be declared outside the receiver's package. Only
        // competing abbreviations need a lookup by receiver and ordinal.
        for (block in extensions) {
            if (let Some(owner) <- extensionTargetId(block).flatMap({ id => symbols.get(id) })) {
                if (let Some(targets) <- compactTargets.get(compactTargetKey(owner)) && targets.size > 1) {
                    match (compactBlocks.get(owner.id)) {
                        case Some(blocks) => blocks.add(block)
                        case None => compactBlocks[owner.id] = ArrayList<SymbolDoc>([block])
                    }
                }
            }
        }
    }

    // Decide before any competing type claims this ordinal. Authored pages
    // can occupy /extensions/2 and its fallback without affecting /extensions/3.
    private func reserveCompactOwner(scope: SymbolDoc, suffix: String, ordinal: Int64): Unit {
        let key = compactTargetKey(scope)
        let group = match (compactTargets.get(key)) {
            case Some(targets) => targets
            case None => return
        }
        if (group.size < 2) { return }
        // A shortened package prefix includes the module. Only reserve
        // against receivers which would claim the same physical directory.
        let slot = compactExtensionSlot(scope, ordinal)
        if (compactOwners.contains(slot)) { return }
        var first = ""
        for (owner in group where compactExtensionSlot(owner, ordinal) == slot) {
            let file = files[owner.id]
            let size = file.size + suffix.size
            if (size <= API_HTML_MAX_PATH) {
                let nested = file.removeSuffix(API_HTML_INDEX) + suffix
                if (claims.free(nested + API_HTML_INDEX)) { continue }
                // A suffix can disambiguate the leaf, but not a conflicting ancestor.
                if (size + API_HTML_DIGEST_START + 1 <= API_HTML_MAX_PATH) {
                    let block = match (compactBlocks.get(owner.id)) {
                        case Some(blocks) where ordinal <= blocks.size => blocks[ordinal - 1]
                        case _ => owner
                    }
                    let identity = extensionBlockIdentity(block, owner.id, ordinal)
                    if (!availableSuffixedIndex(nested, identity).isEmpty()) { continue }
                }
            }
            if (first.isEmpty() || owner.id < first) { first = owner.id }
        }
        compactOwners[slot] = first
    }

    private func compactExtensionSlot(scope: SymbolDoc, ordinal: Int64): String {
        let stem = compactOverloadStem(scope.name, API_HTML_COMPACT_TARGET_BYTES)
        let (directory, _, _) = compactExtensionPath(scope, stem, ordinal)
        portableFileNameKey(directory)
    }

    private func compactExtensionPath(scope: SymbolDoc, stem: String, ordinal: Int64): (String, String, String) {
        let parent = if (scope.kind == "extend") { "${fallbackRoot}/extensions/external/" }
            else { "${fallbackRoot}/extensions/" }
        let leaf = "${stem}-extension-${ordinal}"
        let budget = API_HTML_MAX_PATH - parent.size - leaf.size - API_HTML_INDEX.size
        (parent + compactExtensionPackage(scope, budget) + leaf, parent, leaf)
    }

    private func claimCompactExtension(symbol: SymbolDoc, scope: SymbolDoc, ordinal: Int64, identity: String): String {
        // One component avoids a conflicting parent on case-insensitive volumes.
        // Unpublished receivers have no type inventory from which to reserve
        // abbreviations. Keep their namespace separate and retain lost identity.
        let unbound = scope.kind == "extend"
        let stem = if (unbound) {
            let head = extensionTargetHead(symbol)
            let readable = if (head.size <= API_HTML_COMPACT_TARGET_BYTES) { extensionMemberStem(head) } else { "" }
            if (!readable.isEmpty() && readable.size <= API_HTML_COMPACT_TARGET_BYTES) { readable }
            else { hashedOverloadStem(head, API_HTML_COMPACT_TARGET_BYTES, identity) }
        } else { compactOverloadStem(scope.name, API_HTML_COMPACT_TARGET_BYTES) }
        let (directory, parent, leaf) = compactExtensionPath(scope, stem, ordinal)
        let first = if (unbound) { "" } else {
            compactOwners.get(portableFileNameKey(directory)).getOrDefault({ => "" })
        }
        if ((first.isEmpty() || first == scope.id) && claim(directory)) {
            return directory
        }
        // Shortening the package makes room for the block digest; it cannot replace it.
        if (directory.size + API_HTML_INDEX.size + API_HTML_DIGEST_START + 1 > API_HTML_MAX_PATH) {
            let short = compactOverloadStem(scope.packageName, API_HTML_COMPACT_TARGET_BYTES)
            return claimSuffixedIndex(parent + short + "-" + leaf, identity)
        }
        claimSuffixedIndex(directory, identity)
    }

    private func claimIndexDirectory(directory: String, identity: String): String {
        if (directory.size + API_HTML_INDEX.size > API_HTML_MAX_PATH) { return "" }
        if (claim(directory)) { return directory }
        claimSuffixedIndex(directory, identity)
    }

    private func claimSuffixedIndex(directory: String, identity: String): String {
        let available = availableSuffixedIndex(directory, identity)
        if (!available.isEmpty()) { claims.reserve(available + API_HTML_INDEX) }
        available
    }

    private func availableSuffixedIndex(directory: String, identity: String): String {
        let digest = contractFingerprint(identity)
        for (length in API_HTML_DIGEST_START..=digest.size) {
            let fallback = directory + "~" + digest[..length]
            if (fallback.size + API_HTML_INDEX.size > API_HTML_MAX_PATH) { break }
            if (claims.free(fallback + API_HTML_INDEX)) { return fallback }
        }
        ""
    }

    // The type an extension augments owns its directory. Without a resolved
    // extension target the source spelling's head still names that type.
    private func extensionTargetDirectory(symbol: SymbolDoc, boundId: ?String): String {
        let parent = match (packages.get(symbol.packageName)) {
            case Some(path) => path
            case None =>
                let path = apiPackageDirectory(symbol.packageName, stableSignatures)
                packages[symbol.packageName] = path
                path
        }
        if (let Some(targetId) <- boundId) {
            if (let Some(path) <- files.get(targetId)) {
                return path.removeSuffix(API_HTML_INDEX)
            }
        }
        if (parent.isEmpty() && !symbol.packageName.isEmpty()) { return "" }
        let head = extensionTargetHead(symbol)
        if (head.startsWith("(")) {
            // Structural receivers have no nominal page. Encode the whole
            // type as for signatures, in a namespace names cannot occupy.
            let stem = StringBuilder()
            stem.append(parent)
            stem.append("tuple-")
            appendSignatureType(stem, head)
            return stem.toString()
        }
        if (!stableSignatures) {
            let separator = head.lastIndexOf(".")
            let tail = if (separator.isSome()) { head[separator.getOrThrow() + 1..] } else { head }
            let escaped = apiEscapedName(tail.trimAscii())
            return if (escaped.isEmpty()) { "" } else { parent + escaped }
        }
        if (head.size > API_HTML_MAX_PATH) { return "" }
        if (head.contains(".")) {
            // Keep the qualifier when no rendered owner supplies its path.
            // An interior dot is not a source identifier, so this spelling
            // does not compete with the short name of a declared type.
            let candidate = StringBuilder()
            candidate.append(parent)
            let parts = head.split(".")
            for (index in 0..parts.size) {
                if (parts[index].isEmpty()) { return "" }
                if (index > 0) { candidate.append(".") }
                candidate.append(extensionMemberStem(parts[index]))
            }
            return candidate.toString()
        }
        // No published type supplies the spelling. Claim a portable name
        // from the outset, including for a short unqualified receiver.
        parent + extensionMemberStem(head)
    }

    private func claim(directory: String): Bool { claims.claim(directory + API_HTML_INDEX) }

    private func claimModuleChoice(candidate: String, group: ArrayList<ApiRouteFamily>): Unit {
        let modules = HashSet<String>()
        for (family in group) {
            if (family.candidate != candidate) { return }
            let _ = modules.add(family.symbols[0].moduleId)
        }
        if (modules.size < 2 || !claim(candidate)) { return }
        let symbols = ArrayList<SymbolDoc>()
        for (family in group) { symbols.add(all: family.symbols) }
        choices.add(ApiHtmlChoice("modules:" + candidate, candidate, symbols.toArray(), false))
    }

    private func claimFamily(directory: String, family: ApiRouteFamily): Bool {
        if (family.extensionSignatures) { return claimExtensionFamily(directory, family) }
        let file = directory + API_HTML_INDEX
        if (file.size > API_HTML_MAX_PATH || !claims.free(file)) { return false }
        if (family.overloaded) {
            if (digestSignatures) {
                if (!reserveDigestSignatures(directory, family)) { return false }
            } else if (stableSignatures) {
                let _ = reserveSignatureDirectories(directory, family)
                sort(family.symbols, lessThan: { a, b => declaredBefore(a, b) })
            } else {
                let _ = reserveLegacyFamily(directory, family)
            }
            choices.add(ApiHtmlChoice("overloads:" + family.key, directory, family.symbols.toArray(), true))
        } else { files[family.symbols[0].id] = file }
        claims.reserve(file)
        family.directory = directory
        true
    }

    private func claimExtensionFamily(directory: String, family: ApiRouteFamily): Bool {
        if (directory.size + API_HTML_INDEX.size > API_HTML_MAX_PATH) { return false }
        let compact = if (stableSignatures) { reserveSignatureDirectories(directory, family) }
            else { reserveLegacyFamily(directory, family) }
        if (family.overloaded) {
            claimOverloadChoice(directory, compact, family, extensionScope(family.symbols[0]))
        }
        family.directory = directory
        true
    }

    private func claimOverloadChoice(directory: String, compact: String, family: ApiRouteFamily,
        scope: ?ApiExtensionScope): Unit {
        // The index can conflict even when all signature directories are free.
        let identity = "overloads:" + family.key
        var choice = if (directory.isEmpty()) { "" } else { claimIndexDirectory(directory, identity) }
        if (choice.isEmpty() && !compact.isEmpty()) { choice = claimIndexDirectory(compact, identity) }
        if (choice.isEmpty()) { choice = claimIndexDirectory(compactDirectory(family, scope), identity) }
        if (choice.isEmpty()) {
            throw IllegalArgumentException("cannot allocate distinct overload choice for '${family.symbols[0].id}'")
        }
        if (stableSignatures) { sort(family.symbols, lessThan: { a, b => declaredBefore(a, b) }) }
        choices.add(ApiHtmlChoice(identity, choice, family.symbols.toArray(), true))
    }

    // Allocate per signature so a longer overload cannot move other entries.
    // Source order is used for displaying the choice, never for its URL.
    private func reserveSignatureDirectories(directory: String, family: ApiRouteFamily): String {
        var compact = ""
        for (symbol in family.symbols) {
            let label = overloadSignatureStem(symbol, extensionScope(symbol), true)
            var file = claimSignature(directory, label, symbol.id)
            if (file.isEmpty()) {
                if (compact.isEmpty()) { compact = compactOverloadDirectory(family) }
                file = claimSignature(compact, label, symbol.id)
            }
            if (file.isEmpty()) {
                throw IllegalArgumentException("cannot allocate distinct overload signature for '${symbol.id}'")
            }
            files[symbol.id] = file
        }
        compact
    }

    // The original allocator moved the entire family when even one child
    // did not fit. Do not claim a partial set before trying another directory.
    private func reserveDigestSignatures(directory: String, family: ApiRouteFamily): Bool {
        if (directory.size + API_HTML_INDEX.size + API_HTML_DIGEST_START + 2 > API_HTML_MAX_PATH) {
            return false
        }
        let assigned = ArrayList<String>()
        let pending = HashSet<String>()
        for (symbol in family.symbols) {
            let file = signatureFallback(directory, symbol.id, Some(pending))
            if (file.isEmpty()) { return false }
            assigned.add(file)
        }
        for (index in 0..assigned.size) {
            claims.reserve(assigned[index])
            files[family.symbols[index].id] = assigned[index]
        }
        true
    }

    // Replay the declaration-order and whole-family budget of the later publisher.
    private func reserveLegacyFamily(directory: String, family: ApiRouteFamily): String {
        sort(family.symbols, lessThan: { a, b => declaredBefore(a, b) })
        if (reserveLegacySignatures(directory, family)) { return "" }
        let compact = compactOverloadDirectory(family)
        if (!reserveLegacySignatures(compact, family)) {
            throw IllegalArgumentException("cannot allocate compact signatures for '${family.symbols[0].id}'")
        }
        compact
    }

    private func reserveLegacySignatures(directory: String, family: ApiRouteFamily): Bool {
        if (family.extensionSignatures && directory.size + API_HTML_SIGNATURE_PREFIX.size +
            family.legacySignatureBudget + API_HTML_INDEX.size > API_HTML_MAX_PATH) { return false }
        let names = if (family.extensionSignatures) { Some(HashSet<String>()) } else { None<HashSet<String>> }
        let assigned = ArrayList<String>()
        let pending = HashSet<String>()
        for (index in 0..family.symbols.size) {
            let symbol = family.symbols[index]
            let stem = if (family.extensionSignatures) { legacyExtensionSignatureStem(symbol) }
                else { (index + 1).toString() }
            let readable = directory + API_HTML_SIGNATURE_PREFIX + stem + API_HTML_INDEX
            if (readable.size > API_HTML_MAX_PATH) { return false }
            let available = names.map({ seen => seen.add(portableFileNameKey(stem)) }).getOrDefault({ => true })
            let file = if (available && claims.free(readable)) { readable }
                else { signatureFallback(directory, symbol.id, Some(pending)) }
            if (file.isEmpty()) { return false }
            assigned.add(file)
        }
        for (index in 0..assigned.size) {
            claims.reserve(assigned[index])
            files[family.symbols[index].id] = assigned[index]
        }
        true
    }

    private func legacyExtensionSignatureStem(symbol: SymbolDoc): String {
        let label = overloadSignatureStem(symbol, None, false)
        if (label.size <= API_HTML_COMPACT_SIGNATURE_BYTES) { return label }
        let first = if (symbol.parameters.isEmpty()) { "args" } else { symbol.parameters[0].typeRef.spelling }
        let prefix = compactApiStem(first, bytes: API_HTML_COMPACT_SIGNATURE_BYTES - API_HTML_DIGEST_START - 2)
        "${prefix}--${contractFingerprint(label)[..API_HTML_DIGEST_START]}"
    }

    private func claimSignature(directory: String, label: String, identity: String): String {
        let budget = API_HTML_MAX_PATH - directory.size - API_HTML_SIGNATURE_PREFIX.size - API_HTML_INDEX.size
        var stem = label
        if (label.size > budget) {
            let prefixBytes = budget - API_HTML_DIGEST_START - 2
            if (prefixBytes < 1) { return "" }
            // Labels are ASCII, and double hyphens are reserved for length compaction.
            stem = label[..prefixBytes] + "--" + contractFingerprint(label)[..API_HTML_DIGEST_START]
        }
        let readable = directory + API_HTML_SIGNATURE_PREFIX + stem + API_HTML_INDEX
        if (claims.claim(readable)) { return readable }
        let fallback = signatureFallback(directory, identity, None)
        if (!fallback.isEmpty()) { claims.reserve(fallback) }
        fallback
    }

    private func signatureFallback(directory: String, identity: String, pending: ?HashSet<String>): String {
        let digest = contractFingerprint(identity)
        for (length in API_HTML_DIGEST_START..=digest.size) {
            let file = directory + "/~" + digest[..length] + API_HTML_INDEX
            if (file.size > API_HTML_MAX_PATH) { break }
            if (claims.free(file) && pending.map({ paths => paths.add(file) }).getOrDefault({ => true })) {
                return file
            }
        }
        ""
    }

    private func compactOverloadDirectory(family: ApiRouteFamily): String {
        compactDirectory(family, extensionScope(family.symbols[0]))
    }

    private func compactDirectory(family: ApiRouteFamily, extension: ?ApiExtensionScope): String {
        let symbol = family.symbols[0]
        var root = "${fallbackRoot}/overloads/"
        if (let Some(scope) <- extension) {
            // A case or Unicode collision in a parent cannot be resolved by
            // renaming the method. Allocate one portable, scoped component
            // for the receiver, independent of which sibling appears first.
            let target = if (stableSignatures) {
                let start = scope.target.lastIndexOf("/").getOrDefault({ => -1 }) + 1
                hashedOverloadStem(scope.target[start..], API_HTML_COMPACT_TARGET_BYTES, scope.targetKey)
            } else { compactTargetStem(scope.target) }
            root += target + "/"
        }
        // A family must fit future signatures too without changing addresses.
        let budget = if (stableSignatures) { API_HTML_COMPACT_SIGNATURE_BYTES } else { family.legacySignatureBudget }
        let available = API_HTML_MAX_PATH - root.size - API_HTML_SIGNATURE_PREFIX.size - budget - API_HTML_INDEX.size
        let name = symbol.name
        let bytes = if (available < 49) { available } else { 49 }
        let stem = if (!stableSignatures) {
            if (name.size <= bytes && portableApiName(name)) { name }
            else { hashedOverloadStem(name, bytes, name) }
        } else if (family.extensionSignatures) {
            let portable = extensionMemberStem(name)
            if (portable.size <= bytes) { portable } else { hashedOverloadStem(name, bytes, name) }
        } else {
            // The compact root no longer contains the package or owner.
            // Encode the family identity before checking for collisions.
            hashedOverloadStem(name, bytes, family.key)
        }
        let readable = root + stem
        if (claims.free(readable)) { return readable }
        // A suffix is justified only when the compact directory is actually
        // occupied. Use the family identity, not its position in a traversal.
        let digest = contractFingerprint(family.key)
        for (length in API_HTML_DIGEST_START..=digest.size) {
            let room = available - length - 1
            if (room < 8) { break }
            let directory = root + compactOverloadStem(name, room) + "~" + digest[..length]
            if (claims.free(directory)) { return directory }
        }
        throw IllegalArgumentException("cannot allocate distinct compact overload route for '${family.symbols[0].id}'")
    }

    private func claimSuffixed(prefix: String, digest: String, family: ApiRouteFamily): Bool {
        for (length in API_HTML_DIGEST_START..=digest.size) {
            let directory = prefix + digest[..length]
            if (directory.size + API_HTML_INDEX.size > API_HTML_MAX_PATH) { break }
            if (claimFamily(directory, family)) { return true }
        }
        false
    }

    private func allocateFamily(family: ApiRouteFamily): Unit {
        if (!family.directory.isEmpty()) { return }
        let symbol = family.symbols[0]
        if (!digestSignatures && family.hasSignaturePages && (family.candidate.isEmpty() ||
            family.candidate.size + API_HTML_INDEX.size > API_HTML_MAX_PATH)) {
            if (claimFamily(compactOverloadDirectory(family), family)) { return }
            throw IllegalArgumentException("cannot allocate compact overload route for '${symbol.id}'")
        }
        if (stableSignatures && family.candidate.isEmpty()) {
            // Top-level declarations can abbreviate their names in a separate
            // namespace. A detached member must retain its owner and origin
            // from the first publication, even without a competing sibling.
            if (symbol.ownerId.isNone()) {
                let name = compactOverloadStem(symbol.name, API_HTML_COMPACT_TARGET_BYTES)
                if (claimFamily("${fallbackRoot}/declarations/${name}", family)) { return }
            }
            let identity = if (symbol.visibility == "private" && let Some(scope) <- extensionScope(symbol)) {
                apiFamilyKey(symbol, Some(scope))
            } else { symbol.id }
            let stem = hashedOverloadStem(symbol.name, API_HTML_COMPACT_TARGET_BYTES, identity)
            if (claimFamily("${fallbackRoot}/${stem}", family)) { return }
        }
        let digest = contractFingerprint(if (family.hasSignaturePages) { family.key } else { symbol.id })
        if (!family.candidate.isEmpty() && claimSuffixed(family.candidate + "~", digest, family)) { return }
        if (!claimSuffixed("${fallbackRoot}/${compactApiStem(symbol.name)}~", digest, family)) {
            throw IllegalArgumentException("cannot allocate distinct portable API route for '${symbol.id}'")
        }
    }
}
