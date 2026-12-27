protected package cjdoc.semantic.chir

import cjdoc.dependency.navigation.dependencyTypeShape
import cjdoc.provider.{SemanticSymbolRelationship, SemanticTypeRelationship, SourceDeclarationView}
import cjdoc.source.model.{SourceDeclaration, SourceImportFacts, SourceTypeRelationship}
import cjdoc_chir_protocol.*
import std.collection.*

// One worker response describes one package. Link records only to declarations
// issued in this session, in both directions, before accepting override edges.
internal class ChirPackageBindings {
    let summary: ChirWorkerSummary
    private let signatures = HashMap<String, ChirResolvedSignature>()
    private let sources = HashMap<Int64, SourceDeclarationView>()
    private let ambiguous = HashSet<Int64>()
    private let types = HashMap<String, SourceDeclarationView>()
    private let repeated = HashSet<String>()
    private let witnessedAliases = HashSet<String>()
    private var localNames: ?Array<String> = None
    private var hasAliases = false

    init(summary: ChirWorkerSummary) { this.summary = summary }

    func index(view: SourceDeclarationView, declarations: ReadOnlyList<SourceDeclarationView>,
        imports: Array<SourceImportFacts>, sourceByKey: HashMap<String, SourceDeclaration>): Unit {
        match (view.kind) {
            case "class" | "interface" | "struct" | "enum" | "typeAlias" =>
                if (types.contains(view.name)) { let _ = repeated.add(view.name) }
                types[view.name] = view
                if (view.kind == "typeAlias") { hasAliases = true }
            case "function" | "constructor" | "property" | "variable" =>
                if (let Some(signature) <- chirResolvedSignature(summary, view, declarations, imports, sourceByKey)) {
                    signatures[view.id.serialize()] = signature
                    let index = signature.recordIndex
                    if (sources.contains(index)) { let _ = ambiguous.add(index) }
                    sources[index] = view
                }
            case _ => ()
        }
    }

    func signature(key: String): ?ChirResolvedSignature {
        if (let Some(value) <- signatures.get(key)) {
            if (!ambiguous.contains(value.recordIndex)) { return Some(value) }
        }
        None
    }

    func hasAlias(name: String): Bool { witnessedAliases.contains(name) }

    // STS erases aliases. Require the alias itself in a uniquely bound source
    // signature and the corresponding single, concrete RHS in the CHIR tree.
    func collectAliasUses(sourceByKey: HashMap<String, SourceDeclaration>,
        importsByFile: HashMap<String, Array<SourceImportFacts>>): Unit {
        if (!hasAliases) { return }
        for ((index, view) in sources where !ambiguous.contains(index) && view.kind != "variable") {
            let record = summary.signatureRecords[index]
            var root: Int64 = 0
            for (position in 0..record.types.size where record.types[position].depth == 0) {
                let spelling = if (root < view.parameters.size) { view.parameters[root].typeSpelling }
                    else { view.returnTypeSpelling.getOrDefault({ => "" }) }
                root++
                let alias = match (types.get(spelling)) {
                    case Some(value) => value
                    case None => continue
                }
                if (alias.kind != "typeAlias" || alias.genericArity != 0 || repeated.contains(spelling) ||
                    witnessedAliases.contains(spelling) || alias.ownerId.isSome() ||
                    (position + 1 < record.types.size && record.types[position + 1].depth > 0)) { continue }
                if (!chirUnshadowedAliasUse(view, spelling, sourceByKey,
                    importsByFile.get(view.source.path).getOrDefault({ => [] }))) { continue }
                let tokens = sourceByKey[alias.id.serialize()].sourceApiSignatureTokens
                if (tokens.size < 3 || !tokens[tokens.size - 2].endsWith(":1:=")) { continue }
                let rhs = tokens[tokens.size - 1].split(":", 3)
                if (rhs.size != 3) { continue }
                let canonical = record.types[position].qualifiedName
                if (canonical == rhs[2] || canonical == view.packageName + "." + rhs[2] ||
                    canonical == "std.core." + rhs[2]) {
                    let _ = witnessedAliases.add(spelling)
                }
            }
        }
    }

