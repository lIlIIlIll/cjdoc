protected package cjdoc.render.codec

import cjdoc.model.*
import std.collection.*

private let HEX_DIGITS: Array<Rune> = [r'0', r'1', r'2', r'3', r'4', r'5', r'6', r'7',
    r'8', r'9', r'a', r'b', r'c', r'd', r'e', r'f']

private func appendHex4(builder: StringBuilder, value: UInt32): Unit {
    builder.append(HEX_DIGITS[Int64((value >> 12) & 0xFu32)])
    builder.append(HEX_DIGITS[Int64((value >> 8) & 0xFu32)])
    builder.append(HEX_DIGITS[Int64((value >> 4) & 0xFu32)])
    builder.append(HEX_DIGITS[Int64(value & 0xFu32)])
}

public func escapeJsonString(value: String): String {
    let builder = StringBuilder()
    builder.append('"')
    for (rune in value.runes()) {
        match (rune) {
            case '"' => builder.append("\\\"")
            case '\\' => builder.append("\\\\")
            case '\u{0008}' => builder.append("\\b")
            case '\u{000c}' => builder.append("\\f")
            case '\n' => builder.append("\\n")
            case '\r' => builder.append("\\r")
            case '\t' => builder.append("\\t")
            case _ =>
                let code = UInt32(rune)
                if (code < 0x20u32) {
                    builder.append("\\u")
                    appendHex4(builder, code)
                } else {
                    builder.append(rune)
                }
        }
    }
    builder.append('"')
    builder.toString()
}

protected func nullableString(value: ?String): String {
    match (value) { case Some(text) => escapeJsonString(text) case None => "null" }
}

private func nullableBool(value: ?Bool): String {
    match (value) { case Some(item) => item.toString() case None => "null" }
}

protected func nullableRepository(value: ?RepositoryInfo): String {
    match (value) {
        case None => "null"
        case Some(repository) => "{\"url\":${escapeJsonString(repository.url)}," +
            "\"revision\":${escapeJsonString(repository.revision)},\"provider\":\"${repository.provider}\"}"
    }
}

internal func appendStrings(out: StringBuilder, values: ReadOnlyList<String>): Unit {
    out.append("[")
    var first = true
    for (value in values) {
        if (!first) { out.append(",") }
        first = false
        out.append(escapeJsonString(value))
    }
    out.append("]")
}

private func appendPosition(out: StringBuilder, value: SourcePosition): Unit {
    out.append("{\"line\":${value.line},\"column\":${value.column},\"byteOffset\":${value.byteOffset}}")
}

protected func appendRange(out: StringBuilder, value: SourceRange): Unit {
    out.append("{\"path\":${escapeJsonString(value.path)},\"start\":")
    appendPosition(out, value.start)
    out.append(",\"end\":")
    appendPosition(out, value.end)
    out.append("}")
}

internal func appendFlatRange(out: StringBuilder, range: SourceRange): Unit {
    out.append("\"path\":${escapeJsonString(range.path)},")
    out.append("\"startLine\":${range.start.line},\"startColumn\":${range.start.column},\"startByte\":${range.start.byteOffset},")
    out.append("\"endLine\":${range.end.line},\"endColumn\":${range.end.column},\"endByte\":${range.end.byteOffset}")
}

private func appendSourceApiSignature(out: StringBuilder, value: SourceApiSignature): Unit {
    out.append("{\"state\":${escapeJsonString(value.state)},\"tokens\":")
    appendStrings(out, value.tokens)
    out.append("}")
}

private func appendCapabilities(out: StringBuilder, value: SemanticCapabilities): Unit {
    out.append("{\"sourceBinding\":${value.sourceBinding},\"ownership\":${value.ownership},")
    out.append("\"visibility\":${value.visibility},\"canonicalTypes\":${value.canonicalTypes},")
    out.append("\"canonicalSignatures\":${value.canonicalSignatures},\"relationships\":${value.relationships},")
    out.append("\"annotations\":${value.annotations}}")
}


