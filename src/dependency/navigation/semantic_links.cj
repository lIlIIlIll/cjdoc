protected package cjdoc.dependency.navigation

import cjdoc.documentation.DocumentationQualityConfig
import cjdoc.model as public_model
import cjdoc.model.scopedGenericReference
import std.collection.*

private func semanticLinkVisible(symbol: public_model.SymbolDoc, audience: String,
    index: HashMap<String, public_model.SymbolDoc>): Bool {
    var current: ?public_model.SymbolDoc = Some(symbol)
    while (current.isSome()) {
        let value = current.getOrThrow()
        let visible = match (audience) {
            case "external" => value.visibility == "public" || value.visibility == "protected"
            case "package" => value.visibility != "private"
            case _ => true
        }
        if (!visible) { return false }
        current = match (value.ownerId) {
            case Some(ownerId) => index.get(ownerId)
            case None => None
        }
    }
    true
}

private func semanticLinkBase(target: String): String {
    match (target.indexOf("(")) {
        case Some(index) => target[..index]
        case None => target
    }
}

private func semanticLinkSignature(target: String): ?String {
    match (target.indexOf("(")) {
        case Some(index) =>
            let end = if (target.endsWith(")")) { target.size - 1 } else { target.size }
            if (end <= index + 1) { Some("") } else { Some(target[index + 1..end]) }
        case None => None
    }
}
private func semanticLinkTypeKey(value: String): String {
    value.trimAscii().replace(" ", "").replace("\t", "")
}

private func semanticLinkParameterTypeParts(signature: String): Array<String> {
    let parts = ArrayList<String>()
    let value = signature.trimAscii()
    if (value.isEmpty()) { return parts.toArray() }
    var start: Int64 = 0
    var angleDepth: Int64 = 0
    var roundDepth: Int64 = 0
    var squareDepth: Int64 = 0
    var index: Int64 = 0
    while (index < value.size) {
        match (value[index]) {
            case b'<' => angleDepth++
            case b'>' => if (angleDepth > 0) { angleDepth-- }
            case b'(' => roundDepth++
            case b')' => if (roundDepth > 0) { roundDepth-- }
            case b'[' => squareDepth++
            case b']' => if (squareDepth > 0) { squareDepth-- }
            case b',' =>
                if (angleDepth == 0 && roundDepth == 0 && squareDepth == 0) {
                    parts.add(value[start..index].trimAscii())
                    start = index + 1
                }
            case _ => ()
        }
        index++
    }
    parts.add(value[start..value.size].trimAscii())
    parts.toArray()
}

private func semanticLinkStructuredSignatureMatches(signature: String,
    candidate: public_model.SymbolDoc): Bool {
    if (signature.isEmpty()) { return candidate.parameters.isEmpty() }
    let expected = semanticLinkParameterTypeParts(signature)
    if (expected.size != candidate.parameters.size) { return false }
    var index: Int64 = 0
    while (index < expected.size) {
        let actual = candidate.parameters[index].typeRef
        let wanted = semanticLinkTypeKey(expected[index])
        let spellingMatches = wanted == semanticLinkTypeKey(actual.spelling)
        let canonicalMatches = match (actual.semantic.canonical) {
            case Some(canonical) => wanted == semanticLinkTypeKey(canonical)
            case None => false
        }
        if (!spellingMatches && !canonicalMatches) { return false }
        index++
    }
    true
}

private func semanticLinkCandidate(target: String, owner: public_model.SymbolDoc,
    candidate: public_model.SymbolDoc): Bool {
    if (target == candidate.id) { return true }
    if (candidate.moduleId != owner.moduleId) { return false }
    let base = semanticLinkBase(target)
    let signature = semanticLinkSignature(target)
    let baseMatches = base == candidate.qualifiedName || base == candidate.name ||
        base == "${candidate.packageName}.${candidate.name}" ||
        base == "${candidate.packageName}.${candidate.qualifiedName}"
    if (!baseMatches) { return false }
    match (signature) {
        case Some(value) => semanticLinkStructuredSignatureMatches(value, candidate)
        case None => true
    }
}

