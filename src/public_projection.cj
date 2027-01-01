package cjdoc

import cjdoc.render.codec as render_codec
import cjdoc.render.foundation.renderabilityIndex

import cjdoc.dependency.navigation.{
    DependencyDocumentPolicy, DependencyNavigationInputs, bindDependencyNavigation, resolvePublicSemanticLinks}
import cjdoc.binding.{capturedCommentFields}
import cjdoc.binding.{DocumentationSet, SymbolDoc, ModuleDoc, renderableSymbolIds}
import cjdoc.documentation.assets.LocalAssetCollector
import cjdoc.documentation.markdown.{MarkdownGenerationContext, publicComment}
import cjdoc.source.relativePathFromResolved
import cjdoc.source.model.{SourceFileOrigin, TypeRef}
import cjdoc.source.Diagnostic
import cjdoc.dependency.navigation.{ExternalDocResolver, loadDependencyDocSources}
import cjdoc.documentation.i18n.loadDocumentationLanguages
import cjdoc.documentation.DocumentationQualityConfig
import cjdoc.highlight.{HighlightExternalOptions, MAX_HIGHLIGHT_TOTAL_BYTES, highlightExternalOptions}
import cjdoc.model as public_model
import cjdoc.model.comparePublicDiagnostic
import cjdoc.quality.*
import cjdoc_chir_protocol.CJDOC_PRODUCT_VERSION
import std.collection.*
import std.sort.*


private func indexedSourceOrigins(origins: ArrayList<SourceFileOrigin>): HashMap<String, SourceFileOrigin> {
    let indexed = HashMap<String, SourceFileOrigin>()
    let ambiguous = HashSet<String>()
    for (origin in origins) {
        let key = "${origin.moduleId}\n${origin.logicalPath}"
        if (ambiguous.contains(key)) { continue }
        if (indexed.contains(key)) {
            let _ = indexed.remove(key)
            let _ = ambiguous.add(key)
        } else {
            indexed[key] = origin
        }
    }
    indexed
}

private func expectedLogicalPath(module: ModuleDoc, origin: SourceFileOrigin): ?String {
    let relative = relativePathFromResolved(origin.actualRoot, origin.actualPath)
    match (relative) {
        case None => None
        case Some(path) => if (module.sourcePrefix.isEmpty()) { Some(path) }
            else if (path.isEmpty()) { None }
            else { Some("${module.sourcePrefix}/${path}") }
    }
}

private func invalidSourceRangeFiles(documentation: DocumentationSet,
    sourceMapper: PublicSourceMapper): HashSet<String> {
    let invalid = HashSet<String>()
    for (symbol in documentation.symbols) {
        if (sourceMapper.capturedRange(symbol.moduleId, symbol.source).isNone()) {
            let _ = invalid.add("${symbol.moduleId}\n${symbol.source.path}")
        }
    }
    for (pkg in documentation.packages) {
        for (reExport in pkg.reExports) {
            if (sourceMapper.capturedRange(pkg.moduleId, reExport.source).isNone()) {
                let _ = invalid.add("${pkg.moduleId}\n${reExport.source.path}")
            }
        }
    }
    invalid
}

private func provenanceForPublicFile(origins: HashMap<String, SourceFileOrigin>, invalidFiles: HashSet<String>,
    module: ModuleDoc, path: String): public_model.SourceProvenance {
    let origin = match (origins.get("${module.id}\n${path}")) {
        case Some(value) => value
        case None => return public_model.SourceProvenance.unavailable("capture_unavailable")
    }
    if (expectedLogicalPath(module, origin) != Some(path)) {
        return public_model.SourceProvenance.unavailable("path_escape",
            sourceDigest: match (origin.provenance) {
                case Some(value) => value.sourceDigest
                case None => None
            },
            normalizedDigest: match (origin.provenance) {
                case Some(value) => value.normalizedDigest
                case None => None
            })
    }
    if (invalidFiles.contains("${module.id}\n${path}")) {
        return public_model.SourceProvenance.unavailable("invalid_range",
            sourceDigest: match (origin.provenance) {
                case Some(value) => value.sourceDigest
                case None => None
            },
            normalizedDigest: match (origin.provenance) {
                case Some(value) => value.normalizedDigest
                case None => None
            })
    }
    match (origin.provenance) {
        case Some(value) => value
        case None => public_model.SourceProvenance.unavailable("capture_unavailable")
    }
}