private func appendTypeRef(out: StringBuilder, value: TypeRef): Unit {
    out.append("{\"kind\":${escapeJsonString(value.kind)},\"spelling\":${escapeJsonString(value.spelling)},")
    out.append("\"nullable\":${value.nullable},\"arguments\":[")
    var first = true
    for (argument in value.arguments) {
        if (!first) { out.append(",") }
        first = false
        appendTypeRef(out, argument)
    }
    out.append("],\"semanticState\":${escapeJsonString(value.semantic.state)},")
    out.append("\"semanticCanonical\":${nullableString(value.semantic.canonical)},")
    out.append("\"semanticProvider\":${nullableString(value.semantic.provider)}")
    out.append(",\"navigation\":")
    appendTypeNavigation(out, value.navigation)
    out.append("}")
}

private func appendTag(out: StringBuilder, value: DocTag, includeHighlights!: Bool = true): Unit {
    out.append("{\"name\":${escapeJsonString(value.name)},\"subject\":${escapeJsonString(value.subject)},")
    out.append("\"description\":${escapeJsonString(value.description)},")
    out.append("\"referenceState\":${escapeJsonString(value.referenceState)},")
    out.append("\"targetSymbolId\":${nullableString(value.targetSymbolId)}")
    // Directives are an additive optional property: absent means none, which keeps
    // every pre-existing document byte-identical on the wire.
    if (!value.directives.isEmpty()) {
        out.append(",\"directives\":${escapeJsonString(value.directives)}")
    }
    if (let Some(markdown) <- value.exampleMarkdown) {
        out.append(",\"exampleMarkdown\":")
        appendMarkdown(out, markdown, includeHighlights: includeHighlights)
    }
    if (value.contentLanguage.isSome() || !value.translationState.isEmpty()) {
        out.append(",\"contentLanguage\":${nullableString(value.contentLanguage)}")
    }
    if (!value.translationState.isEmpty()) {
        out.append(",\"translationState\":${escapeJsonString(value.translationState)}")
    }
    if (!value.fieldId.isEmpty() || !value.translationState.isEmpty()) {
        out.append(",\"fieldId\":${escapeJsonString(value.fieldId)}")
    }
    if (let Some(markdown) <- value.descriptionMarkdown) {
        out.append(",\"descriptionMarkdown\":")
        appendMarkdown(out, markdown, includeHighlights: includeHighlights)
    }
    out.append(",\"navigation\":"); appendTypeNavigation(out, value.navigation)
    out.append(",\"entryId\":${nullableString(value.entryId)},\"source\":")
    match (value.source) { case Some(range) => appendRange(out, range); case None => out.append("null") }
    out.append("}")
}

private func appendMarkdownMetadata(out: StringBuilder, value: MarkdownNodeMetadata,
    includeHighlights!: Bool = true): Unit {
    match (value.kind) {
        case "admonition" => out.append("{\"level\":${escapeJsonString(value.admonitionLevel.getOrThrow())}}")
        case "heading" => out.append("{\"level\":${value.headingLevel.getOrThrow()}}")
        case "list" =>
            out.append("{\"listKind\":${escapeJsonString(value.listKind.getOrThrow())},")
            out.append("\"start\":${value.listStart.getOrThrow()},")
            out.append("\"delimiter\":${escapeJsonString(value.listDelimiter.getOrThrow())},")
            out.append("\"tight\":${value.listTight.getOrThrow()}}")
        case "list_item" =>
            out.append("{\"taskState\":${escapeJsonString(value.taskState.getOrThrow())}}")
        case "code_block" =>
            out.append("{\"codeKind\":${escapeJsonString(value.codeKind.getOrThrow())},")
            out.append("\"fenceCharacter\":${nullableString(value.fenceCharacter)},")
            out.append("\"fenceLength\":${value.fenceLength.getOrThrow()},")
            out.append("\"infoRaw\":${escapeJsonString(value.infoRaw.getOrThrow())},")
            out.append("\"language\":${escapeJsonString(value.language.getOrThrow())},")
            out.append("\"attributesRaw\":${escapeJsonString(value.attributesRaw.getOrThrow())}")
            if (includeHighlights) {
                if (let Some(highlight) <- value.codeHighlight) {
                    out.append(",\"codeHighlight\":")
                    appendCodeHighlight(out, highlight)
                }
            }
            out.append("}")
        case "table" =>
            out.append("{\"alignments\":")
            appendStrings(out, value.tableAlignments)
            out.append("}")
        case "table_row" => out.append("{\"header\":${value.tableHeader.getOrThrow()}}")
        case "table_cell" =>
            out.append("{\"alignment\":${escapeJsonString(value.tableAlignment.getOrThrow())}}")
        case "semantic_link" =>
            out.append("{\"target\":${escapeJsonString(value.semanticTarget.getOrThrow())},")
            out.append("\"state\":${escapeJsonString(value.semanticState.getOrThrow())},")
            out.append("\"targetSymbolId\":${nullableString(value.semanticTargetSymbolId)},")
            out.append("\"externalUrl\":${nullableString(value.semanticExternalUrl)},\"semanticNavigation\":")
            appendTypeNavigation(out, value.semanticNavigation); out.append("}")
        case _ => throw IllegalArgumentException("invalid Markdown metadata kind '${value.kind}'")
    }
}

