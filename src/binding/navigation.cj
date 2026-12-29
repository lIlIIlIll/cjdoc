protected package cjdoc.binding

import cjdoc.dependency.graph.DependencyNavigationWork
import cjdoc.dependency.navigation.DependencyImportIndex
import cjdoc.semantic.SymbolRelationship
import cjdoc.source.model.{SourceDeclaration, SourceFileOrigin, SourceSnapshot, TypeRef}
import std.collection.*

// Navigation needs source visibility (not provider visibility), top-level aliases,
// and the original owner ordinal. Ordinary leaf functions need only their key.
internal class NavigationSources {
    let sourceFileOrigins: ArrayList<SourceFileOrigin>
    let candidates = ArrayList<SourceDeclaration>()
    let owners = ArrayList<(Int64, SourceDeclaration)>()
    let keys: ArrayList<String>

    init(source: SourceSnapshot) {
        sourceFileOrigins = source.sourceFileOrigins
        keys = ArrayList<String>(source.declarations.size)
    }

    func record(declaration: SourceDeclaration): Unit {
        if (typeTargetCandidate(declaration) || declaration.kind == "typeAlias") { candidates.add(declaration) }
        if (!declaration.relationships.isEmpty()) { owners.add((keys.size, declaration)) }
        keys.add(declaration.sourceKey)
    }
}

protected class NavigationTarget {
    protected let symbolId: ?String
    protected let ambiguous: Bool

    init(symbolId: ?String, ambiguous!: Bool = false) {
        this.symbolId = symbolId
        this.ambiguous = ambiguous
    }
}

private func navigationHead(spelling: String): String {
    var head = spelling.trimAscii()
    match (head.indexOf("<")) {
        case Some(index) => head = head[..index].trimAscii()
        case None => ()
    }
    if (head.endsWith("?")) { head = head[..head.size - 1].trimAscii() }
    head
}
private func navigationTypeKey(value: String): String {
    value.trimAscii().replace(" ", "").replace("\t", "")
}

private func navigationTypeMatches(left: TypeRef, right: TypeRef): Bool {
    if (left.kind != right.kind || left.nullable != right.nullable ||
        left.arguments.size != right.arguments.size) { return false }
    let spellingMatches = navigationTypeKey(left.display) == navigationTypeKey(right.display)
    let canonicalMatches = match ((left.canonical, right.canonical)) {
        case (Some(leftCanonical), Some(rightCanonical)) =>
            navigationTypeKey(leftCanonical) == navigationTypeKey(rightCanonical)
        case _ => false
    }
    if (!spellingMatches && !canonicalMatches) { return false }
    var index: Int64 = 0
    while (index < left.arguments.size) {
        if (!navigationTypeMatches(left.arguments[index], right.arguments[index])) { return false }
        index++
    }
    true
}

private func navigationParameterSignaturesMatch(left: SymbolDoc, right: SymbolDoc): Bool {
    if (left.parameters.size != right.parameters.size) { return false }
    var index: Int64 = 0
    while (index < left.parameters.size) {
        if (!navigationTypeMatches(left.parameters[index].typeRef, right.parameters[index].typeRef)) {
            return false
        }
        index++
    }
    true
}

private func navigationRelationshipName(display: String): String {
    match (display.indexOf("(")) {
        case Some(index) => display[..index].trimAscii()
        case None => display.trimAscii()
    }
}

private func typeTargetCandidate(candidate: SourceDeclaration): Bool {
    candidate.kind == "class" || candidate.kind == "struct" ||
        candidate.kind == "interface" || candidate.kind == "enum"
}

private func receiverVisibleFrom(candidate: SourceDeclaration, packageName: String): Bool {
    if (candidate.packageName == packageName) { return true }
    match (candidate.visibility) {
        case "public" | "protected" => true
        case "internal" => packageName.startsWith(candidate.packageName + ".")
        case _ => false
    }
}

private func matchesNavigationTarget(head: String, owner: SourceDeclaration,
    candidate: SourceDeclaration): Bool {
    if (candidate.sourceKey == owner.sourceKey || candidate.moduleId != owner.moduleId ||
        !typeTargetCandidate(candidate)) { return false }
    if (!head.contains(".") && candidate.packageName != owner.packageName) { return false }
    if (!receiverVisibleFrom(candidate, owner.packageName)) { return false }
    head == candidate.name || head == "${candidate.packageName}.${candidate.name}"
}