    func relationships(view: SourceDeclarationView, source: SourceDeclaration, imports: Array<SourceImportFacts>):
        (Array<SemanticTypeRelationship>, Array<SemanticSymbolRelationship>) {
        let typeEdges = ArrayList<SemanticTypeRelationship>()
        let symbolEdges = ArrayList<SemanticSymbolRelationship>()
        for (edge in source.relationships where edge.kind == "superType" || edge.kind == "extensionTarget") {
            let record = match (matchRelation(view, edge, imports)) {
                case Some(value) => value
                case None => continue
            }
            let target = chirTypeRefFromNodes(record.types, 0, edge.targetSpelling, preserveSpelling: true)
            typeEdges.add(SemanticTypeRelationship(edge.kind, target))
            if (record.targetPackageName != view.packageName || repeated.contains(record.targetName)) { continue }
            if (let Some(local) <- types.get(record.targetName)) {
                if (local.kind == "typeAlias" || (record.kind == "inherits" && local.kind != "class") ||
                    ((record.kind == "conformsTo" || record.kind == "extendConformsTo") &&
                        local.kind != "interface")) { continue }
                symbolEdges.add(SemanticSymbolRelationship(edge.kind, edge.targetSpelling, "resolved",
                    targetSourceId: Some(local.id)))
            }
        }
        if (source.modifiers.contains("override")) {
            if (let Some(parent) <- overrideTarget(view)) {
                symbolEdges.add(SemanticSymbolRelationship("override", view.name, "resolved",
                    targetSourceId: Some(parent.id)))
            }
        }
        (typeEdges.toArray(), symbolEdges.toArray())
    }

    private func overrideTarget(view: SourceDeclarationView): ?SourceDeclarationView {
        let child = match (signature(view.id.serialize())) {
            case Some(value) => value.recordIndex
            case None => return None
        }
        if (let Some(index) <- summary.overrideCandidates.get(child)) {
            if (ambiguous.contains(index)) { return None }
            if (let Some(parent) <- sources.get(index)) {
                if (parent.name != view.name || parent.kind != view.kind) { return None }
                let childRecord = summary.signatureRecords[child]
                let parentRecord = summary.signatureRecords[index]
                for (edge in summary.relationRecords where edge.kind == "inherits" || edge.kind == "conformsTo") {
                    if (edge.packageName == view.packageName && edge.ownerPackageName == childRecord.ownerPackageName &&
                        edge.ownerName == childRecord.ownerName && edge.targetPackageName == parentRecord.ownerPackageName &&
                        edge.targetName == parentRecord.ownerName) { return Some(parent) }
                }
            }
        }
        None
    }

    private func matchRelation(view: SourceDeclarationView, edge: SourceTypeRelationship,
        imports: Array<SourceImportFacts>): ?ChirWorkerRelationRecord {
        let shape = match (dependencyTypeShape(edge.targetSpelling)) {
            case Some(value) => value
            case None => return None
        }
        var ownerPackage = view.packageName
        var ownerName = view.name
        if (view.kind == "extend") {
            let target = chirExtensionTargetMatch(summary, view.packageName, view.name)
            if (target[0] != 1) { return None }
            ownerPackage = target[1]
            ownerName = chirBaseTypeName(view.name)
        }
        if (localNames.isNone()) {
            let names = ArrayList<String>()
            for (name in types.keys()) { names.add(name) }
            localNames = Some(names.toArray())
        }
        var matched: ?ChirWorkerRelationRecord = None
        for (record in summary.relationRecords where record.packageName == view.packageName &&
            record.ownerPackageName == ownerPackage && record.ownerName == ownerName) {
            if (edge.kind == "extensionTarget") {
                if (record.kind != "extensionTarget") { continue }
            } else if (view.kind == "extend") {
                if (record.kind != "extendConformsTo") { continue }
            } else if (record.kind != "inherits" && record.kind != "conformsTo") { continue }
            if (chirMatchTypeSubtree(record.types, 0, 0, shape, view.packageName, imports,
                localNames.getOrThrow()) != record.types.size) { continue }
            if (matched.isSome()) { return None }
            matched = Some(record)
        }
        matched
    }
}

private func chirUnshadowedAliasUse(view: SourceDeclarationView, spelling: String,
    sourceByKey: HashMap<String, SourceDeclaration>, imports: Array<SourceImportFacts>): Bool {
    var scope = sourceByKey[view.id.serialize()]
    while (true) {
        if (scope.genericParameters.contains(spelling)) { return false }
        match (scope.ownerSourceKey) {
            case Some(key) => scope = sourceByKey[key]
            case None => break
        }
    }
    for (fact in imports) {
        if (fact.kind == "all" || fact.alias.getOrDefault({ => fact.member }) == spelling) { return false }
        for (item in fact.items) {
            let local = item.alias.getOrDefault({ => item.name })
            if (local == spelling || local.endsWith("." + spelling)) { return false }
        }
    }
    true
}
