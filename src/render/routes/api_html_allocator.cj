protected package cjdoc.render.routes

import cjdoc.model.*
import std.collection.*
import std.sort.*

internal class ApiRouteAllocator {
    private let files: HashMap<String, String>
    private let choices: ArrayList<ApiHtmlChoice>
    private let claims = ApiRouteClaims()
    private let packages = HashMap<String, String>()
    private let extensionsById = HashMap<String, ApiExtensionScope>()
    private let compactOrdinals = HashMap<String, Int64>()
    private let moduleStems = HashMap<String, String>()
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
        if (stableSignatures) {
            // Unpublished receivers have no type page to separate modules.
            // A logical workspace path is stable even before a sibling extends.
            for (source in documentation.modules where source.role != "root") {
                let stem = StringBuilder()
                stem.append("module-")
                appendSignatureType(stem, if (source.sourcePrefix.isEmpty()) { source.id } else { source.sourcePrefix })
                moduleStems[source.id] = stem.toString()
            }
        }
        for (page in documentation.pages) { claims.reserve(page.route) }
        for (file in ["index.html", "validation.html", "style.css", "search.js", "search-index.js",
            "search-index.json", "sidebar-index.js", "theme-bootstrap.js", "symbol-alias.js",
            "symbol-index.json", "llms.txt", "llms-full.txt", "machine-manifest.json", "sitemap.xml",
            "site-manifest.json", "language-routes.js", "version-routes.js"]) {
            claims.reserve(file)
        }
        // These are generator-owned subtrees in at least one publication mode.
        for (root in API_HTML_RESERVED_ROOTS) { claims.reserve(root) }
        // Default-language API pages share a root with every language directory.
        if (let Some(options) <- documentation.languageOptions) {
            for (language in options.languages) { claims.reserve(language) }
        }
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
        if (stableSignatures && !extensions.isEmpty()) { indexCompactTargets(symbols) }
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

    private func indexCompactTargets(symbols: HashMap<String, SymbolDoc>): Unit {
        let compactTargets = HashMap<String, ArrayList<SymbolDoc>>()
        for (owner in symbols.values() where owner.ownerId.isNone()) {
            if (owner.kind != "class" && owner.kind != "struct" && owner.kind != "enum" &&
                owner.kind != "interface" && owner.kind != "typeAlias") { continue }
            let key = compactTargetKey(owner)
            match (compactTargets.get(key)) {
                case Some(group) => group.add(owner)
                case None => compactTargets[key] = ArrayList<SymbolDoc>([owner])
            }
        }
        // Number ambiguous type abbreviations, not the extensions that
        // happen to be present. No absent block reserves a file or a digest.
        for (group in compactTargets.values() where group.size > 1) {
            sort(group, lessThan: { a, b => a.id < b.id })
            for (index in 1..group.size) { compactOrdinals[group[index].id] = index + 1 }
        }
    }

    private func claimCompactExtension(symbol: SymbolDoc, scope: SymbolDoc, ordinal: Int64, identity: String): String {
        // One component avoids a conflicting parent on case-insensitive volumes.
        // Unpublished receivers have no type inventory from which to reserve
        // abbreviations. Keep their namespace separate and retain lost identity.
        let unbound = scope.kind == "extend"
        let stem = if (unbound) {
            let head = extensionTargetHead(symbol)
            let prefix = moduleStems.get(symbol.moduleId).map({ name => name + "-" }).getOrDefault({ => "" })
            let readable = if (head.size <= API_HTML_COMPACT_TARGET_BYTES) { extensionMemberStem(head) } else { "" }
            if (!readable.isEmpty() && prefix.size + readable.size <= API_HTML_COMPACT_TARGET_BYTES) {
                prefix + readable
            } else { hashedOverloadStem(head, API_HTML_COMPACT_TARGET_BYTES, identity) }
        } else {
            let short = compactOverloadStem(scope.name, API_HTML_COMPACT_TARGET_BYTES)
            match (compactOrdinals.get(scope.id)) {
                case Some(rank) => "${short}--${rank}"
                case None => short
            }
        }
        let parent = if (unbound) { "${fallbackRoot}/extensions/external/" } else { "${fallbackRoot}/extensions/" }
        let leaf = "${stem}-extension-${ordinal}"
        let budget = API_HTML_MAX_PATH - parent.size - leaf.size - API_HTML_INDEX.size
        let directory = parent + compactExtensionPackage(scope, budget) + leaf
        if (claim(directory)) { return directory }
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
        let digest = contractFingerprint(identity)
        for (length in API_HTML_DIGEST_START..=digest.size) {
            let fallback = directory + "~" + digest[..length]
            if (fallback.size + API_HTML_INDEX.size > API_HTML_MAX_PATH) { break }
            if (claim(fallback)) { return fallback }
        }
        ""
    }

    // The type an extension augments owns its directory. Without a resolved
    // extension target the source spelling's head still names that type.
    private func extensionTargetDirectory(symbol: SymbolDoc, boundId: ?String): String {
        var parent = match (packages.get(symbol.packageName)) {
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
        if (let Some(stem) <- moduleStems.get(symbol.moduleId)) { parent += stem + "/" }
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