internal func appendMarkdown(out: StringBuilder, value: MarkdownNode, includeHighlights!: Bool = true): Unit {
    out.append("{\"kind\":${escapeJsonString(value.kind)},\"literal\":${escapeJsonString(value.literal)},\"source\":")
    match (value.source) { case Some(range) => appendRange(out, range) case None => out.append("null") }
    out.append(",\"metadata\":")
    match (value.metadata) {
        case Some(metadata) => appendMarkdownMetadata(out, metadata, includeHighlights: includeHighlights)
        case None => out.append("null")
    }
    out.append(",\"children\":[")
    var first = true
    for (child in value.children) {
        if (!first) { out.append(",") }
        first = false
        appendMarkdown(out, child, includeHighlights: includeHighlights)
    }
    out.append("]}")
}

protected func appendExpandedComment(out: StringBuilder, value: DocComment,
    includeHighlights!: Bool = true): Unit {
    out.append("{\"rawText\":${escapeJsonString(value.rawText)},\"summary\":${escapeJsonString(value.summary)},")
    out.append("\"description\":${escapeJsonString(value.description)},\"markdown\":")
    appendMarkdown(out, value.markdown, includeHighlights: includeHighlights)
    out.append(",\"tags\":[")
    var first = true
    for (tag in value.tags) {
        if (!first) { out.append(",") }
        first = false
        appendTag(out, tag, includeHighlights: includeHighlights)
    }
    out.append("]")
    out.append(",\"localizationScope\":${escapeJsonString(value.localizationScope)}")
    if (value.defaultLanguage.isSome() || !value.localizedTexts.isEmpty()) {
        out.append(",\"defaultLanguage\":${nullableString(value.defaultLanguage)},\"localizedTexts\":")
        appendDocumentationTexts(out, value.localizedTexts, includeHighlights: includeHighlights)
    }
    out.append("}")
}

private func appendParameter(out: StringBuilder, value: ParameterDoc): Unit {
    out.append("{\"name\":${escapeJsonString(value.name)},\"type\":")
    appendTypeRef(out, value.typeRef)
    out.append(",\"documentation\":${nullableString(value.documentation)},")
    out.append("\"defaultExpression\":${nullableString(value.defaultExpression)}}")
}

private func appendOrigin(out: StringBuilder, value: DeclarationOrigin): Unit {
    out.append("{\"kind\":${escapeJsonString(value.kind)},\"macroSymbolId\":${nullableString(value.macroSymbolId)}}")
}

private func appendAnnotation(out: StringBuilder, value: AnnotationDoc): Unit {
    out.append("{\"spelling\":${escapeJsonString(value.spelling)},")
    out.append("\"provenance\":${escapeJsonString(value.provenance)},")
    out.append("\"provider\":${nullableString(value.provider)}}")
}

private func appendTypeRelationship(out: StringBuilder, value: TypeRelationship): Unit {
    out.append("{\"kind\":${escapeJsonString(value.kind)},\"target\":")
    appendTypeRef(out, value.target)
    out.append("}")
}

private func appendSymbolRelationship(out: StringBuilder, value: SymbolRelationship): Unit {
    out.append("{\"kind\":${escapeJsonString(value.kind)},")
    out.append("\"targetDisplay\":${escapeJsonString(value.targetDisplay)},")
    out.append("\"state\":${escapeJsonString(value.state)},")
    out.append("\"targetSymbolId\":${nullableString(value.targetSymbolId)}}")
}