private func semanticLinkScore(target: String, owner: public_model.SymbolDoc,
    candidate: public_model.SymbolDoc): Int64 {
    var score: Int64 = if (candidate.packageName == owner.packageName) { 4 } else { 0 }
    let base = semanticLinkBase(target)
    let signature = semanticLinkSignature(target)
    if (target == candidate.id) { score += 16 }
    if (base == candidate.qualifiedName) { score += 12 }
    if (base == "${candidate.packageName}.${candidate.qualifiedName}") { score += 10 }
    if (base == candidate.name) { score += 4 }
    match (signature) {
        case Some(_) => score += 18
        case None => ()
    }
    score
}

private func semanticLinkStableHash(value: String): String {
    var first: Int64 = 0
    var second: Int64 = 0
    for (byte in value.toArray()) {
        first = (first * 131 + Int64(byte)) % 2147483647
        second = (second * 257 + Int64(byte)) % 2147483629
    }
    "${first}-${second}"
}

protected func semanticLinkLocalUrl(symbolId: String): String {
    let digits = "0123456789abcdef"
    let out = StringBuilder()
    for (byte in symbolId.toArray()) {
        let high = Int64((byte >> 4) & 15)
        let low = Int64(byte & 15)
        out.append(digits[high..high + 1])
        out.append(digits[low..low + 1])
    }
    let slug = out.toString()
    let bounded = if (slug.size <= 96) { slug } else {
        slug[..64] + "--" + semanticLinkStableHash(symbolId)
    }
    "symbols/symbol-${bounded}.html"
}

// The dependency pass can resolve an import alias that has no local spelling
// match. Keep the node, not a provisional diagnostic or a partial status.
protected class PendingSemanticLinks {
    private let config: ?DocumentationQualityConfig
    private let links = ArrayList<(public_model.MarkdownNodeMetadata, public_model.SymbolDoc, String)>()

    private let deferExternal: Bool

    init(config: ?DocumentationQualityConfig, deferExternal: Bool) {
        this.config = config
        this.deferExternal = deferExternal
    }

    // Wait for import and catalog resolution before diagnosing a reference.
    func appendTagDiagnostics(owner: public_model.SymbolDoc, binder: DependencyNavigationBinder,
        diagnostics: ArrayList<public_model.Diagnostic>): Unit {
        if (config.isNone() || owner.documentation.isNone()) { return }
        let comment = owner.documentation.getOrThrow()
        let policy = config.getOrThrow()
        // Localized comments can project the same reference into both collections.
        let reported = if (comment.localizedTexts.isEmpty()) { None<HashSet<String>> } else { Some(HashSet<String>()) }
        let report = { subject: String, localState: String, hasLocalTarget: Bool, navigation: public_model.TypeNavigation =>
            // Without a catalog the binder resolves manual indexes but emits no diagnostics.
            let manualConflict = !deferExternal && navigation.state == "ambiguous"
            if (subject.isEmpty() || (!manualConflict && !needsSeeLint(navigation, hasLocalTarget)) ||
                !binder.reportsFor(owner)) { return }
            if (reported.isSome() && !reported.getOrThrow().add(subject)) { return }
            // A qualified lookup miss does not disprove multiple simple-name matches.
            let ambiguous = navigation.state == "ambiguous" ||
                (navigation.state == "unresolved" && localState == "ambiguous")
            let severity = if (ambiguous) {
                if (deferExternal) { binder.inputs.ambiguousSeverity } else { policy.severity("ambiguous-link") }
            } else if (navigation.state == "unresolved") {
                policy.missingSeeSeverity(if (deferExternal) { binder.inputs.unresolvedSeverity }
                    else { policy.severity("unresolved-type-link") })
            } else {
                // A generic parameter is not a missing declaration.
                policy.severity("unresolved-type-link")
            }
            if (severity == "off") { return }
            let state = if (ambiguous) { "ambiguous" } else { "unresolved" }
            diagnostics.add(public_model.Diagnostic(severity, "CJDOC3008",
                "${state} semantic reference '${subject}'", source: Some(owner.source), symbolId: Some(owner.id)))
        }
        for (tag in comment.tags where tag.name == "see") {
            report(tag.subject, tag.referenceState, tag.targetSymbolId.isSome(), tag.navigation.getOrThrow())
        }
        for (text in comment.localizedTexts) {
            if (text.kind == "see") {
                report(text.subject, text.referenceState, text.targetSymbolId.isSome(), text.navigation.getOrThrow())
            } else if (text.kind == "throws" && !deferExternal && text.referenceState != "resolved") {
                // With a catalog the binder already owns @throws navigation diagnostics.
                if (text.navigation.getOrThrow().reason == "target excluded by documentation audience" ||
                    !binder.reportsFor(owner)) { continue }
                let rule = if (text.referenceState == "ambiguous") { "ambiguous-link" } else { "unresolved-type-link" }
                let severity = policy.severity(rule)
                if (severity == "off") { continue }
                let language = text.language.getOrDefault({ => "unknown" })
                diagnostics.add(public_model.Diagnostic(severity, "CJDOC3109",
                    "language ${language}: @throws target '${text.subject}' has no unique local binding",
                    source: text.source, symbolId: Some(owner.id)))
            }
        }
    }