internal class PublicModuleProjection {
    let modules: Array<public_model.ModuleDoc>
    let packages: Array<public_model.PackageDoc>
    let files: Array<public_model.FileDoc>

    init(documentation: DocumentationSet, sourceMapper: PublicSourceMapper) {
        let origins = indexedSourceOrigins(documentation.sourceFileOrigins)
        let invalidFiles = invalidSourceRangeFiles(documentation, sourceMapper)
        let modules = ArrayList<public_model.ModuleDoc>()
        for (module in documentation.modules) {
            modules.add(
                public_model.ModuleDoc(module.id, module.name, module.role, module.sourcePrefix,
                    packageNames: module.packageNames.toArray(), dependencyIds: module.dependencyIds.toArray(),
                    organization: module.organization))
        }
        let internalModulesById = HashMap<String, ModuleDoc>()
        for (module in documentation.modules) { internalModulesById[module.id] = module }
        let packages = ArrayList<public_model.PackageDoc>()
        let files = ArrayList<public_model.FileDoc>()
        for (pkg in documentation.packages) {
            let reExports = ArrayList<public_model.ReExportDoc>()
            for (reExport in pkg.reExports) {
                let bindings = ArrayList<public_model.ReExportBinding>()
                for (binding in reExport.bindings) {
                    bindings.add(public_model.ReExportBinding(binding.exposedName, binding.importedName,
                        targetSymbolIds: binding.targetSymbolIds.toArray()))
                }
                reExports.add(public_model.ReExportDoc(reExport.id, reExport.kind,
                    reExport.targetPackageName, reExport.state, sourceMapper.range(pkg.moduleId, reExport.source),
                    organization: reExport.organization, targetModuleId: reExport.targetModuleId,
                    alias: reExport.alias, bindings: bindings.toArray()))
            }
            packages.add(
                public_model.PackageDoc(pkg.name, pkg.moduleId, sourceFiles: pkg.sourceFiles.toArray(),
                    symbolIds: pkg.symbolIds.toArray(), reExports: reExports.toArray()))
            let module = internalModulesById.get(pkg.moduleId)
            for (path in pkg.sourceFiles) {
                let provenance = match (module) {
                    case Some(value) => provenanceForPublicFile(origins, invalidFiles, value, path)
                    case None => public_model.SourceProvenance.unavailable("capture_unavailable")
                }
                files.add(public_model.FileDoc(path, pkg.moduleId, pkg.name, provenance: provenance))
            }
        }
        this.modules = modules.toArray()
        this.packages = packages.toArray()
        this.files = files.toArray()
    }
}

internal class PublicProviderProjection {
    let statesByModule: HashMap<String, String>
    let providers: Array<public_model.ProviderInfo>
    let incomplete: Bool

    init(documentation: DocumentationSet) {
        let summaries = summarizeFinalSemanticStates(documentation)
        let statesByModule = HashMap<String, String>()
        for (binding in documentation.semanticBindings) {
            let summary = match (summaries.get(binding.moduleId)) {
                case Some(value) => value
                case None => FinalSemanticStateSummary()
            }
            statesByModule[binding.moduleId] = aggregateProviderState(binding, summary)
        }
        let providers = ArrayList<public_model.ProviderInfo>()
        var incomplete = false
        for (binding in documentation.semanticBindings) {
            let capabilities = binding.capabilities
            let summary = match (summaries.get(binding.moduleId)) {
                case Some(value) => value
                case None => FinalSemanticStateSummary()
            }
            let providerState = match (statesByModule.get(binding.moduleId)) {
                case Some(value) => value
                case None => "unavailable"
            }
            if (!capabilities.sourceBinding || binding.missing > 0 || binding.ambiguous > 0 ||
                binding.contractViolations > 0 || binding.extraneous > 0 || summary.unavailable > 0 ||
                summary.ambiguous > 0) {
                incomplete = true
            }
            providers.add(
                public_model.ProviderInfo(binding.provider, binding.providerVersion, binding.moduleId, providerState,
                    public_model.SemanticCapabilities(capabilities.sourceBinding, capabilities.ownership,
                        capabilities.visibility, capabilities.canonicalTypes, capabilities.canonicalSignatures,
                        relationships: capabilities.symbolRelationships, annotations: capabilities.annotations)))
        }
        this.statesByModule = statesByModule
        this.providers = providers.toArray()
        this.incomplete = incomplete
    }
}