protected func appendSymbol(out: StringBuilder, value: SymbolDoc, expanded!: Bool = false,
    includeHighlights!: Bool = true): Unit {
    out.append("{\"id\":${escapeJsonString(value.id)},\"kind\":${escapeJsonString(value.kind)},")
    out.append("\"name\":${escapeJsonString(value.name)},\"qualifiedName\":${escapeJsonString(value.qualifiedName)},")
    out.append("\"packageName\":${escapeJsonString(value.packageName)},")
    out.append("\"moduleId\":${escapeJsonString(value.moduleId)},\"ownerId\":${nullableString(value.ownerId)},")
    out.append("\"visibility\":${escapeJsonString(value.visibility)},\"genericParameters\":")
    appendStrings(out, value.genericParameters)
    out.append(",\"parameters\":[")
    var first = true
    for (parameter in value.parameters) {
        if (!first) { out.append(",") }
        first = false
        appendParameter(out, parameter)
    }
    out.append("],\"returnType\":")
    match (value.returnType) { case Some(typeRef) => appendTypeRef(out, typeRef) case None => out.append("null") }
    out.append(",\"annotations\":[")
    first = true
    for (annotation in value.annotations) {
        if (!first) { out.append(",") }
        first = false
        appendAnnotation(out, annotation)
    }
    out.append("]")
    out.append(",\"typeRelationships\":[")
    first = true
    for (relationship in value.typeRelationships) {
        if (!first) { out.append(",") }
        first = false
        appendTypeRelationship(out, relationship)
    }
    out.append("],\"symbolRelationships\":[")
    first = true
    for (relationship in value.symbolRelationships) {
        if (!first) { out.append(",") }
        first = false
        appendSymbolRelationship(out, relationship)
    }
    out.append("]")
    out.append(",\"documentation\":")
    match (value.documentation) {
        case Some(comment) =>
            if (!expanded && isPlainSummary(comment)) { appendPlainSummary(out, comment) }
            else { appendExpandedComment(out, comment, includeHighlights: includeHighlights) }
        case None => out.append("null")
    }
    out.append(",\"source\":")
    appendRange(out, value.source)
    out.append(",\"headerSpelling\":${escapeJsonString(value.headerSpelling)},\"sourceApiSignature\":")
    appendSourceApiSignature(out, value.sourceApiSignature)
    out.append(",\"semantic\":{")
    out.append("\"state\":${escapeJsonString(value.semantic.state)},")
    out.append("\"provider\":${escapeJsonString(value.semantic.provider)},")
    out.append("\"canonicalSignature\":${nullableString(value.semantic.canonicalSignature)}},\"origin\":")
    if (!expanded && value.origin.kind == "source" && value.origin.macroSymbolId.isNone()) {
        out.append("\"source\"")
    } else { appendOrigin(out, value.origin) }
    out.append(",\"enumNonExhaustive\":${nullableBool(value.enumNonExhaustive)}")
    if (includeHighlights) {
        if (let Some(highlight) <- value.signatureHighlight) {
            out.append(",\"signatureHighlight\":")
            appendCodeHighlight(out, highlight)
        }
    }
    out.append("}")
}

private func appendModule(out: StringBuilder, value: ModuleDoc): Unit {
    out.append("{\"id\":${escapeJsonString(value.id)},\"name\":${escapeJsonString(value.name)},")
    out.append("\"role\":${escapeJsonString(value.role)},\"sourcePrefix\":${escapeJsonString(value.sourcePrefix)},")
    out.append("\"organization\":${nullableString(value.organization)},")
    out.append("\"packageNames\":")
    appendStrings(out, value.packageNames)
    out.append(",\"dependencyIds\":")
    appendStrings(out, value.dependencyIds)
    out.append("}")
}

