protected package cjdoc.dependency.navigation

import cjdoc.source.model.SourceFileOrigin
import cjdoc.model.comparePublicDiagnostic
import cjdoc.model as nav_model
import std.collection.*
import std.sort.*

private func bindDependencyMarkdown(node: nav_model.MarkdownNode, owner: nav_model.SymbolDoc,
    binder: DependencyNavigationBinder, importScope!: Bool = true): Unit {
    if (node.kind == "semantic_link") {
        if (let Some(metadata) <- node.metadata) {
            if (let Some(target) <- metadata.semanticTarget) {
                let decision = binder.resolveReference(owner, target, importScope: importScope,
                    preferredLocalId: metadata.semanticTargetSymbolId)
                metadata.semanticNavigation = Some(decision)
                metadata.semanticState = decision.state
                metadata.semanticExternalUrl = if (decision.state == "resolved") { Some(decision.url) } else { None }
                metadata.semanticTargetSymbolId = if (decision.state == "resolved" && decision.documentSetId.isEmpty() &&
                    decision.matchLevel == "exact") { Some(decision.symbolKey) } else { None }
            }
        }
    }
    for (child in node.children) { bindDependencyMarkdown(child, owner, binder, importScope: importScope) }
}

private func replacementNavigation(tag: nav_model.DocTag, count: Int64, owner: nav_model.SymbolDoc,
    binder: DependencyNavigationBinder): nav_model.TypeNavigation {
    let reason = if (count != 1) { "only one replacement may be declared" }
        else if (!nav_model.sharedReplacementTag(tag)) { "expected one unqualified tag with a single API reference" }
        else if (!nav_model.declarationIsDeprecated(owner)) { "the declaration is not deprecated" }
        else { "" }
    if (!reason.isEmpty()) { return nav_model.TypeNavigation("unavailable", "none", reason) }
    if (let Some(failure) <- tag.navigation) { return failure }
    if (tag.referenceState == "ambiguous") {
        return nav_model.TypeNavigation("ambiguous", "none", "ambiguous target; specify its signature")
    }
    if (let Some(id) <- tag.targetSymbolId) { return binder.resolveLocalReference(owner, id) }

    // Normalize only the lookup suffix; the authored selector is part of the replay evidence.
    let opening = tag.subject.indexOf("(").getOrDefault({ => tag.subject.size })
    let target = if (opening == tag.subject.size) { tag.subject }
        else { tag.subject[..opening] + nav_model.normalizeTypeSpelling(tag.subject[opening..]) }
    let decision = binder.resolveReference(owner, target, importScope: false)
    if (decision.state != "resolved") { return decision }
    if (!decision.dependencyInstanceId.isEmpty() &&
        (decision.matchLevel == "exact" || decision.matchLevel == "compatible") &&
        nav_model.replacementMatchesExternalKey(tag.subject, decision.symbolKey)) {
        for (set in binder.documentSets where set.id == decision.documentSetId) {
            if (nav_model.replacementUrlWithinDocumentSet(decision.url, set)) {
                return nav_model.TypeNavigation(decision.state, decision.matchLevel,
                    nav_model.externalReplacementSelection(owner, tag.subject, decision),
                    dependencyInstanceId: decision.dependencyInstanceId, documentSetId: decision.documentSetId,
                    indexIdentity: decision.indexIdentity, symbolKey: decision.symbolKey, url: decision.url,
                    apiIdentity: decision.apiIdentity, language: decision.language)
            }
        }
    }
    nav_model.TypeNavigation("unavailable", "none", "target has no replayable replacement evidence")
}