    func add(metadata: public_model.MarkdownNodeMetadata, owner: public_model.SymbolDoc, language: String): Unit {
        // A unique raw spelling may conflict with a qualified name during binding.
        if (!deferExternal && config.isSome()) {
            links.add((metadata, owner, language))
        }
    }

    func appendDiagnostics(binder: DependencyNavigationBinder, diagnostics: ArrayList<public_model.Diagnostic>): Unit {
        for ((metadata, owner, language) in links) {
            let state = metadata.semanticState.getOrThrow()
            if (state == "resolved" || !binder.reportsFor(owner)) { continue }
            if (let Some(decision) <- metadata.semanticNavigation) {
                if (decision.reason == "target excluded by documentation audience") { continue }
            }
            let rule = if (state == "ambiguous") { "ambiguous-link" } else { "unresolved-type-link" }
            let severity = config.getOrThrow().severity(rule)
            if (severity == "off") { continue }
            let target = metadata.semanticTarget.getOrThrow()
            let (code, reason) = match (state) {
                case "ambiguous" => ("CJDOC2030", "is ambiguous")
                case "unavailable" => ("CJDOC2031", "is unavailable")
                case _ => ("CJDOC2032", "could not be resolved")
            }
            let prefix = if (language.isEmpty()) { "" } else { "language ${language}: " }
            diagnostics.add(public_model.Diagnostic(severity, code, "${prefix}semantic link target '${target}' ${reason}",
                source: Some(owner.source), symbolId: Some(owner.id)))
        }
    }
}

private func resolveExternalLink(target: String, resolvers: Array<ExternalDocResolver>): (String, String) {
    var resolvedUrl = ""
    var ambiguous = false
    var unavailable = false
    for (resolver in resolvers) {
        if (resolver.state != "available") {
            unavailable = true
            continue
        }
        let (url, isAmbiguous) = resolver.matchTarget(target)
        if (isAmbiguous) {
            ambiguous = true
        } else if (!url.isEmpty()) {
            if (!resolvedUrl.isEmpty() && resolvedUrl != url) { ambiguous = true }
            resolvedUrl = url
        }
    }
    if (ambiguous) { return ("ambiguous", "") }
    if (!resolvedUrl.isEmpty()) { return ("resolved", resolvedUrl) }
    if (unavailable) { return ("unavailable", "") }
    ("unresolved", "")
}