private func navigationScore(head: String, owner: SourceDeclaration,
    candidate: SourceDeclaration): Int64 {
    var score: Int64 = if (candidate.packageName == owner.packageName) { 4 } else { 1 }
    if (head == "${candidate.packageName}.${candidate.name}") { score += 4 }
    if (head == candidate.name) { score += 2 }
    score
}

private func unavailableNavigationTarget(ambiguous!: Bool = false): NavigationTarget {
    let noId: ?String = None
    NavigationTarget(noId, ambiguous: ambiguous)
}

private func findNavigationTarget(spelling: String, owner: SourceDeclaration,
    source: NavigationSources, idsBySourceKey: HashMap<String, String>): NavigationTarget {
    let head = navigationHead(spelling)
    var bestScore: Int64 = -1
    var best = ArrayList<Int64>()
    var index: Int64 = 0
    while (index < source.candidates.size) {
        let candidate = source.candidates[index]
        if (!matchesNavigationTarget(head, owner, candidate)) {
            index++
            continue
        }
        let score = navigationScore(head, owner, candidate)
        if (score > bestScore) {
            bestScore = score
            best = ArrayList<Int64>([index])
        } else if (score == bestScore) {
            best.add(index)
        }
        index++
    }
    if (best.isEmpty()) { return unavailableNavigationTarget() }
    if (best.size > 1) { return unavailableNavigationTarget(ambiguous: true) }
    match (idsBySourceKey.get(source.candidates[best[0]].sourceKey)) {
        case Some(id) => NavigationTarget(Some(id))
        case None => unavailableNavigationTarget()
    }
}

// Use the same bounded AST selector as type navigation, including grouped
// wildcards and aliases. A sibling file's imports are not binding evidence.
private class NavigationImports {
    private let indexes = HashMap<String, DependencyImportIndex>()
    private let work = DependencyNavigationWork()
    private let packages: ReExportLookupIndex

    init(documentation: DocumentationSet) {
        packages = ReExportLookupIndex(documentation)
    }

    func selects(names: HashSet<String>, owner: SourceDeclaration, candidate: SourceDeclaration): Bool {
        let qualified = "${candidate.packageName}.${candidate.name}"
        var qualifier: ?String = None
        if (!names.contains(qualified)) {
            qualifier = packages.modulesById.get(candidate.moduleId).flatMap({ module => module.organization })
            if (let Some(org) <- qualifier) {
                if (!names.contains("${org}::${qualified}")) { return false }
            } else { return false }
        }
        // A matching spelling in an unrelated workspace module is not a target.
        let selection = packages.select(owner.moduleId, candidate.packageName, qualifier)
        if (let Some(pkg) <- selection.packageDoc) { return pkg.moduleId == candidate.moduleId }
        false
    }

    func names(source: NavigationSources, owner: SourceDeclaration, head: String): HashSet<String> {
        let key = "${owner.moduleId}\n${owner.source.path}"
        if (let Some(index) <- indexes.get(key)) {
            return HashSet<String>(index.candidates(head, work))
        }
        var origin: ?SourceFileOrigin = None
        for (file in source.sourceFileOrigins where file.moduleId == owner.moduleId &&
            file.packageName == owner.packageName && file.logicalPath == owner.source.path) {
            if (origin.isSome()) { return HashSet<String>() }
            origin = Some(file)
        }
        if (let Some(file) <- origin) {
            let index = DependencyImportIndex(file, work)
            indexes[key] = index
            return HashSet<String>(index.candidates(head, work))
        }
        HashSet<String>()
    }
}