private func publicType(value: TypeRef, provider: String, providerState: String): public_model.TypeRef {
    // A failed module transaction retains spellings, but not provider facts.
    let state = if (providerState == "unavailable") { "unavailable" } else { value.state }
    let canonical: ?String = if (providerState == "unavailable") { None } else { value.canonical }
    let semanticProvider: ?String = if (state == "unavailable") { None } else { Some(provider) }
    let arguments = ArrayList<public_model.TypeRef>()
    for (argument in value.arguments) {
        arguments.add(publicType(argument, provider, providerState))
    }
    public_model.TypeRef(value.kind, value.display,
        public_model.SemanticType(state, canonical: canonical, provider: semanticProvider),
        nullable: value.nullable, arguments: arguments.toArray())
}

internal func publicSymbol(value: SymbolDoc, sourceMapper: PublicSourceMapper,
    providerStatesByModule: HashMap<String, String>, assetCollector: LocalAssetCollector,
    markdownContext: MarkdownGenerationContext, renderableIds: HashSet<String>): public_model.SymbolDoc {
    let providerState = match (providerStatesByModule.get(value.moduleId)) {
        case Some(state) => state
        case None => "unavailable"
    }
    let signatureTokens = value.sourceApiSignatureTokens.toArray()
    let declarationSource = sourceMapper.range(value.moduleId, value.source)
    let parameters = ArrayList<public_model.ParameterDoc>()
    let annotations = ArrayList<public_model.AnnotationDoc>()
    let typeRelationships = ArrayList<public_model.TypeRelationship>()
    let symbolRelationships = ArrayList<public_model.SymbolRelationship>()
    for (parameter in value.parameters) {
        parameters.add(
            public_model.ParameterDoc(parameter.name,
                publicType(parameter.typeRef, value.semanticProvider, providerState),
                documentation: parameter.documentation, defaultExpression: parameter.defaultExpression))
    }
    for (relationship in value.relationships) {
        typeRelationships.add(
            public_model.TypeRelationship(relationship.kind,
                publicType(relationship.target, value.semanticProvider, providerState)))
    }
    for (relationship in value.symbolRelationships) {
        symbolRelationships.add(
            public_model.SymbolRelationship(relationship.kind, relationship.targetDisplay, relationship.state,
                targetSymbolId: relationship.targetSymbolId))
    }
    for (annotation in value.annotations) {
        annotations.add(
            public_model.AnnotationDoc(annotation.spelling, provenance: annotation.provenance,
                provider: annotation.provider))
    }
    public_model.SymbolDoc(value.id, value.kind, value.name, value.qualifiedName, value.packageName,
        value.moduleId, value.visibility, declarationSource, value.sourceSignature,
        public_model.SemanticInfo(value.semanticState, value.semanticProvider,
            canonicalSignature: value.canonicalSignature), value.enumNonExhaustive, ownerId: value.ownerId,
        genericParameters: value.genericParameters.toArray(), parameters: parameters.toArray(),
        returnType: match (value.returnType) {
            case Some(returnType) => Some(publicType(returnType, value.semanticProvider, providerState))
            case None => None
        }, annotations: annotations.toArray(), typeRelationships: typeRelationships.toArray(),
        symbolRelationships: symbolRelationships.toArray(), documentation: match (value.documentation) {
            case Some(comment) => Some(
                publicComment(comment, assetCollector, value.source.path,
                    declarationSource, value.id, markdownContext, renderableIds,
                    { location => sourceMapper.capturedRange(value.moduleId, location) }))
            case None => None
        },
        origin: public_model.DeclarationOrigin(kind: value.origin.kind,
            macroSymbolId: value.origin.macroSymbolId),
        signatureHighlight: markdownContext.highlight(value.sourceSignature, "cangjie",
            witness: signatureTokens, jsonDepth: 3, scope: "signature"),
        sourceApiSignature: if (value.sourceApiSignatureTokens.isEmpty()) {
            public_model.SourceApiSignature("unavailable")
        } else {
            public_model.SourceApiSignature("available", tokens: signatureTokens)
        })
}