protected func appendPackage(out: StringBuilder, value: PackageDoc,
    capturedSelectors!: Bool = true): Unit {
    out.append("{\"name\":${escapeJsonString(value.name)},\"moduleId\":${escapeJsonString(value.moduleId)},")
    out.append("\"sourceFiles\":")
    appendStrings(out, value.sourceFiles)
    out.append(",\"symbolIds\":")
    appendStrings(out, value.symbolIds)
    out.append(",\"reExports\":[")
    var first = true
    for (reExport in value.reExports) {
        if (!first) { out.append(",") }
        first = false
        out.append("{\"id\":${escapeJsonString(reExport.id)},\"kind\":${escapeJsonString(reExport.kind)},")
        out.append("\"organization\":${nullableString(reExport.organization)},")
        out.append("\"targetPackageName\":${escapeJsonString(reExport.targetPackageName)},")
        out.append("\"targetModuleId\":${nullableString(reExport.targetModuleId)},")
        out.append("\"alias\":${nullableString(reExport.alias)},\"state\":${escapeJsonString(reExport.state)},")
        out.append("\"source\":")
        appendRange(out, reExport.source)
        out.append(",\"bindings\":[")
        var firstBinding = true
        for (binding in reExport.bindings) {
            if (!firstBinding) { out.append(",") }
            firstBinding = false
            out.append("{\"exposedName\":${escapeJsonString(binding.exposedName)},")
            if (capturedSelectors) {
                out.append("\"importedName\":${escapeJsonString(binding.importedName)},")
            }
            out.append("\"targetSymbolIds\":")
            appendStrings(out, binding.targetSymbolIds)
            out.append("}")
        }
        out.append("]}")
    }
    out.append("]")
    out.append("}")
}

protected func appendDiagnostic(out: StringBuilder, value: Diagnostic): Unit {
    out.append("{\"severity\":${escapeJsonString(value.severity)},\"code\":${escapeJsonString(value.code)},")
    out.append("\"message\":${escapeJsonString(value.message)},\"source\":")
    match (value.source) { case Some(range) => appendRange(out, range) case None => out.append("null") }
    out.append(",\"symbolId\":${nullableString(value.symbolId)}}")
}

// Split at complete values only. Strings and escapes never cross a boundary;
// the pretty printer carries the enclosing document's indentation across parts.
private let DOC_IR_PART_BYTES: Int64 = 256 * 1024

private class DocIrParts {
    let parts = ArrayList<String>()
    let limit: Int64
    let pretty: Bool
    var bytes: Int64 = 0

    init(limit: Int64, pretty: Bool) { this.limit = limit; this.pretty = pretty }

    func flush(out: StringBuilder, last!: Bool = false): StringBuilder {
        if (!last && out.size < DOC_IR_PART_BYTES) { return out }
        let compact = out.toString()
        let depth: Int64 = if (parts.isEmpty()) { 0 } else { 2 }
        let size = prettyJsonByteSize(compact, depth) - if (last) { 0 } else { 1 }
        if (size > limit - bytes) {
            domainFail("$", "encoded Doc IR exceeds ${limit} UTF-8 bytes")
        }
        bytes += size
        parts.add(if (pretty) { prettyJson(compact, depth, last, size) } else { compact })
        if (last) { out } else { StringBuilder(DOC_IR_PART_BYTES) }
    }
}

private func appendDocIrHeader(out: StringBuilder, documentation: DocumentationSet,
    includeHighlights!: Bool = true): Unit {
    out.append("{\"schemaVersion\":${escapeJsonString(documentation.schemaVersion)},")
    out.append("\"generator\":{\"name\":${escapeJsonString(documentation.generator.name)},")
    out.append("\"version\":${escapeJsonString(documentation.generator.version)},")
    out.append("\"toolchain\":${escapeJsonString(documentation.generator.toolchain)}},")
    out.append("\"status\":${escapeJsonString(documentation.status)},")
    out.append("\"apiCollectionState\":${escapeJsonString(documentation.apiCollectionState)},")
    out.append("\"documentationRevision\":${escapeJsonString(documentation.documentationRevision)},")
    out.append("\"project\":{\"name\":${escapeJsonString(documentation.project.name)},")
    out.append("\"kind\":${escapeJsonString(documentation.project.kind)},\"repository\":")
    out.append(nullableRepository(documentation.project.repository))
    out.append("},")
    out.append("\"configuration\":{\"audience\":${escapeJsonString(documentation.configuration.audience)},")
    out.append("\"lintProfile\":${escapeJsonString(documentation.configuration.lintProfile)},")
    out.append("\"cfgProfile\":${escapeJsonString(documentation.configuration.cfgProfile)}},")
    out.append("\"metadata\":")
    appendDocumentationMetadata(out, documentation.metadata)
    out.append(",")
    if (let Some(options) <- documentation.languageOptions) {
        out.append("\"languageOptions\":"); appendDocumentationLanguageOptions(out, options); out.append(",")
    }
    if (!documentation.pages.isEmpty()) {
        out.append("\"pages\":")
        appendDocumentationPages(out, documentation.pages, includeHighlights: includeHighlights)
        out.append(",")
    }
    if (!documentation.externalDocumentation.isEmpty()) {
        out.append("\"externalDocumentation\":"); appendExternalDocumentation(out, documentation.externalDocumentation); out.append(",")
    }
    if (let Some(language) <- documentation.readingLanguage) { out.append("\"readingLanguage\":${escapeJsonString(language)},") }
    appendDependencyMetadata(out, documentation)
    out.append("\"providers\":[")
    var first = true
    for (provider in documentation.providers) {
        if (!first) { out.append(",") }
        first = false
        out.append("{\"name\":${escapeJsonString(provider.name)},\"version\":${escapeJsonString(provider.version)},")
        out.append("\"moduleId\":${escapeJsonString(provider.moduleId)},")
        out.append("\"state\":${escapeJsonString(provider.state)},\"capabilities\":")
        appendCapabilities(out, provider.capabilities)
        out.append("}")
    }
    out.append("],\"modules\":[")
    first = true
    for (module in documentation.modules) {
        if (!first) { out.append(",") }; first = false; appendModule(out, module)
    }
    out.append("],\"packages\":[")
}