private func resolveSemanticLinkNode(node: public_model.MarkdownNode, owner: public_model.SymbolDoc,
    declarations: Array<public_model.SymbolDoc>, index: HashMap<String, public_model.SymbolDoc>,
    audience: String, resolvers: Array<ExternalDocResolver>, pending: PendingSemanticLinks,
    language: String): Unit {
    if (node.kind == "semantic_link") {
        match (node.metadata) {
            case Some(metadata) =>
                let target = metadata.semanticTarget.getOrThrow()
                if (scopedGenericReference(owner, target, index)) {
                    metadata.semanticState = "unavailable"
                    metadata.semanticTargetSymbolId = None
                    metadata.semanticExternalUrl = None
                    for (child in node.children) {
                        resolveSemanticLinkNode(child, owner, declarations, index, audience, resolvers, pending, language)
                    }
                    return
                }
                var bestScore: Int64 = -1
                let matches = ArrayList<public_model.SymbolDoc>()
                for (candidate in declarations) {
                    if (!semanticLinkVisible(candidate, audience, index) ||
                        !semanticLinkCandidate(target, owner, candidate)) { continue }
                    let score = semanticLinkScore(target, owner, candidate)
                    if (score > bestScore) {
                        bestScore = score
                        matches.clear()
                        matches.add(candidate)
                    } else if (score == bestScore) {
                        matches.add(candidate)
                    }
                }
                if (matches.size == 1) {
                    let resolved = matches[0]
                    metadata.semanticState = "resolved"
                    metadata.semanticTargetSymbolId = Some(resolved.id)
                    metadata.semanticExternalUrl = Some(semanticLinkLocalUrl(resolved.id))
                } else if (matches.size > 1) {
                    metadata.semanticState = "ambiguous"
                    metadata.semanticTargetSymbolId = None
                    metadata.semanticExternalUrl = None
                } else {
                    let (state, url) = resolveExternalLink(target, resolvers)
                    metadata.semanticState = state
                    metadata.semanticTargetSymbolId = None
                    metadata.semanticExternalUrl = if (state == "resolved") { Some(url) } else { None }
                }
                pending.add(metadata, owner, language)
            case None => ()
        }
    }
    for (child in node.children) {
        resolveSemanticLinkNode(child, owner, declarations, index, audience, resolvers, pending, language)
    }
}

// publicComment reuses localized trees for the default body, examples and
// admonition tags. Both passes must visit an authored link exactly once.
internal func visitCommentMarkdown(comment: public_model.DocComment,
    visit: (public_model.MarkdownNode, String) -> Unit): Unit {
    let ordinary = comment.localizationScope == "admonitions" || comment.localizedTexts.isEmpty()
    if (ordinary) { visit(comment.markdown, "") }
    for (text in comment.localizedTexts) {
        visit(text.markdown, text.language.getOrDefault({ => "unknown" }))
    }
    if (!ordinary) { return }
    for (tag in comment.tags) {
        if (let Some(tree) <- tag.exampleMarkdown) { visit(tree, "") }
        if (tag.name == "deprecated") {
            if (let Some(tree) <- tag.descriptionMarkdown) { visit(tree, "") }
        }
    }
}

protected func resolvePublicSemanticLinks(declarations: Array<public_model.SymbolDoc>, audience: String,
    config: ?DocumentationQualityConfig, resolvers: Array<ExternalDocResolver>,
    deferExternal!: Bool = false): PendingSemanticLinks {
    let index = HashMap<String, public_model.SymbolDoc>()
    for (symbol in declarations) { index[symbol.id] = symbol }
    // With a catalog, the dependency binder reports the final outcome for
    // every link, including ambiguities. Never enqueue a second diagnostic.
    let pending = PendingSemanticLinks(config, deferExternal)
    for (symbol in declarations) {
        if (let Some(comment) <- symbol.documentation) {
            visitCommentMarkdown(comment, { tree, language =>
                resolveSemanticLinkNode(tree, symbol, declarations, index, audience, resolvers, pending, language)
            })
        }
    }
    pending
}