internal class PublicDeclarationProjection {
    let declarations: Array<public_model.SymbolDoc>
    let assetCollector: LocalAssetCollector
    let markdownContext: MarkdownGenerationContext
    let hiddenContext: MarkdownGenerationContext
    let renderableIds: HashSet<String>

    init(documentation: DocumentationSet, sourceMapper: PublicSourceMapper,
        providerStatesByModule: HashMap<String, String>, audience: String, highlightMode!: String = "auto",
        highlightLanguages!: ?HighlightConfig = None,
        highlightBytes!: Int64 = MAX_HIGHLIGHT_TOTAL_BYTES, externalOptions!: ?HighlightExternalOptions = None,
        packageShards!: Bool = false, codecFallbackReason!: String = "") {
        let declarations = ArrayList<public_model.SymbolDoc>(documentation.symbols.size)
        let assetCollector = LocalAssetCollector(documentation.sourceFileOrigins)
        let markdownContext = MarkdownGenerationContext(highlightMode: highlightMode,
            allowLanguage: highlightLanguages.map({ config => { language: String => config.allowsLanguage(language) } }),
            onError: highlightLanguages.map({ config => config.onError }).getOrDefault({ => "warn" }),
            highlightBytes: highlightBytes,
            externalOptions: externalOptions,
            codecFallbackReason: codecFallbackReason)
        let renderableIds = renderableSymbolIds(documentation, audience)
        let hiddenContext = MarkdownGenerationContext(highlightMode: "off")
        var previousModule = ""
        var previousPackage = ""
        for (symbol in documentation.symbols) {
            if (packageShards && (symbol.moduleId != previousModule || symbol.packageName != previousPackage)) {
                markdownContext.beginPackage()
                hiddenContext.beginPackage()
                previousModule = symbol.moduleId
                previousPackage = symbol.packageName
            }
            declarations.add(publicSymbol(symbol, sourceMapper, providerStatesByModule,
                assetCollector, if (renderableIds.contains(symbol.id)) { markdownContext } else { hiddenContext }, renderableIds))
        }
        this.declarations = declarations.toArray()
        this.assetCollector = assetCollector
        this.markdownContext = markdownContext
        this.hiddenContext = hiddenContext
        this.renderableIds = renderableIds
    }
}

internal class PublicSourceProjection {
    let unsupported: Array<public_model.UnsupportedDeclaration>
    let orphanDocComments: Array<public_model.OrphanDocComment>
    let macroInvocations: Array<public_model.MacroInvocation>

    init(documentation: DocumentationSet, sourceMapper: PublicSourceMapper) {
        let unsupported = ArrayList<public_model.UnsupportedDeclaration>()
        let orphanDocComments = ArrayList<public_model.OrphanDocComment>()
        for (comment in documentation.orphanDocComments) {
            orphanDocComments.add(
                public_model.OrphanDocComment(comment.rawText, sourceMapper.range(comment.source)))
        }
        let macroInvocations = ArrayList<public_model.MacroInvocation>()
        for (invocation in documentation.macroInvocations) {
            macroInvocations.add(
                public_model.MacroInvocation(invocation.name, sourceMapper.range(invocation.source)))
        }
        for (item in documentation.unsupportedDeclarations) {
            unsupported.add(
                public_model.UnsupportedDeclaration(item.kind, item.name, item.reason,
                    sourceMapper.range(item.source)))
        }
        this.unsupported = unsupported.toArray()
        this.orphanDocComments = orphanDocComments.toArray()
        this.macroInvocations = macroInvocations.toArray()
    }
}

// Called once after source/provider binding, before i18n, lint or display work.
internal func capturedApiCollectionState(documentation: DocumentationSet): String {
    if (!documentation.orphanDocComments.isEmpty() || !documentation.macroInvocations.isEmpty() ||
        !documentation.unsupportedDeclarations.isEmpty()) { return "partial" }
    for (diagnostic in documentation.diagnostics) {
        if (diagnostic.severity == "error" || remapDiagnosticCode(diagnostic.code).startsWith("CJDOC1")) {
            return "partial"
        }
    }
    for (binding in documentation.semanticBindings) {
        if (!binding.capabilities.sourceBinding || binding.missing > 0 || binding.ambiguous > 0 ||
            binding.contractViolations > 0 || binding.extraneous > 0) { return "partial" }
    }
    for (symbol in documentation.symbols) {
        if (symbol.semanticState == "unavailable" || symbol.semanticState == "ambiguous") { return "partial" }
    }
    "resolved"
}