private func bindReplacementTag(tag: nav_model.DocTag, count: Int64, owner: nav_model.SymbolDoc,
    binder: DependencyNavigationBinder): nav_model.DocTag {
    let navigation = replacementNavigation(tag, count, owner, binder)
    let local = navigation.state == "resolved" && navigation.documentSetId.isEmpty()
    if (navigation.state != "resolved" && binder.diagnostics.size < binder.inputs.warningLimit()) {
        binder.diagnostics.add(nav_model.Diagnostic("warning", "CJDOC3138",
            "@replacement: " + navigation.reason, source: tag.source, symbolId: Some(owner.id)))
    }
    nav_model.DocTag(tag.name, tag.subject, tag.description, source: tag.source,
        referenceState: if (local) { "resolved" }
            else if (navigation.state == "ambiguous") { "ambiguous" } else { "unavailable" },
        targetSymbolId: if (local) { Some(navigation.symbolKey) } else { None }, navigation: Some(navigation))
}

private func boundTagReference(navigation: ?nav_model.TypeNavigation, generic: Bool,
    state: String, target: ?String): (String, ?String) {
    if (generic) { return ("unavailable", None) }
    if (let Some(decision) <- navigation) {
        if (decision.state == "resolved" && decision.matchLevel == "exact" && decision.documentSetId.isEmpty()) {
            return ("resolved", Some(decision.symbolKey))
        }
        if (decision.state == "ambiguous" && decision.reason == AMBIGUOUS_LOCAL_TARGETS) {
            return ("ambiguous", None)
        }
    }
    (state, target)
}

private func bindDependencyComment(comment: nav_model.DocComment, owner: nav_model.SymbolDoc,
    binder: DependencyNavigationBinder): nav_model.DocComment {
    visitCommentMarkdown(comment, { tree, _ => bindDependencyMarkdown(tree, owner, binder) })
    // The same @see subject on one owner has one dependency context, even
    // when both the default tag and its translations project that reference.
    let seeTargets: ?HashMap<String, nav_model.TypeNavigation> = if (comment.localizedTexts.isEmpty()) {
        None
    } else { Some(HashMap<String, nav_model.TypeNavigation>()) }
    let resolveTag = { kind: String, subject: String, preferred: ?String =>
        if (kind == "see" && seeTargets.isSome()) {
            let targets = seeTargets.getOrThrow()
            if (let Some(previous) <- targets.get(subject)) { return previous }
            let decision = binder.resolveReference(owner, subject, preferredLocalId: preferred, see: true)
            targets[subject] = decision
            return decision
        }
        binder.resolveReference(owner, subject, preferredLocalId: preferred, see: kind == "see")
    }
    let tags = ArrayList<nav_model.DocTag>()
    var replacements: Int64 = 0
    for (tag in comment.tags where tag.name == "replacement") { replacements++ }
    for (tag in comment.tags) {
        if (tag.name == "replacement") {
            tags.add(bindReplacementTag(tag, replacements, owner, binder))
            continue
        }
        var navigation: ?nav_model.TypeNavigation = tag.navigation
        let genericReference = (tag.name == "see" || tag.name == "throws") && binder.genericReference(owner, tag.subject)
        if (tag.name == "see" || tag.name == "throws") {
            navigation = Some(resolveTag(tag.name, tag.subject, tag.targetSymbolId))
        }
        let (state, target) = boundTagReference(navigation, genericReference, tag.referenceState, tag.targetSymbolId)
        tags.add(nav_model.DocTag(tag.name, tag.subject, tag.description,
            referenceState: state, targetSymbolId: target,
            directives: tag.directives, exampleMarkdown: tag.exampleMarkdown,
            contentLanguage: tag.contentLanguage, translationState: tag.translationState,
            fieldId: tag.fieldId, descriptionMarkdown: tag.descriptionMarkdown,
            navigation: navigation, entryId: tag.entryId, source: tag.source))
    }
    let localized = ArrayList<nav_model.DocumentationText>()
    for (text in comment.localizedTexts) {
        let genericReference = (text.kind == "see" || text.kind == "throws") && binder.genericReference(owner, text.subject)
        let navigation: ?nav_model.TypeNavigation = if (text.kind == "see" || text.kind == "throws") {
            Some(resolveTag(text.kind, text.subject, text.targetSymbolId))
        } else { text.navigation }
        let (state, target) = boundTagReference(navigation, genericReference, text.referenceState, text.targetSymbolId)
        localized.add(nav_model.DocumentationText(text.fieldId, text.kind, text.subject, text.language,
            text.text, text.markdown, source: text.source, state: text.state,
            referenceState: state, targetSymbolId: target,
            directives: text.directives, navigation: navigation, entryId: text.entryId))
    }
    nav_model.DocComment(comment.rawText, comment.summary, comment.description, comment.markdown,
        tags: tags.toArray(), defaultLanguage: comment.defaultLanguage, localizedTexts: localized.toArray(),
        localizationScope: comment.localizationScope)
}