private func flushDocIrStream(out: StringBuilder, emit: (String) -> Unit): StringBuilder {
    if (out.size >= 64 * 1024) {
        emit(out.toString())
        return StringBuilder(64 * 1024)
    }
    out
}

/** Stream canonical Doc IR compact JSON in bounded chunks without retaining an aggregate document. */
protected func streamDocIrCanonical(documentation: DocumentationSet, emit: (String) -> Unit): Unit {
    var out = StringBuilder(64 * 1024)
    appendDocIrHeader(out, documentation)
    var first = true
    for (pkg in documentation.packages) {
        if (!first) { out.append(",") }; first = false; appendPackage(out, pkg)
        out = flushDocIrStream(out, emit)
    }
    out.append("],\"files\":[")
    first = true
    for (file in documentation.files) {
        if (!first) { out.append(",") }; first = false
        out.append("{\"path\":${escapeJsonString(file.path)},\"moduleId\":${escapeJsonString(file.moduleId)},")
        out.append("\"packageName\":${escapeJsonString(file.packageName)},\"provenance\":")
        appendSourceProvenance(out, file.provenance)
        out.append("}")
        out = flushDocIrStream(out, emit)
    }
    out.append("],\"declarations\":[")
    first = true
    for (declaration in documentation.declarations) {
        if (!first) { out.append(",") }; first = false; appendSymbol(out, declaration)
        out = flushDocIrStream(out, emit)
    }
    out.append("],\"assets\":[")
    first = true
    for (asset in documentation.assets) {
        if (!first) { out.append(",") }; first = false
        out.append("{\"id\":${escapeJsonString(asset.id)},\"mediaType\":${escapeJsonString(asset.mediaType)},")
        out.append("\"sourcePath\":${escapeJsonString(asset.sourcePath)},\"base64\":")
        emit(out.toString())
        out = StringBuilder(64 * 1024)
        emit(escapeJsonString(asset.base64))
        out.append("}")
        out = flushDocIrStream(out, emit)
    }
    out.append("],\"orphanDocComments\":[")
    first = true
    for (comment in documentation.orphanDocComments) {
        if (!first) { out.append(",") }; first = false
        out.append("{\"rawText\":${escapeJsonString(comment.rawText)},\"source\":")
        appendRange(out, comment.source); out.append("}")
        out = flushDocIrStream(out, emit)
    }
    out.append("],\"macroInvocations\":[")
    first = true
    for (invocation in documentation.macroInvocations) {
        if (!first) { out.append(",") }; first = false
        out.append("{\"name\":${escapeJsonString(invocation.name)},\"source\":")
        appendRange(out, invocation.source); out.append("}")
        out = flushDocIrStream(out, emit)
    }
    out.append("],\"unsupportedDeclarations\":[")
    first = true
    for (item in documentation.unsupportedDeclarations) {
        if (!first) { out.append(",") }; first = false
        out.append("{\"kind\":${escapeJsonString(item.kind)},\"name\":${escapeJsonString(item.name)},")
        out.append("\"reason\":${escapeJsonString(item.reason)},\"source\":")
        appendRange(out, item.source); out.append("}")
        out = flushDocIrStream(out, emit)
    }
    out.append("],\"unboundSemanticDeclarations\":[")
    first = true
    for (item in documentation.unboundSemanticDeclarations) {
        if (!first) { out.append(",") }; first = false
        out.append("{\"provider\":${escapeJsonString(item.provider)},\"display\":${escapeJsonString(item.display)},")
        out.append("\"reason\":${escapeJsonString(item.reason)}}")
        out = flushDocIrStream(out, emit)
    }
    out.append("],\"diagnostics\":[")
    first = true
    for (diagnostic in documentation.diagnostics) {
        if (!first) { out.append(",") }; first = false
        if (diagnostic.symbolId.isSome() && diagnostic.source.isSome()) {
            out.append("{\"severity\":${escapeJsonString(diagnostic.severity)},\"code\":${escapeJsonString(diagnostic.code)},")
            out.append("\"message\":${escapeJsonString(diagnostic.message)},\"symbolId\":${nullableString(diagnostic.symbolId)},")
            appendFlatRange(out, diagnostic.source.getOrThrow())
            out.append("}")
        } else { appendDiagnostic(out, diagnostic) }
        out = flushDocIrStream(out, emit)
    }
    out.append("]}")
    if (out.size > 0) { emit(out.toString()) }
}