private func publicDiagnosticSourceRange(documentation: DocumentationSet,
    sourceMapper: PublicSourceMapper, diagnostic: Diagnostic, publicCode: String):
    ?public_model.SourceRange {
    let location = match (diagnostic.source) {
        case Some(value) => value
        case None => return None
    }
    if (["CJDOC3115", "CJDOC3116", "CJDOC3117", "CJDOC3118",
        "CJDOC3140", "CJDOC3141", "CJDOC3142"].contains(publicCode)) {
        let moduleIds = HashSet<String>()
        for (origin in documentation.sourceFileOrigins) {
            if (origin.logicalPath == location.path) { let _ = moduleIds.add(origin.moduleId) }
        }
        if (moduleIds.size != 1) { return None }
        for (moduleId in moduleIds) {
            return sourceMapper.capturedRange(moduleId, location)
        }
        return None
    }
    Some(sourceMapper.range(location))
}

internal class PublicDiagnosticProjection {
    let diagnostics: Array<public_model.Diagnostic>
    let hasError: Bool
    let incompleteSource: Bool

    init(documentation: DocumentationSet, sourceMapper: PublicSourceMapper,
        assetCollector: LocalAssetCollector, markdownContext: MarkdownGenerationContext,
        hiddenContext: MarkdownGenerationContext,
        declarations: Array<public_model.SymbolDoc>, renderableIds: HashSet<String>,
        qualityConfig: ?DocumentationQualityConfig) {
        let diagnostics = ArrayList<public_model.Diagnostic>()
        var hasError = false
        var incompleteSource = !documentation.orphanDocComments.isEmpty() ||
            !documentation.macroInvocations.isEmpty() || !documentation.unsupportedDeclarations.isEmpty()
        for (diagnostic in documentation.diagnostics) {
            let publicCode = remapDiagnosticCode(diagnostic.code)
            if (diagnostic.severity == "error") {
                hasError = true
            }
            if (publicCode.startsWith("CJDOC1")) {
                incompleteSource = true
            }
            diagnostics.add(
                public_model.Diagnostic(diagnostic.severity, publicCode, diagnostic.message,
                    source: publicDiagnosticSourceRange(documentation, sourceMapper, diagnostic,
                        publicCode), symbolId: diagnostic.symbolId))
        }
        if (assetCollector.incomplete) {
            incompleteSource = true
        }
        diagnostics.add(all: assetCollector.diagnostics())
        if (markdownContext.incomplete || hiddenContext.incomplete) {
            incompleteSource = true
        }
        for (diagnostic in markdownContext.diagnostics()) {
            // Any error diagnostic here must make the document partial; a complete
            // status with an error-bearing diagnostic is an invalid domain state.
            if (diagnostic.severity == "error") { hasError = true }
            diagnostics.add(diagnostic)
        }
        for (diagnostic in hiddenContext.diagnostics()) {
            if (diagnostic.severity == "error") { hasError = true }
            diagnostics.add(diagnostic)
        }
        if (qualityConfig.isSome()) {
            for (symbol in declarations) {
                if (!renderableIds.contains(symbol.id)) { continue }
                diagnostics.add(all: configuredQualityDiagnostics(symbol, documentation.projectName,
                    qualityConfig))
            }
        }
        sort(diagnostics, lessThan: {
            left, right => comparePublicDiagnostic(left, right) < 0
        }, stable: true)
        this.diagnostics = diagnostics.toArray()
        this.hasError = hasError
        this.incompleteSource = incompleteSource
    }
}

internal func loadRequestedDependencyDocSources(request: GenerationRequest): Array<ExternalDocResolver> {
    let pins = request.documentInventoryPins
    loadDependencyDocSources(request.projectRoot, request.documentSources, pins.size, { index =>
        let pin = pins[index]
        (pin.path, pin.sha256)
    })
}

