protected package cjdoc.render.codec

import cjdoc.model.*
import std.collection.ArrayList
import std.sort.sort
import yjson.*

/** Decode strict Doc IR with an optional UTF-8 document budget, at most 64 MiB. */
public func decodeDocIr(text: String,
    maxDocumentBytes!: Int64 = DOC_IR_MAX_JSON_DOCUMENT_BYTES): DocumentationSet {
    validateDocIrDocumentLimit(maxDocumentBytes)
    let parsed = JsonNode.parse(text, config: JsonReadOptions(
        duplicateKeyPolicy: JsonDuplicateKeyPolicy.Reject,
        maxDepth: DOC_IR_CODEC_MAX_NESTING_DEPTH,
        maxStringBytes: DOC_IR_MAX_JSON_STRING_BYTES,
        maxBufferedValueBytes: maxDocumentBytes,
        maxInputBytes: maxDocumentBytes))
    validateRawSchemaShape(parsed, RawSchemaBudget())
    validatePortablePathFields(parsed, "$")
    validateDeclarativeSchema(parsed)
    materializeDocIr(parsed, maxDocumentBytes, decodeDiagnostics(parsed.asObject()))
}

// Publication and shard replay detach each declaration before decoding the next.
protected class ShardMaterializer {
    private let budget = RawSchemaBudget()
    private let bundle: Bool

    protected init(bundle!: Bool = false) { this.bundle = bundle }
    private let declarations = ArrayList<SymbolDoc>()

    protected func addDeclaration(node: JsonNode): Unit {
        let path = "$.declarations[${declarations.size}]"
        if (!bundle) { budget.chargeItems(1) }
        validateRawSchemaShape(node, if (bundle) { RawSchemaBudget() } else { budget })
        validatePortablePathFields(node, path)
        declarations.add(decodeSymbol(node, path))
    }

    protected func finish(parsed: JsonNode, diagnostics: Array<Diagnostic>): DocumentationSet {
        validateRawSchemaShape(parsed, budget)
        validatePortablePathFields(parsed, "$")
        if (stringAt(parsed.asObject(), "schemaVersion", "$") != DOC_IR_SCHEMA_VERSION) {
            fail("$.schemaVersion", "expected '${DOC_IR_SCHEMA_VERSION}'")
        }
        // Bucket order is unrelated to declaration order. Sort typed values, not
        // recursively expanded JSON graphs, so each graph dies with addDeclaration.
        if (bundle) {
            sort(declarations, lessThan: { left, right =>
                left.moduleId < right.moduleId || (left.moduleId == right.moduleId &&
                    (left.packageName < right.packageName || (left.packageName == right.packageName && left.id < right.id)))
            })
        }
        return materializeDocIr(parsed, DOC_IR_MAX_JSON_DOCUMENT_BYTES, diagnostics,
            projectedDeclarations: Some(declarations.toArray()), bundle: bundle)
    }
}

private func materializeDocIr(parsed: JsonNode, maxDocumentBytes: Int64,
    diagnostics: Array<Diagnostic>, projectedDeclarations!: ?Array<SymbolDoc> = None,
    bundle!: Bool = false): DocumentationSet {
    let root = strictObject(parsed, "$", ["schemaVersion", "generator", "status", "apiCollectionState",
        "documentationRevision", "project", "configuration", "metadata", "providers", "modules", "packages", "files",
        "declarations", "assets", "orphanDocComments", "macroInvocations", "unsupportedDeclarations",
        "unboundSemanticDeclarations", "diagnostics", "languageOptions", "pages", "readingLanguage",
        "externalDocumentation", "dependencies", "documentSets"])
    let generator = strictObject(required(root, "generator", "$"), "$.generator",
        ["name", "version", "toolchain"])
    let project = strictObject(required(root, "project", "$"), "$.project",
        ["name", "kind", "repository"])
    let configuration = strictObject(required(root, "configuration", "$"), "$.configuration",
        ["audience", "lintProfile", "cfgProfile"])
    let documentation = DocumentationSet(
        GeneratorInfo(stringAt(generator, "name", "$.generator"),
            stringAt(generator, "version", "$.generator"),
            toolchain: stringAt(generator, "toolchain", "$.generator")),
        stringAt(root, "status", "$"),
        ProjectInfo(stringAt(project, "name", "$.project"),
            kind: stringAt(project, "kind", "$.project"),
            repository: nullableRepositoryAt(project, "repository", "$.project")),
        ConfigurationSnapshot(audience: stringAt(configuration, "audience", "$.configuration"),
            lintProfile: stringAt(configuration, "lintProfile", "$.configuration"),
            cfgProfile: stringAt(configuration, "cfgProfile", "$.configuration")),
        providers: decodeProviders(root),
        modules: decodeModules(root),
        packages: decodePackages(root),
        files: decodeFiles(root),
        declarations: projectedDeclarations.getOrDefault({ => decodeDeclarations(root) }),
        assets: decodeAssets(root),
        orphanDocComments: decodeOrphans(root),
        macroInvocations: decodeMacros(root),
        unsupportedDeclarations: decodeUnsupported(root),
        unboundSemanticDeclarations: decodeUnbound(root),
        diagnostics: diagnostics,
        languageOptions: decodeDocumentationLanguageOptions(root.get("languageOptions"), "$.languageOptions"),
        pages: decodeDocumentationPages(root.get("pages")),
        readingLanguage: optionalDocumentationLanguage(root.get("readingLanguage"), "$.readingLanguage"),
        externalDocumentation: decodeExternalDocumentation(root.get("externalDocumentation")),
        dependencies: decodeDependencyInstances(root.get("dependencies")),
        documentSets: decodeDocumentSetIdentities(root.get("documentSets")),
        metadata: decodeDocumentationMetadata(required(root, "metadata", "$"), "$.metadata"),
        apiCollectionState: Some(stringAt(root, "apiCollectionState", "$")),
        documentationRevision: stringAt(root, "documentationRevision", "$"))
    let _ = validatedDocumentationCapacity(documentation, maxDocumentBytes, bundle: bundle)
    documentation
}