private func bindDependencySymbol(symbol: nav_model.SymbolDoc,
    binder: DependencyNavigationBinder): nav_model.SymbolDoc {
    let parameters = ArrayList<nav_model.ParameterDoc>()
    let relationships = ArrayList<nav_model.TypeRelationship>()
    for (parameter in symbol.parameters) {
        parameters.add(nav_model.ParameterDoc(parameter.name, binder.bindType(symbol, parameter.typeRef),
            documentation: parameter.documentation, defaultExpression: parameter.defaultExpression))
    }
    for (relationship in symbol.typeRelationships) {
        relationships.add(nav_model.TypeRelationship(relationship.kind, binder.bindType(symbol, relationship.target)))
    }
    nav_model.SymbolDoc(symbol.id, symbol.kind, symbol.name, symbol.qualifiedName, symbol.packageName,
        symbol.moduleId, symbol.visibility, symbol.source, symbol.headerSpelling, symbol.semantic,
        symbol.enumNonExhaustive, ownerId: symbol.ownerId, genericParameters: symbol.genericParameters.toArray(),
        parameters: parameters.toArray(), returnType: match (symbol.returnType) {
            case Some(typeRef) => Some(binder.bindType(symbol, typeRef))
            case None => None
        }, annotations: symbol.annotations.toArray(), typeRelationships: relationships.toArray(),
        symbolRelationships: symbol.symbolRelationships.toArray(), documentation: match (symbol.documentation) {
            case Some(comment) => Some(bindDependencyComment(comment, symbol, binder))
            case None => None
        }, origin: symbol.origin, sourceApiSignature: symbol.sourceApiSignature,
        signatureHighlight: symbol.signatureHighlight)
}

private func bindDependencyPageMarkdown(node: nav_model.MarkdownNode, moduleId: String,
    source: String, binder: DependencyNavigationBinder): Unit {
    if (node.kind == "semantic_link") {
        if (let Some(metadata) <- node.metadata) {
            if (let Some(target) <- metadata.semanticTarget) {
                let decision = binder.resolvePageReference(moduleId, target, "", source, 0,
                    preferredLocalId: metadata.semanticTargetSymbolId)
                metadata.semanticNavigation = Some(decision)
                metadata.semanticState = decision.state
                metadata.semanticExternalUrl = if (decision.state == "resolved") { Some(decision.url) } else { None }
                metadata.semanticTargetSymbolId = if (decision.state == "resolved" && decision.documentSetId.isEmpty() &&
                    decision.matchLevel == "exact") { Some(decision.symbolKey) } else { None }
            }
        }
    }
    for (child in node.children) { bindDependencyPageMarkdown(child, moduleId, source, binder) }
}