private func importedNavigationTarget(spelling: String, owner: SourceDeclaration,
    source: NavigationSources, idsBySourceKey: HashMap<String, String>, imports: NavigationImports): NavigationTarget {
    let head = navigationTypeKey(navigationHead(spelling))
    let names = imports.names(source, owner, head)
    if (names.isEmpty()) { return unavailableNavigationTarget() }
    var selected: ?SourceDeclaration = None
    for (candidate in source.candidates where candidate.ownerIndex < 0) {
        if (candidate.kind == "typeAlias" && candidate.moduleId == owner.moduleId &&
            candidate.packageName == owner.packageName && candidate.name == head) {
            return unavailableNavigationTarget()
        }
        if (!typeTargetCandidate(candidate) || candidate.sourceKey == owner.sourceKey ||
            !receiverVisibleFrom(candidate, owner.packageName) ||
            (candidate.moduleId != owner.moduleId && candidate.visibility != "public") ||
            !imports.selects(names, owner, candidate)) { continue }
        if (selected.isSome()) { return unavailableNavigationTarget(ambiguous: true) }
        selected = Some(candidate)
    }
    match (selected) {
        case Some(candidate) => NavigationTarget(idsBySourceKey.get(candidate.sourceKey))
        case None => unavailableNavigationTarget()
    }
}

private func supportsNavigation(documentation: DocumentationSet, moduleId: String): Bool {
    for (binding in documentation.semanticBindings) {
        if (binding.moduleId == moduleId) { return binding.capabilities.symbolRelationships }
    }
    false
}

private func setNavigationRelationship(symbol: SymbolDoc, kind: String, display: String,
    target: NavigationTarget): Unit {
    var unavailableIndex: Int64 = -1
    var found = false
    var index: Int64 = 0
    for (relationship in symbol.symbolRelationships) {
        if (relationship.kind != kind || relationship.targetDisplay != display) {
            index++
            continue
        }
        found = true
        if (relationship.state == "resolved" || relationship.targetSymbolId.isSome() ||
            relationship.targetSourceKey.isSome()) {
            // A provider-supplied identity, including a non-resolved one, is
            // authoritative. AST name matching must not redirect it.
            return
        }
        if (relationship.state == "partial") {
            // A unique local destination does not make the provider's fact complete.
            relationship.targetSymbolId = target.symbolId
            return
        }
        if (relationship.state == "unavailable") { unavailableIndex = index }
        index++
    }
    if (unavailableIndex >= 0) {
        let relationship = symbol.symbolRelationships[unavailableIndex]
        match (target.symbolId) {
            case Some(id) =>
                relationship.state = "resolved"
                relationship.targetSymbolId = Some(id)
            case None => if (target.ambiguous) {
                relationship.state = "ambiguous"
                relationship.targetSymbolId = None
            }
        }
        return
    }
    if (found) { return }
    match (target.symbolId) {
        case Some(id) => symbol.symbolRelationships.add(
            SymbolRelationship(kind, display, "resolved", targetSymbolId: Some(id)))
        case None => if (target.ambiguous) {
            symbol.symbolRelationships.add(SymbolRelationship(kind, display, "ambiguous"))
        }
    }
}

private func reverseKind(kind: String, source: SymbolDoc, target: SymbolDoc): ?String {
    match (kind) {
        case "superType" => if (target.kind == "interface" && source.kind != "interface") {
            Some("implementedBy")
        } else { Some("subType") }
        case "implements" => Some("implementedBy")
        case "extensionTarget" => Some("extendedBy")
        case "override" => Some("overriddenBy")
        case _ => None
    }
}

private func addReverseRelationship(target: SymbolDoc, source: SymbolDoc, kind: String,
    state: String): Unit {
    // AST superType and provider implements may describe the same declaration.
    // Two extend blocks can have the same spelling but different identities.
    for (existing in target.symbolRelationships where existing.kind == kind &&
        existing.targetSymbolId == Some(source.id)) {
        // A resolved AST spelling must not upgrade a provider's partial contract.
        if (existing.state == "resolved" && state == "partial") { existing.state = state }
        return
    }
    target.symbolRelationships.add(SymbolRelationship(kind, source.qualifiedName, state,
        targetSymbolId: Some(source.id)))
}