protected func encodeDocIrParts(documentation: DocumentationSet,
    maxDocumentBytes!: Int64 = DOC_IR_MAX_JSON_DOCUMENT_BYTES, publicationBody!: Bool = false,
    bundleHeader!: Bool = false, bundleValidation!: Bool = false,
    includeHighlights!: Bool = true): Array<String> {
    // Publication projects declarations individually and diagnostics as typed rows.
    // Charge the complete input before separating either collection.
    let capacity = validatedDocumentationCapacity(documentation, maxDocumentBytes,
        bundle: bundleHeader || bundleValidation, includeHighlights: includeHighlights)
    let chunks = DocIrParts(maxDocumentBytes, !publicationBody)
    var out = StringBuilder(if (capacity < DOC_IR_PART_BYTES) { capacity } else { DOC_IR_PART_BYTES })
    appendDocIrHeader(out, documentation, includeHighlights: includeHighlights)
    var first = true
    for (pkg in documentation.packages) {
        if (!first) { out.append(",") }; first = false; appendPackage(out, pkg)
        out = chunks.flush(out)
    }
    out.append("],\"files\":[")
    first = true
    for (file in documentation.files) {
        if (!first) { out.append(",") }; first = false
        out.append("{\"path\":${escapeJsonString(file.path)},\"moduleId\":${escapeJsonString(file.moduleId)},")
        out.append("\"packageName\":${escapeJsonString(file.packageName)},\"provenance\":")
        appendSourceProvenance(out, file.provenance)
        out.append("}")
    }
    out.append("],\"declarations\":[")
    if (!publicationBody) {
        first = true
        for (declaration in documentation.declarations) {
            if (!first) { out.append(",") }; first = false
            appendSymbol(out, declaration, includeHighlights: includeHighlights)
            out = chunks.flush(out)
        }
    }
    out.append("],\"assets\":[")
    first = true
    for (asset in documentation.assets where !bundleHeader) {
        if (!first) { out.append(",") }; first = false
        out.append("{\"id\":${escapeJsonString(asset.id)},\"mediaType\":${escapeJsonString(asset.mediaType)},")
        out.append("\"sourcePath\":${escapeJsonString(asset.sourcePath)},\"base64\":${escapeJsonString(asset.base64)}}")
    }
    out.append("],\"orphanDocComments\":[")
    first = true
    for (comment in documentation.orphanDocComments) {
        if (!first) { out.append(",") }; first = false
        out.append("{\"rawText\":${escapeJsonString(comment.rawText)},\"source\":")
        appendRange(out, comment.source); out.append("}")
    }
    out.append("],\"macroInvocations\":[")
    first = true
    for (invocation in documentation.macroInvocations) {
        if (!first) { out.append(",") }; first = false
        out.append("{\"name\":${escapeJsonString(invocation.name)},\"source\":")
        appendRange(out, invocation.source); out.append("}")
    }
    out.append("],\"unsupportedDeclarations\":[")
    first = true
    for (item in documentation.unsupportedDeclarations) {
        if (!first) { out.append(",") }; first = false
        out.append("{\"kind\":${escapeJsonString(item.kind)},\"name\":${escapeJsonString(item.name)},")
        out.append("\"reason\":${escapeJsonString(item.reason)},\"source\":")
        appendRange(out, item.source); out.append("}")
    }
    out.append("],\"unboundSemanticDeclarations\":[")
    first = true
    for (item in documentation.unboundSemanticDeclarations) {
        if (!first) { out.append(",") }; first = false
        out.append("{\"provider\":${escapeJsonString(item.provider)},\"display\":${escapeJsonString(item.display)},")
        out.append("\"reason\":${escapeJsonString(item.reason)}}")
    }
    out.append("],\"diagnostics\":[")
    if (!publicationBody) {
        first = true
        for (diagnostic in documentation.diagnostics) {
            if (!first) { out.append(",") }; first = false
            if (diagnostic.symbolId.isSome() && diagnostic.source.isSome()) {
                out.append("{\"severity\":${escapeJsonString(diagnostic.severity)},\"code\":${escapeJsonString(diagnostic.code)},")
                out.append("\"message\":${escapeJsonString(diagnostic.message)},\"symbolId\":${nullableString(diagnostic.symbolId)},")
                appendFlatRange(out, diagnostic.source.getOrThrow())
                out.append("}")
            } else { appendDiagnostic(out, diagnostic) }
            out = chunks.flush(out)
        }
    }
    out.append("]}")
    let _ = chunks.flush(out, last: true)
    chunks.parts.toArray()
}