private func bindDependencyPage(page: nav_model.DocumentationPage, moduleId: String,
    binder: DependencyNavigationBinder): nav_model.DocumentationPage {
    bindDependencyPageMarkdown(page.markdown, moduleId, page.source, binder)
    let bindings = ArrayList<nav_model.DocumentationPageBinding>()
    for (binding in page.bindings) {
        let navigation: ?nav_model.TypeNavigation = if (binding.state == "unavailable" || binding.state == "conflict") {
            None<nav_model.TypeNavigation>
        } else {
            Some(binder.resolvePageReference(moduleId, binding.target, binding.selector, page.source,
                binding.sourceLine, preferredLocalId: binding.targetSymbolId))
        }
        bindings.add(nav_model.DocumentationPageBinding(binding.target, binding.selector, binding.provenance,
            binding.version, binding.sourceLine, language: binding.language, state: binding.state,
            targetSymbolId: binding.targetSymbolId, navigation: navigation))
    }
    nav_model.DocumentationPage(page.id, page.source, page.route, page.title, page.kind, page.text, page.markdown,
        language: page.language, defaultLanguage: page.defaultLanguage, packageName: page.packageName,
        sections: page.sections.toArray(), targetSymbolIds: page.targetSymbolIds.toArray(), bindings: bindings.toArray())
}

protected func bindDependencyNavigation(documentation: nav_model.DocumentationSet, inputs: DependencyNavigationInputs,
    origins: Array<SourceFileOrigin>, externalResolvers: Array<ExternalDocResolver>,
    pendingLinks: PendingSemanticLinks): nav_model.DocumentationSet {
    let binder = DependencyNavigationBinder(documentation, inputs, origins, externalResolvers)
    let declarations = ArrayList<nav_model.SymbolDoc>()
    for (symbol in documentation.declarations) { declarations.add(bindDependencySymbol(symbol, binder)) }
    let modulesBySymbol = HashMap<String, String>()
    let diagnostics = ArrayList<nav_model.Diagnostic>(documentation.diagnostics.toArray())
    for (symbol in declarations) {
        modulesBySymbol[symbol.id] = symbol.moduleId
        pendingLinks.appendSeeDiagnostics(symbol, binder, diagnostics)
    }
    let roots = HashSet<String>()
    for (module in documentation.modules where module.role == "root") { roots.add(module.id) }
    if (roots.isEmpty() && documentation.modules.size == 1) { roots.add(documentation.modules[0].id) }
    let pages = ArrayList<nav_model.DocumentationPage>()
    for (page in documentation.pages) {
        let contexts = HashSet<String>()
        for (target in page.targetSymbolIds) {
            if (let Some(module) <- modulesBySymbol.get(target)) { contexts.add(module) }
        }
        if (contexts.isEmpty()) { for (root in roots) { contexts.add(root) } }
        var moduleId = ""
        if (contexts.size == 1) { for (context in contexts) { moduleId = context } }
        pages.add(bindDependencyPage(page, moduleId, binder))
    }
    pendingLinks.appendDiagnostics(diagnostics)
    diagnostics.add(all: binder.diagnostics)
    sort(diagnostics, lessThan: { left, right => comparePublicDiagnostic(left, right) < 0 }, stable: true)
    var status = documentation.status
    for (diagnostic in diagnostics where diagnostic.severity == "error") { status = "partial" }
    nav_model.DocumentationSet(documentation.generator, status, documentation.project, documentation.configuration,
        apiCollectionState: Some(documentation.apiCollectionState),
        documentationRevision: documentation.documentationRevision,
        providers: documentation.providers.toArray(), modules: documentation.modules.toArray(),
        packages: documentation.packages.toArray(), files: documentation.files.toArray(), declarations: declarations.toArray(),
        assets: documentation.assets.toArray(), orphanDocComments: documentation.orphanDocComments.toArray(),
        macroInvocations: documentation.macroInvocations.toArray(), unsupportedDeclarations: documentation.unsupportedDeclarations.toArray(),
        unboundSemanticDeclarations: documentation.unboundSemanticDeclarations.toArray(), diagnostics: diagnostics.toArray(),
        languageOptions: documentation.languageOptions, pages: pages.toArray(), readingLanguage: documentation.readingLanguage,
        externalDocumentation: documentation.externalDocumentation.toArray(), dependencies: binder.dependencies,
        documentSets: binder.documentSets.toArray(), metadata: documentation.metadata)
}
