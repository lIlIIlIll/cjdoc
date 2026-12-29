package cjdoc

import cjdoc.examples.compileDocumentationExamples
import cjdoc.semantic.SemanticProvider
import cjdoc.binding.{
    DocumentationSet, evaluateCommentRules, prepareDocumentationMetadata,
    resolveDocumentationReferences, sortDocumentationDeterministically}
import cjdoc.documentation.i18n.{bindLocalizedDocumentationItems, prepareDocumentationLanguages}
import cjdoc.documentation.i18n.coverage.withTranslationDiagnostics
import cjdoc.quality.lintDocumentation
import cjdoc.documentation.loadDocumentationQualityConfig
import cjdoc.model as public_model
import cjdoc.render as public_render
import cjdoc.render.codec.validateBundleModel
import std.collection.*

internal class GeneratedDocumentation {
    public let internalDocumentation: DocumentationSet
    public let publicDocumentation: public_model.DocumentationSet

    init(internalDocumentation: DocumentationSet,
        publicDocumentation: public_model.DocumentationSet) {
        this.internalDocumentation = internalDocumentation
        this.publicDocumentation = publicDocumentation
    }
}

internal func generateDocumentationWithSource(request: GenerationRequest,
    semanticProvider: SemanticProvider): GeneratedDocumentation {
    let documentation = generateDocumentation(request, semanticProvider: semanticProvider)
    GeneratedDocumentation(documentation, finishGeneratedDocumentation(documentation, request))
}

internal func finishGeneratedDocumentation(documentation: DocumentationSet,
    request: GenerationRequest): public_model.DocumentationSet {
    let qualityConfig = measureStage("quality.i18n_lint_examples", { =>
        prepareDocumentationMetadata(documentation)
        prepareDocumentationLanguages(documentation, request.projectRoot, request.i18n)
        let loaded = loadDocumentationQualityConfig(request.projectRoot)
        match (request.lintProfile) {
            case "off" => resolveDocumentationReferences(documentation)
            case "standard" => lintDocumentation(documentation, false,
                qualityConfig: Some(loaded), audience: request.audience)
            case "strict" => lintDocumentation(documentation, true, missingSymbolDocs: true,
                qualityConfig: Some(loaded), audience: request.audience)
            case _ => ()
        }
        bindLocalizedDocumentationItems(documentation)
        // Project comment rules are author policy, not builtin lint: they run only
        // for the standard and strict profiles, and their severity comes from the
        // rule itself rather than [lint].
        match (request.lintProfile) {
            case "standard" | "strict" => evaluateCommentRules(documentation, request.audience)
            case _ => ()
        }
        if (request.checkExamples) {
            compileDocumentationExamples(documentation, request.audience, loaded)
        }
        sortDocumentationDeterministically(documentation)
        loaded
    })
    // Example execution and highlight retries can outlive an edit of cjdoc.toml.
    // Every diagnostic in this generation uses the same quality policy.
    let result = measureStage("projection.public", { =>
        let captured = publicDocumentation(documentation, request, qualityConfig, capturePages: true)
        // Only a directory CLI request owns this graph exclusively. Highlight retries,
        // metadata and cross-module navigation have all finished at this point.
        if (request.directoryBundle) {
            documentation.symbols.clear()
            documentation.diagnostics.clear()
            documentation.sourceFileOrigins.clear()
        }
        let translated = withTranslationDiagnostics(captured, qualityConfig, request.requiredLanguages)
        boundGeneratedDocumentation(translated, request)
    })
    let _ = measureStage("doc_ir.validate", { =>
        if (request.directoryBundle) { validateBundleModel(result) }
        else { public_render.validateDocumentationSet(result, maxDocumentBytes: request.maxDocIrBytes) }
        true
    })
    if (result.schemaVersion != public_model.DOC_IR_SCHEMA_VERSION) {
        throw IllegalStateException("generated Doc IR did not validate as current schema")
    }
    result
}

public class DocumentationEngine {
    public func generate(request: GenerationRequest): public_model.DocumentationSet {
        let semanticProvider: SemanticProvider = if (!request.providerFactories.isEmpty()) {
            FactorySemanticProviderAdapter(request.providerFactories[0])
        } else {
            match (request.chir) {
                case Some(options) => AutoChirSemanticProvider(options)
                case None => defaultSemanticProvider()
            }
        }
        finishGeneratedDocumentation(generateDocumentation(request, semanticProvider: semanticProvider), request)
    }

    public func generateMatrix(requests: Array<GenerationRequest>): Array<public_model.DocumentationSet> {
        let results = ArrayList<public_model.DocumentationSet>()
        for (request in requests) {
            results.add(generate(request))
        }
        results.toArray()
    }
}