private func resolveSourceTypeRelations(source: NavigationSources, documentation: DocumentationSet,
    idsBySourceKey: HashMap<String, String>, omittedIndices: HashSet<Int64>): Unit {
    let imports = NavigationImports(documentation)
    for ((index, sourceDeclaration) in source.owners) {
        if (omittedIndices.contains(index)) { continue }
        let symbol = documentation.symbols[index]
        if (supportsNavigation(documentation, symbol.moduleId)) {
            for (relationship in sourceDeclaration.relationships) {
                var target = findNavigationTarget(relationship.targetSpelling, sourceDeclaration, source,
                    idsBySourceKey)
                if ((relationship.kind == "extensionTarget" || relationship.kind == "superType") &&
                    target.symbolId.isNone() && !target.ambiguous) {
                    target = importedNavigationTarget(relationship.targetSpelling, sourceDeclaration, source,
                        idsBySourceKey, imports)
                }
                setNavigationRelationship(symbol, relationship.kind, relationship.targetSpelling, target)
            }
        }
    }
}

private func ownerSymbol(symbols: ArrayList<SymbolDoc>, symbol: SymbolDoc): ?SymbolDoc {
    match (symbol.ownerId) {
        case Some(ownerId) =>
            for (candidate in symbols) {
                if (candidate.id == ownerId) { return Some(candidate) }
            }
            None
        case None => None
    }
}

private func resolveOverrideRelations(documentation: DocumentationSet,
    omittedIndices: HashSet<Int64>): Unit {
    var symbolIndex: Int64 = 0
    while (symbolIndex < documentation.symbols.size) {
        let symbol = documentation.symbols[symbolIndex]
        if (omittedIndices.contains(symbolIndex)) {
            symbolIndex++
            continue
        }
        if (symbol.semanticProvider == "ast" || !supportsNavigation(documentation, symbol.moduleId)) {
            symbolIndex++
            continue
        }
        for (relationship in symbol.symbolRelationships) {
            if (relationship.kind != "override" || relationship.targetSymbolId.isSome()) { continue }
            let owner = match (ownerSymbol(documentation.symbols, symbol)) {
                case Some(value) => value
                case None => continue
            }
            let matches = ArrayList<SymbolDoc>()
            for (parent in owner.symbolRelationships) {
                if (parent.kind != "superType" && parent.kind != "extensionTarget") { continue }
                if (parent.state != "resolved") { continue }
                match (parent.targetSymbolId) {
                    case Some(parentId) =>
                        for (candidate in documentation.symbols) {
                            match (candidate.ownerId) {
                                case Some(ownerId) =>
                                    if (ownerId == parentId &&
                                        candidate.name == navigationRelationshipName(relationship.targetDisplay) &&
                                        navigationParameterSignaturesMatch(symbol, candidate)) { matches.add(candidate) }
                                case None => ()
                            }
                        }
                    case None => ()
                }
            }
            if (matches.size == 1) {
                relationship.state = "resolved"
                relationship.targetSymbolId = Some(matches[0].id)
            } else if (matches.size > 1) {
                relationship.state = "ambiguous"
                relationship.targetSymbolId = None
            }
        }
        symbolIndex++
    }
}

private func resolveReverseRelations(documentation: DocumentationSet,
    omittedIndices: HashSet<Int64>): Unit {
    let targets = HashMap<String, SymbolDoc>()
    for (index in 0..documentation.symbols.size where !omittedIndices.contains(index)) {
        let symbol = documentation.symbols[index]
        if (supportsNavigation(documentation, symbol.moduleId)) { targets[symbol.id] = symbol }
    }
    for (index in 0..documentation.symbols.size where !omittedIndices.contains(index)) {
        let source = documentation.symbols[index]
        if (!targets.contains(source.id)) { continue }
        for (relation in source.symbolRelationships) {
            if (relation.state != "resolved" && relation.state != "partial") { continue }
            let id = match (relation.targetSymbolId) { case Some(value) => value; case None => continue }
            if (id == source.id) { continue }
            let target = match (targets.get(id)) { case Some(value) => value; case None => continue }
            if (let Some(kind) <- reverseKind(relation.kind, source, target)) {
                if (kind == "overriddenBy" && relation.state != "resolved") { continue }
                addReverseRelationship(target, source, kind, relation.state)
            }
        }
    }
}

internal func resolveNavigationRelations(source: NavigationSources, documentation: DocumentationSet,
    idsBySourceKey: HashMap<String, String>, omittedIndices: HashSet<Int64>): Unit {
    resolveSourceTypeRelations(source, documentation, idsBySourceKey, omittedIndices)
    resolveOverrideRelations(documentation, omittedIndices)
    resolveReverseRelations(documentation, omittedIndices)
}