private func projectionBudgetFailure(documentation: public_model.DocumentationSet,
    request: GenerationRequest): ?String {
    if (let Some(failure) <- render_codec.docIrEncodingBudgetFailure(documentation,
        request.maxDocIrBytes, bundle: request.directoryBundle)) {
        return Some(failure)
    }
    if (request.requiresFlatHtmlSnapshot) {
        // The renderer checks each selected locale after projection; this check only owns bundle shard limits.
        return None
    }
    None
}

internal func publicDocumentation(documentation: DocumentationSet,
    request: GenerationRequest, qualityConfig: DocumentationQualityConfig,
    highlightBytes!: Int64 = MAX_HIGHLIGHT_TOTAL_BYTES,
    capturePages!: Bool = false, externalResolvers!: ?Array<ExternalDocResolver> = None): public_model.DocumentationSet {
    let inventorySnapshot = externalResolvers.getOrDefault({ => loadRequestedDependencyDocSources(request) })
    let externalOptions = highlightExternalOptions(request.highlightAdapter, request.highlightNode)
    try {
        projectPublicDocumentation(documentation, request, qualityConfig, highlightBytes,
            capturePages, externalOptions, inventorySnapshot)
    } finally {
        if (let Some(options) <- externalOptions) { options.close() }
    }
}