private func appendIndent(out: StringBuilder, depth: Int64): Unit {
    var index: Int64 = 0
    while (index < depth) { out.append("  "); index++ }
}

private func prettyJsonByteSize(compact: String, initialDepth: Int64): Int64 {
    var size = compact.size + 1
    var depth = initialDepth
    var inString = false
    var escaped = false
    for (rune in compact.runes()) {
        if (inString) {
            if (escaped) {
                escaped = false
            } else {
                match (rune) {
                    case '\\' => escaped = true
                    case '"' => inString = false
                    case _ => ()
                }
            }
            continue
        }
        match (rune) {
            case '"' => inString = true
            case '{' | '[' => depth++; size += 1 + depth * 2
            case '}' | ']' => depth--; size += 1 + depth * 2
            case ',' => size += 1 + depth * 2
            case ':' => size++
            case _ => ()
        }
    }
    size
}

private func prettyJson(compact: String, initialDepth: Int64, last: Bool, size: Int64): String {
    let out = StringBuilder(size)
    var depth = initialDepth
    var inString = false
    var escaped = false
    for (rune in compact.runes()) {
        if (inString) {
            out.append(rune)
            if (escaped) {
                escaped = false
            } else {
                match (rune) {
                    case '\\' => escaped = true
                    case '"' => inString = false
                    case _ => ()
                }
            }
            continue
        }
        match (rune) {
            case '"' => inString = true; out.append(rune)
            case '{' | '[' => depth++; out.append(rune); out.append("\n"); appendIndent(out, depth)
            case '}' | ']' => depth--; out.append("\n"); appendIndent(out, depth); out.append(rune)
            case ',' => out.append(",\n"); appendIndent(out, depth)
            case ':' => out.append(": ")
            case _ => out.append(rune)
        }
    }
    if (last) { out.append("\n") }
    out.toString()
}

/** Encode strict Doc IR with an optional UTF-8 document budget, at most 64 MiB. */
public func encodeDocIr(documentation: DocumentationSet,
    maxDocumentBytes!: Int64 = DOC_IR_MAX_JSON_DOCUMENT_BYTES): String {
    let parts = encodeDocIrParts(documentation, maxDocumentBytes: maxDocumentBytes)
    if (parts.size == 1) { parts[0] } else { String.join(parts, delimiter: "") }
}

protected func encodeDocIrWithoutHighlights(documentation: DocumentationSet,
    maxDocumentBytes!: Int64 = DOC_IR_MAX_JSON_DOCUMENT_BYTES): String {
    let parts = encodeDocIrParts(documentation, maxDocumentBytes: maxDocumentBytes,
        includeHighlights: false)
    if (parts.size == 1) { parts[0] } else { String.join(parts, delimiter: "") }
}

protected func validateTypedDocumentationSet(documentation: DocumentationSet): Unit {
    validateDocumentationSet(documentation)
}