private func projectPublicDocumentation(documentation: DocumentationSet, request: GenerationRequest,
    qualityConfig: DocumentationQualityConfig, highlightBytes: Int64, capturePages: Bool,
    externalOptions: ?HighlightExternalOptions,
    inventorySnapshot: Array<ExternalDocResolver>,
    retainedHighlightFailures!: Array<public_model.Diagnostic> = [],
    codecFallbackReason!: String = ""): public_model.DocumentationSet {
    let sourceMapper = PublicSourceMapper(origins: documentation.sourceFileOrigins.toArray())
    let moduleProjection = PublicModuleProjection(documentation, sourceMapper)
    let providerProjection = PublicProviderProjection(documentation)
    // The project's own `[highlight]` policy decides whether any display data is
    // produced at all, so an unavailable or invalid configuration never silently
    // degrades into "highlight everything".
    let highlightConfig = request.highlight.getOrDefault({ => loadHighlightConfig(request.projectRoot) })
    let canDropHighlights = highlightBytes > 0 && highlightConfig.mode != "off"
    let declarationProjection = PublicDeclarationProjection(documentation, sourceMapper,
        providerProjection.statesByModule, request.audience, highlightBytes: highlightBytes,
        highlightMode: if (highlightConfig.mode == "off") { "off" } else { "auto" },
        highlightLanguages: highlightConfig,
        externalOptions: externalOptions, packageShards: request.directoryBundle,
        codecFallbackReason: codecFallbackReason)
    let renderableDeclarations = ArrayList<public_model.SymbolDoc>()
    for (declaration in declarationProjection.declarations) {
        if (declarationProjection.renderableIds.contains(declaration.id)) {
            renderableDeclarations.add(declaration)
        }
    }
    let capturedMetadata = public_model.documentationMetadataForDeclarations(
        documentation.metadata, renderableDeclarations.toArray())
    // Field capture follows the same audience policy as decoding and rendering,
    // including public members of extensions on visible targets.
    let capturedFields: Array<public_model.DocumentationFieldDefinition> =
        if (documentation.commentSpecs.isEmpty()) {
            []
        } else {
            let index = HashMap<String, public_model.SymbolDoc>()
            for (declaration in declarationProjection.declarations) { index[declaration.id] = declaration }
            capturedCommentFields(documentation,
                renderabilityIndex(declarationProjection.declarations, index, request.audience))
        }
    declarationProjection.markdownContext.retainHighlightFailures(retainedHighlightFailures)
    // Profile off still resolves links, but neither pass may emit lint findings.
    let lintConfig = if (request.lintProfile == "off") { None<DocumentationQualityConfig> }
        else { Some(qualityConfig) }
    let hasCatalog = !request.documentSources.isEmpty() || request.buildContext.isSome()
    let pendingLinks = resolvePublicSemanticLinks(declarationProjection.declarations, request.audience,
        lintConfig, inventorySnapshot, deferExternal: hasCatalog)
    let sourceProjection = PublicSourceProjection(documentation, sourceMapper)
    let diagnosticProjection = PublicDiagnosticProjection(documentation, sourceMapper,
        declarationProjection.assetCollector, declarationProjection.markdownContext, declarationProjection.hiddenContext,
        declarationProjection.declarations, declarationProjection.renderableIds, lintConfig)
    let status = if (diagnosticProjection.hasError || diagnosticProjection.incompleteSource ||
        providerProjection.incomplete) {
        "partial"
    } else {
        "complete"
    }
    let candidate = public_model.DocumentationSet(public_model.GeneratorInfo("cjdoc", CJDOC_PRODUCT_VERSION), status,
        public_model.ProjectInfo(documentation.projectName, repository: request.repository),
        public_model.ConfigurationSnapshot(audience: request.audience, lintProfile: request.lintProfile,
            cfgProfile: if (request.cfgValues.isEmpty()) { "default" } else { "custom" }),
        providers: providerProjection.providers, modules: moduleProjection.modules,
        packages: moduleProjection.packages, files: moduleProjection.files,
        declarations: declarationProjection.declarations, assets: declarationProjection.assetCollector.assets(),
        orphanDocComments: sourceProjection.orphanDocComments,
        macroInvocations: sourceProjection.macroInvocations, unsupportedDeclarations: sourceProjection.unsupported,
        diagnostics: diagnosticProjection.diagnostics, apiCollectionState: Some(documentation.apiCollectionState),
        documentationRevision: request.documentationRevision,
        languageOptions: if (request.i18n.isSome()) { request.i18n }
            else { loadDocumentationLanguages(request.projectRoot) },
        metadata: public_model.DocumentationMetadata(
            groups: capturedMetadata.groups.toArray(), tags: capturedMetadata.tags.toArray(),
            fields: capturedFields))
    // A fixed highlight allowance cannot assume the rest of the bundle is small.
    // Preserve all declarations/text without optional highlighting before the
    // existing fallback, if the stricter whole-document codec boundary is hit.
    if (canDropHighlights) {
        if (let Some(failure) <- projectionBudgetFailure(candidate, request)) {
            return projectPublicDocumentation(documentation, request, qualityConfig, 0, capturePages,
                externalOptions, inventorySnapshot,
                retainedHighlightFailures: declarationProjection.markdownContext.highlightDiagnostics(),
                codecFallbackReason: failure)
        }
    }
    let result = if (capturePages) {
        captureDocumentationPages(candidate, request, assetCollector: Some(declarationProjection.assetCollector),
            sharedContext: Some(declarationProjection.markdownContext), externalResolvers: Some(inventorySnapshot))
    } else { candidate }
    // Only AST-admitted captured markers can establish a guide's dependency
    // context. Include navigation decisions in the final whole-document budget.
    let linkPolicy = DependencyDocumentPolicy(request.audience, linkLanguage: request.linkLanguage,
        linkLanguageFallback: request.linkLanguageFallback, linkCompatible: request.linkCompatible)
    let reportLinks = lintConfig.isSome() && hasCatalog
    let linkDefault = if (request.lintProfile == "strict") { "error" } else { "warning" }
    let linkInputs = DependencyNavigationInputs(dependencyIdentityInputs(request), linkPolicy,
        if (reportLinks) { qualityConfig.severity("unresolved-type-link", fallback: linkDefault) } else { "off" },
        if (reportLinks) { qualityConfig.severity("ambiguous-link", fallback: linkDefault) } else { "off" },
        request.standardLibraryDocsVersion, request.standardLibraryDocsBaseUrl)
    let bound = bindDependencyNavigation(result, linkInputs, documentation.sourceFileOrigins.toArray(),
        inventorySnapshot, pendingLinks)
    if (!canDropHighlights) {
        if (let Some(failure) <- projectionBudgetFailure(bound, request)) {
            return boundGeneratedDocumentation(bound, request, force: true, reason: Some(failure))
        }
        return bound
    }
    match (projectionBudgetFailure(bound, request)) {
        case None => bound
        case Some(failure) =>
            // Drop optional display metadata once before the bounded hard fallback;
            // retry with the same inventory snapshot and external highlighting lease.
            projectPublicDocumentation(documentation, request, qualityConfig, 0, capturePages,
                externalOptions, inventorySnapshot,
                retainedHighlightFailures: declarationProjection.markdownContext.highlightDiagnostics(),
                codecFallbackReason: failure)
    }
}
