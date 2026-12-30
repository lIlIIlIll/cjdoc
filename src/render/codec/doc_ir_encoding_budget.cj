protected package cjdoc.render.codec

import cjdoc.model.*

internal class DocIrEncodingBudget {
    private let limit: Int64
    private var encodedBytes: Int64 = 0
    private var typeOccurrences: Int64 = 0
    private var typeEdges: Int64 = 0
    private var markdownOccurrences: Int64 = 0
    private var markdownEdges: Int64 = 0
    private var schemaObjects: Int64 = 0
    private var schemaArrayItems: Int64 = 0

    let bundle: Bool

    init(limit: Int64, bundle!: Bool = false) {
        this.bundle = bundle
        if (limit <= 0 || limit > DOC_IR_MAX_OUTPUT_ARTIFACT_BYTES) {
            domainFail("$", "invalid JSON encoding budget")
        }
        // Expanded work is bounded independently from the byte/shape caps of each physical member.
        this.limit = if (bundle) { 512 * 1024 * 1024 } else { limit }
    }

    func nextRecord(): Unit {
        if (!bundle) { return }
        schemaObjects = 0
        schemaArrayItems = 0
        typeOccurrences = 0
        typeEdges = 0
        markdownOccurrences = 0
        markdownEdges = 0
    }

    prop encodedCapacity: Int64 { get() { encodedBytes } }

    func consumeBytes(amount: Int64, path: String): Unit {
        if (amount < 0 || amount > limit - encodedBytes) {
            domainFail(path, "encoded bytes budget exceeded (${encodedBytes}+${amount} > ${limit} bytes)")
        }
        encodedBytes += amount
    }

    private func consumePrettyContainer(depth: Int64, entries: Int64,
        object: Bool, path: String): Unit {
        if (depth < 0 || depth > 256 || entries < 0) {
            domainFail(path, "invalid JSON container shape")
        }
        let rows = if (entries == 0) { 1 } else { entries }
        let childIndent = 2 * (depth + 1)
        // prettyJson adds a newline/indent after the opener and every comma,
        // another newline/indent before the closer, and one space per object
        // colon. Charge those bytes in addition to the compact representation.
        consumeBytes(rows * (1 + childIndent), path)
        consumeBytes(1 + 2 * depth, path)
        if (object) { consumeBytes(entries, path) }
    }

    func consumeObject(path: String, depth!: Int64 = 0, fields!: Int64 = 32,
        compactBytes!: Int64 = 448): Unit {
        if (schemaObjects >= DOC_IR_MAX_SCHEMA_OBJECTS) {
            domainFail(path, "JSON object occurrence budget exceeded (${schemaObjects + 1} > ${DOC_IR_MAX_SCHEMA_OBJECTS})")
        }
        schemaObjects++
        consumeBytes(compactBytes, path)
        consumePrettyContainer(depth, fields, true, path)
    }

    func consumeCollection(size: Int64, path: String, depth!: Int64 = 0): Unit {
        consumeBytes(16, path)
        if (size < 0 || size > limit / 8) {
            domainFail(path, "collection size exceeds encoded bytes budget (size=${size} > ${limit / 8})")
        }
        if (size > DOC_IR_MAX_SCHEMA_ARRAY_ITEMS - schemaArrayItems) {
            domainFail(path, "JSON array item occurrence budget exceeded (${schemaArrayItems}+${size} > ${DOC_IR_MAX_SCHEMA_ARRAY_ITEMS})")
        }
        schemaArrayItems += size
        consumeBytes(size * 8, path)
        consumePrettyContainer(depth, size, false, path)
    }

    func consumeString(value: String, path: String): Unit {
        if (value.size > DOC_IR_MAX_JSON_STRING_BYTES) {
            domainFail(path, "JSON string byte budget exceeded (${value.size} > ${DOC_IR_MAX_JSON_STRING_BYTES} UTF-8 bytes)")
        }
        // Start with the original UTF-8 bytes plus quotes, then charge the exact
        // additional bytes emitted by escapeJsonString for ASCII escapes.
        consumeBytes(value.size + 2, path)
        for (rune in value.runes()) {
            match (rune) {
                case '"' | '\\' | '\u{0008}' | '\u{000c}' | '\n' | '\r' | '\t' =>
                    consumeBytes(1, path)
                case _ => if (UInt32(rune) < 0x20u32) { consumeBytes(5, path) }
            }
        }
    }

    func consumeOptionalString(value: ?String, path: String): Unit {
        match (value) {
            case Some(text) => consumeString(text, path)
            case None => consumeBytes(4, path)
        }
    }

    func consumeTypeShape(edges: Int64, path: String): Unit {
        if (typeOccurrences >= DOC_IR_MAX_TYPE_OCCURRENCES) {
            domainFail(path, "TypeRef occurrence budget exceeded (${typeOccurrences + 1} > ${DOC_IR_MAX_TYPE_OCCURRENCES})")
        }
        if (edges < 0 || edges > DOC_IR_MAX_TYPE_EDGES - typeEdges) {
            domainFail(path, "TypeRef edge budget exceeded (${typeEdges}+${edges} > ${DOC_IR_MAX_TYPE_EDGES})")
        }
        typeOccurrences++
        typeEdges += edges
    }

    func consumeMarkdownShape(edges: Int64, path: String): Unit {
        if (markdownOccurrences >= DOC_IR_MAX_MARKDOWN_OCCURRENCES) {
            domainFail(path, "Markdown occurrence budget exceeded (${markdownOccurrences + 1} > ${DOC_IR_MAX_MARKDOWN_OCCURRENCES})")
        }
        if (edges < 0 || edges > DOC_IR_MAX_MARKDOWN_EDGES - markdownEdges) {
            domainFail(path, "Markdown edge budget exceeded (${markdownEdges}+${edges} > ${DOC_IR_MAX_MARKDOWN_EDGES})")
        }
        markdownOccurrences++
        markdownEdges += edges
    }
}

// SourcePosition guarantees nonnegative coordinates. Count decimal digits without
// allocating a temporary string for each coordinate of every diagnostic.
private func coordinateBytes(value: Int64): Int64 {
    var remaining = value
    var digits: Int64 = 1
    while (remaining >= 10) {
        remaining /= 10
        digits++
    }
    digits
}

internal func positionNumberBytes(value: SourcePosition): Int64 {
    coordinateBytes(value.line) + coordinateBytes(value.column) + coordinateBytes(value.byteOffset)
}

internal func consumePositionEncoding(value: SourcePosition, path: String,
    budget: DocIrEncodingBudget, jsonDepth!: Int64 = 0): Unit {
    // appendPosition: braces, fixed keys, colons and commas occupy 33 bytes.
    budget.consumeObject(path, depth: jsonDepth, fields: 3, compactBytes: 33 + positionNumberBytes(value))
}

internal func consumeRangeEncoding(value: SourceRange, path: String,
    budget: DocIrEncodingBudget, jsonDepth!: Int64 = 0): Unit {
    // The fixed path/start/end keys, braces, colons and commas occupy 25 bytes;
    // the path string and both positions are charged below.
    budget.consumeObject(path, depth: jsonDepth, fields: 3, compactBytes: 25)
    budget.consumeString(value.path, "${path}.path")
    consumePositionEncoding(value.start, "${path}.start", budget, jsonDepth: jsonDepth + 1)
    consumePositionEncoding(value.end, "${path}.end", budget, jsonDepth: jsonDepth + 1)
}

internal func consumeTypeEncoding(value: TypeRef, path: String, depth: Int64,
    jsonDepth: Int64, budget: DocIrEncodingBudget): Unit {
    if (depth > DOC_IR_MAX_TYPE_DEPTH) {
        domainFail(path, "type nesting exceeds ${DOC_IR_MAX_TYPE_DEPTH}")
    }
    budget.consumeTypeShape(value.arguments.size, path)
    // Eight flat fields retain all three semantic facts without one object per
    // TypeRef. Fixed keys/punctuation and the Boolean spelling are charged here.
    budget.consumeObject(path, depth: jsonDepth, fields: 8,
        compactBytes: 118 + if (value.nullable) { 4 } else { 5 })
    budget.consumeString(value.kind, "${path}.kind")
    budget.consumeString(value.spelling, "${path}.spelling")
    budget.consumeCollection(value.arguments.size, "${path}.arguments", depth: jsonDepth + 1)
    consumeNavigationEncoding(value.navigation, "${path}.navigation", jsonDepth + 1, budget)
    budget.consumeString(value.semantic.state, "${path}.semanticState")
    budget.consumeOptionalString(value.semantic.canonical, "${path}.semanticCanonical")
    budget.consumeOptionalString(value.semantic.provider, "${path}.semanticProvider")
    var index: Int64 = 0
    for (argument in value.arguments) {
        consumeTypeEncoding(argument, "${path}.arguments[${index}]", depth + 1,
            jsonDepth + 2, budget)
        index++
    }
}

internal func consumeMarkdownMetadataEncoding(value: MarkdownNodeMetadata, path: String,
    jsonDepth: Int64, budget: DocIrEncodingBudget): Unit {
    if (value.kind == "admonition") {
        budget.consumeObject(path, depth: jsonDepth, fields: 1)
        budget.consumeOptionalString(value.admonitionLevel, "${path}.level")
        return
    }
    budget.consumeObject(path, depth: jsonDepth, fields: 12)
    budget.consumeOptionalString(value.listKind, "${path}.listKind")
    budget.consumeOptionalString(value.listDelimiter, "${path}.delimiter")
    budget.consumeOptionalString(value.taskState, "${path}.taskState")
    budget.consumeOptionalString(value.codeKind, "${path}.codeKind")
    budget.consumeOptionalString(value.fenceCharacter, "${path}.fenceCharacter")
    budget.consumeOptionalString(value.infoRaw, "${path}.infoRaw")
    budget.consumeOptionalString(value.language, "${path}.language")
    budget.consumeOptionalString(value.attributesRaw, "${path}.attributesRaw")
    if (let Some(highlight) <- value.codeHighlight) {
        consumeCodeHighlightEncoding(highlight, "${path}.codeHighlight", jsonDepth + 1, budget)
    }
    budget.consumeOptionalString(value.tableAlignment, "${path}.alignment")
    budget.consumeOptionalString(value.semanticTarget, "${path}.target")
    budget.consumeOptionalString(value.semanticState, "${path}.state")
    budget.consumeOptionalString(value.semanticTargetSymbolId, "${path}.targetSymbolId")
    budget.consumeOptionalString(value.semanticExternalUrl, "${path}.externalUrl")
    consumeNavigationEncoding(value.semanticNavigation, "${path}.semanticNavigation", jsonDepth + 1, budget)
    budget.consumeCollection(value.tableAlignments.size, "${path}.alignments",
        depth: jsonDepth + 1)
    var index: Int64 = 0
    for (alignment in value.tableAlignments) {
        budget.consumeString(alignment, "${path}.alignments[${index}]")
        index++
    }
}

internal func consumeMarkdownEncoding(value: MarkdownNode, path: String, depth: Int64,
    jsonDepth: Int64, budget: DocIrEncodingBudget): Unit {
    if (depth > DOC_IR_MAX_MARKDOWN_DEPTH) {
        domainFail(path, "Markdown nesting exceeds ${DOC_IR_MAX_MARKDOWN_DEPTH}")
    }
    budget.consumeMarkdownShape(value.children.size, path)
    budget.consumeObject(path, depth: jsonDepth, fields: 5)
    budget.consumeString(value.kind, "${path}.kind")
    budget.consumeString(value.literal, "${path}.literal")
    match (value.source) {
        case Some(source) => consumeRangeEncoding(source, "${path}.source", budget,
            jsonDepth: jsonDepth + 1)
        case None => budget.consumeBytes(4, "${path}.source")
    }
    match (value.metadata) {
        case Some(metadata) => consumeMarkdownMetadataEncoding(metadata, "${path}.metadata",
            jsonDepth + 1, budget)
        case None => budget.consumeBytes(4, "${path}.metadata")
    }
    budget.consumeCollection(value.children.size, "${path}.children", depth: jsonDepth + 1)
    var index: Int64 = 0
    for (child in value.children) {
        consumeMarkdownEncoding(child, "${path}.children[${index}]", depth + 1,
            jsonDepth + 2, budget)
        index++
    }
}

internal func consumeTagEncoding(value: DocTag, path: String,
    budget: DocIrEncodingBudget): Unit {
    budget.consumeObject(path)
    budget.consumeString(value.name, "${path}.name")
    budget.consumeString(value.subject, "${path}.subject")
    budget.consumeString(value.description, "${path}.description")
    budget.consumeString(value.referenceState, "${path}.referenceState")
    budget.consumeOptionalString(value.targetSymbolId, "${path}.targetSymbolId")
    budget.consumeOptionalString(value.entryId, "${path}.entryId")
    match (value.source) {
        case Some(source) => consumeRangeEncoding(source, "${path}.source", budget)
        case None => budget.consumeBytes(4, "${path}.source")
    }
    if (!value.directives.isEmpty()) {
        budget.consumeString(value.directives, "${path}.directives")
    }
    if (let Some(markdown) <- value.exampleMarkdown) {
        consumeMarkdownEncoding(markdown, "${path}.exampleMarkdown", 0, 5, budget)
    }
    if (value.contentLanguage.isSome() || !value.translationState.isEmpty()) {
        budget.consumeOptionalString(value.contentLanguage, path + ".contentLanguage")
    }
    if (!value.translationState.isEmpty()) {
        budget.consumeString(value.translationState, path + ".translationState")
    }
    if (!value.fieldId.isEmpty() || !value.translationState.isEmpty()) {
        budget.consumeString(value.fieldId, path + ".fieldId")
    }
    if (let Some(markdown) <- value.descriptionMarkdown) {
        consumeMarkdownEncoding(markdown, path + ".descriptionMarkdown", 0, 5, budget)
    }
    consumeNavigationEncoding(value.navigation, path + ".navigation", 6, budget)
}

internal func consumeCommentEncoding(value: DocComment, path: String, jsonDepth: Int64,
    budget: DocIrEncodingBudget): Unit {
    if (isPlainSummary(value)) {
        consumePlainSummary(value, path, jsonDepth, budget)
        return
    }
    budget.consumeObject(path, depth: jsonDepth, fields: 6)
    budget.consumeString(value.localizationScope, "${path}.localizationScope")
    budget.consumeString(value.rawText, "${path}.rawText")
    budget.consumeString(value.summary, "${path}.summary")
    budget.consumeString(value.description, "${path}.description")
    consumeMarkdownEncoding(value.markdown, "${path}.markdown", 0, jsonDepth + 1, budget)
    budget.consumeCollection(value.tags.size, "${path}.tags", depth: jsonDepth + 1)
    var index: Int64 = 0
    for (tag in value.tags) {
        consumeTagEncoding(tag, "${path}.tags[${index}]", budget)
        index++
    }
    if (value.defaultLanguage.isSome() || !value.localizedTexts.isEmpty()) {
        consumeDocumentationTexts(value, path, jsonDepth, budget)
    }
}
internal func consumeDocumentationMetadataEncoding(value: DocumentationMetadata, path: String,
    budget: DocIrEncodingBudget): Unit {
    budget.consumeObject(path, depth: 1, fields: 3)
    budget.consumeCollection(value.groups.size, "${path}.groups", depth: 2)
    var index: Int64 = 0
    for (group in value.groups) {
        let itemPath = "${path}.groups[${index}]"
        budget.consumeObject(itemPath, depth: 3, fields: 7)
        budget.consumeString(group.moduleId, "${itemPath}.moduleId")
        budget.consumeString(group.packageName, "${itemPath}.packageName")
        budget.consumeOptionalString(group.ownerId, "${itemPath}.ownerId")
        budget.consumeString(group.id, "${itemPath}.id")
        budget.consumeString(group.title, "${itemPath}.title")
        budget.consumeCollection(group.titles.size, "${itemPath}.titles", depth: 4)
        var titleIndex: Int64 = 0
        for (title in group.titles) {
            let titlePath = "${itemPath}.titles[${titleIndex}]"
            budget.consumeObject(titlePath, depth: 5, fields: 2)
            budget.consumeString(title.language, "${titlePath}.language")
            budget.consumeString(title.title, "${titlePath}.title")
            titleIndex++
        }
        match (group.order) {
            case Some(order) => budget.consumeBytes(order.toString().size, "${itemPath}.order")
            case None => budget.consumeBytes(4, "${itemPath}.order")
        }
        index++
    }
    budget.consumeCollection(value.tags.size, "${path}.tags", depth: 2)
    index = 0
    for (tag in value.tags) {
        let itemPath = "${path}.tags[${index}]"
        budget.consumeObject(itemPath, depth: 3, fields: 4)
        budget.consumeString(tag.moduleId, "${itemPath}.moduleId")
        budget.consumeString(tag.id, "${itemPath}.id")
        budget.consumeString(tag.title, "${itemPath}.title")
        budget.consumeCollection(tag.titles.size, "${itemPath}.titles", depth: 4)
        var titleIndex: Int64 = 0
        for (title in tag.titles) {
            let titlePath = "${itemPath}.titles[${titleIndex}]"
            budget.consumeObject(titlePath, depth: 5, fields: 2)
            budget.consumeString(title.language, "${titlePath}.language")
            budget.consumeString(title.title, "${titlePath}.title")
            titleIndex++
        }
        index++
    }
    budget.consumeCollection(value.fields.size, "${path}.fields", depth: 2)
    index = 0
    for (field in value.fields) {
        let itemPath = "${path}.fields[${index}]"
        budget.consumeObject(itemPath, depth: 3, fields: 6)
        budget.consumeString(field.moduleId, "${itemPath}.moduleId")
        budget.consumeString(field.id, "${itemPath}.id")
        budget.consumeString(field.title, "${itemPath}.title")
        budget.consumeCollection(field.titles.size, "${itemPath}.titles", depth: 4)
        var titleIndex: Int64 = 0
        for (title in field.titles) {
            let titlePath = "${itemPath}.titles[${titleIndex}]"
            budget.consumeObject(titlePath, depth: 5, fields: 2)
            budget.consumeString(title.language, "${titlePath}.language")
            budget.consumeString(title.title, "${titlePath}.title")
            titleIndex++
        }
        budget.consumeBytes(if (field.repeatable) { 4 } else { 5 }, "${itemPath}.repeatable")
        budget.consumeCollection(field.uses.size, "${itemPath}.uses", depth: 4)
        var useIndex: Int64 = 0
        for (use in field.uses) {
            let usePath = "${itemPath}.uses[${useIndex}]"
            budget.consumeObject(usePath, depth: 5, fields: 2)
            budget.consumeString(use.symbolId, "${usePath}.symbolId")
            budget.consumeCollection(use.values.size, "${usePath}.values", depth: 6)
            var valueIndex: Int64 = 0
            for (item in use.values) {
                budget.consumeString(item, "${usePath}.values[${valueIndex}]")
                valueIndex++
            }
            useIndex++
        }
        index++
    }
}


internal func consumeSymbolEncoding(value: SymbolDoc, path: String,
    budget: DocIrEncodingBudget): Unit {
    budget.consumeObject(path)
    for ((name, text) in [("id", value.id), ("kind", value.kind), ("name", value.name),
        ("qualifiedName", value.qualifiedName), ("packageName", value.packageName),
        ("moduleId", value.moduleId), ("visibility", value.visibility),
        ("headerSpelling", value.headerSpelling)]) {
        budget.consumeString(text, "${path}.${name}")
    }
    if (let Some(highlight) <- value.signatureHighlight) {
        consumeCodeHighlightEncoding(highlight, "${path}.signatureHighlight", 3, budget)
    }
    budget.consumeOptionalString(value.ownerId, "${path}.ownerId")
    consumeRangeEncoding(value.source, "${path}.source", budget, jsonDepth: 3)
    budget.consumeObject("${path}.semantic", depth: 3, fields: 3, compactBytes: 48)
    budget.consumeString(value.semantic.state, "${path}.semantic.state")
    budget.consumeString(value.semantic.provider, "${path}.semantic.provider")
    budget.consumeOptionalString(value.semantic.canonicalSignature,
        "${path}.semantic.canonicalSignature")
    if (value.origin.kind != "source" || value.origin.macroSymbolId.isSome()) {
        budget.consumeObject("${path}.origin", depth: 3, fields: 2, compactBytes: 32)
        budget.consumeOptionalString(value.origin.macroSymbolId, "${path}.origin.macroSymbolId")
    }
    budget.consumeString(value.origin.kind, "${path}.origin.kind")
    budget.consumeObject("${path}.sourceApiSignature", depth: 3, fields: 2, compactBytes: 22)
    budget.consumeString(value.sourceApiSignature.state, "${path}.sourceApiSignature.state")
    budget.consumeCollection(value.sourceApiSignature.tokens.size,
        "${path}.sourceApiSignature.tokens", depth: 4)
    var signatureIndex: Int64 = 0
    for (token in value.sourceApiSignature.tokens) {
        budget.consumeString(token, "${path}.sourceApiSignature.tokens[${signatureIndex}]")
        signatureIndex++
    }
    budget.consumeCollection(value.genericParameters.size, "${path}.genericParameters")
    var index: Int64 = 0
    for (parameter in value.genericParameters) {
        budget.consumeString(parameter, "${path}.genericParameters[${index}]")
        index++
    }
    budget.consumeCollection(value.parameters.size, "${path}.parameters")
    index = 0
    for (parameter in value.parameters) {
        let parameterPath = "${path}.parameters[${index}]"
        budget.consumeObject(parameterPath)
        budget.consumeString(parameter.name, "${parameterPath}.name")
        consumeTypeEncoding(parameter.typeRef, "${parameterPath}.type", 0, 5, budget)
        budget.consumeOptionalString(parameter.documentation, "${parameterPath}.documentation")
        budget.consumeOptionalString(parameter.defaultExpression, "${parameterPath}.defaultExpression")
        index++
    }
    match (value.returnType) {
        case Some(typeRef) => consumeTypeEncoding(typeRef, "${path}.returnType", 0, 3, budget)
        case None => budget.consumeBytes(4, "${path}.returnType")
    }
    budget.consumeCollection(value.annotations.size, "${path}.annotations")
    index = 0
    for (annotation in value.annotations) {
        let annotationPath = "${path}.annotations[${index}]"
        budget.consumeObject(annotationPath)
        budget.consumeString(annotation.spelling, "${annotationPath}.spelling")
        budget.consumeString(annotation.provenance, "${annotationPath}.provenance")
        budget.consumeOptionalString(annotation.provider, "${annotationPath}.provider")
        index++
    }
    budget.consumeCollection(value.typeRelationships.size, "${path}.typeRelationships")
    index = 0
    for (relationship in value.typeRelationships) {
        let relationshipPath = "${path}.typeRelationships[${index}]"
        budget.consumeObject(relationshipPath)
        budget.consumeString(relationship.kind, "${relationshipPath}.kind")
        consumeTypeEncoding(relationship.target, "${relationshipPath}.target", 0, 5, budget)
        index++
    }
    budget.consumeCollection(value.symbolRelationships.size, "${path}.symbolRelationships")
    index = 0
    for (relationship in value.symbolRelationships) {
        let relationshipPath = "${path}.symbolRelationships[${index}]"
        budget.consumeObject(relationshipPath)
        budget.consumeString(relationship.kind, "${relationshipPath}.kind")
        budget.consumeString(relationship.targetDisplay, "${relationshipPath}.targetDisplay")
        budget.consumeString(relationship.state, "${relationshipPath}.state")
        budget.consumeOptionalString(relationship.targetSymbolId, "${relationshipPath}.targetSymbolId")
        index++
    }
    match (value.documentation) {
        case Some(comment) => consumeCommentEncoding(comment, "${path}.documentation", 3, budget)
        case None => budget.consumeBytes(4, "${path}.documentation")
    }
}

protected func validateDocIrEncodingBudget(documentation: DocumentationSet, limit: Int64, bundle!: Bool = false): Int64 {
    let budget = DocIrEncodingBudget(limit, bundle: bundle)
    consumeDocumentHeader(documentation, budget)

    if (!documentation.pages.isEmpty()) { consumeDocumentationPages(documentation, budget) }
    budget.consumeCollection(documentation.externalDocumentation.size, "$.externalDocumentation")
    for (reference in documentation.externalDocumentation) {
        budget.consumeObject("$.externalDocumentation[]", fields: 9)
        for (text in [reference.symbolId, reference.name, reference.state, reference.url, reference.reason,
            reference.version, reference.index, reference.format, reference.fingerprint]) {
            budget.consumeString(text, "$.externalDocumentation[]")
        }
    }
    if (documentation.readingLanguage.isSome()) { budget.consumeOptionalString(documentation.readingLanguage, "$.readingLanguage") }
    consumeDependencyMetadataEncoding(documentation, budget)
    consumeDocumentInventory(documentation, budget)

    budget.consumeCollection(documentation.declarations.size, "$.declarations")
    var index: Int64 = 0
    for (declaration in documentation.declarations) {
        budget.nextRecord()
        consumeSymbolEncoding(declaration, "$.declarations[${index}]", budget); index++
    }
    budget.nextRecord()
    budget.consumeCollection(documentation.assets.size, "$.assets")
    index = 0
    for (asset in documentation.assets) {
        let path = "$.assets[${index}]"
        budget.consumeObject(path)
        budget.consumeString(asset.id, "${path}.id")
        budget.consumeString(asset.mediaType, "${path}.mediaType")
        budget.consumeString(asset.sourcePath, "${path}.sourcePath")
        budget.consumeString(asset.base64, "${path}.base64")
        index++
    }
    consumeDocumentDiagnostics(documentation, budget)
    budget.encodedCapacity
}

private func consumeDocumentHeader(documentation: DocumentationSet, budget: DocIrEncodingBudget): Unit {
    budget.consumeObject("$")
    budget.consumeString(documentation.schemaVersion, "$.schemaVersion")
    budget.consumeObject("$.generator")
    budget.consumeString(documentation.generator.name, "$.generator.name")
    budget.consumeString(documentation.generator.version, "$.generator.version")
    budget.consumeString(documentation.generator.toolchain, "$.generator.toolchain")
    budget.consumeString(documentation.documentationRevision, "$.documentationRevision")
    budget.consumeString(documentation.status, "$.status")
    budget.consumeString(documentation.apiCollectionState, "$.apiCollectionState")
    budget.consumeObject("$.project")
    budget.consumeString(documentation.project.name, "$.project.name")
    budget.consumeString(documentation.project.kind, "$.project.kind")
    match (documentation.project.repository) {
        case Some(repository) =>
            budget.consumeObject("$.project.repository", fields: 3)
            budget.consumeString(repository.provider, "$.project.repository.provider")
            budget.consumeString(repository.url, "$.project.repository.url")
            budget.consumeString(repository.revision, "$.project.repository.revision")
        case None => budget.consumeBytes(4, "$.project.repository")
    }
    budget.consumeObject("$.configuration")
    budget.consumeString(documentation.configuration.audience, "$.configuration.audience")
    budget.consumeString(documentation.configuration.lintProfile, "$.configuration.lintProfile")
    budget.consumeString(documentation.configuration.cfgProfile, "$.configuration.cfgProfile")
    consumeDocumentationMetadataEncoding(documentation.metadata, "$.metadata", budget)
    if (let Some(options) <- documentation.languageOptions) {
        budget.consumeObject("$.languageOptions", fields: 3)
        budget.consumeString(options.defaultLanguage, "$.languageOptions.defaultLanguage")
        budget.consumeString(options.missingTranslation, "$.languageOptions.missingTranslation")
        budget.consumeCollection(options.languages.size, "$.languageOptions.languages")
        for (language in options.languages) { budget.consumeString(language, "$.languageOptions.languages") }
    }
}

private func consumeDocumentInventory(documentation: DocumentationSet, budget: DocIrEncodingBudget): Unit {
    budget.consumeCollection(documentation.providers.size, "$.providers")
    var index: Int64 = 0
    for (provider in documentation.providers) {
        let path = "$.providers[${index}]"
        budget.consumeObject(path)
        budget.consumeString(provider.name, "${path}.name")
        budget.consumeString(provider.version, "${path}.version")
        budget.consumeString(provider.moduleId, "${path}.moduleId")
        budget.consumeString(provider.state, "${path}.state")
        budget.consumeObject("${path}.capabilities")
        index++
    }
    budget.consumeCollection(documentation.modules.size, "$.modules")
    index = 0
    for (module in documentation.modules) {
        let path = "$.modules[${index}]"
        budget.consumeObject(path)
        budget.consumeString(module.id, "${path}.id")
        budget.consumeString(module.name, "${path}.name")
        budget.consumeString(module.role, "${path}.role")
        budget.consumeString(module.sourcePrefix, "${path}.sourcePrefix")
        budget.consumeOptionalString(module.organization, "${path}.organization")
        budget.consumeCollection(module.packageNames.size, "${path}.packageNames")
        var itemIndex: Int64 = 0
        for (name in module.packageNames) {
            budget.consumeString(name, "${path}.packageNames[${itemIndex}]"); itemIndex++
        }
        budget.consumeCollection(module.dependencyIds.size, "${path}.dependencyIds")
        itemIndex = 0
        for (id in module.dependencyIds) {
            budget.consumeString(id, "${path}.dependencyIds[${itemIndex}]"); itemIndex++
        }
        index++
    }
    budget.consumeCollection(documentation.packages.size, "$.packages")
    index = 0
    for (pkg in documentation.packages) {
        let path = "$.packages[${index}]"
        budget.consumeObject(path)
        budget.consumeString(pkg.name, "${path}.name")
        budget.consumeString(pkg.moduleId, "${path}.moduleId")
        budget.consumeCollection(pkg.sourceFiles.size, "${path}.sourceFiles")
        var itemIndex: Int64 = 0
        for (file in pkg.sourceFiles) {
            budget.consumeString(file, "${path}.sourceFiles[${itemIndex}]"); itemIndex++
        }
        budget.consumeCollection(pkg.symbolIds.size, "${path}.symbolIds")
        itemIndex = 0
        for (id in pkg.symbolIds) {
            budget.consumeString(id, "${path}.symbolIds[${itemIndex}]"); itemIndex++
        }
        budget.consumeCollection(pkg.reExports.size, "${path}.reExports")
        itemIndex = 0
        for (reExport in pkg.reExports) {
            let reExportPath = "${path}.reExports[${itemIndex}]"
            budget.consumeObject(reExportPath)
            budget.consumeString(reExport.id, "${reExportPath}.id")
            budget.consumeString(reExport.kind, "${reExportPath}.kind")
            budget.consumeOptionalString(reExport.organization, "${reExportPath}.organization")
            budget.consumeString(reExport.targetPackageName, "${reExportPath}.targetPackageName")
            budget.consumeOptionalString(reExport.targetModuleId, "${reExportPath}.targetModuleId")
            budget.consumeOptionalString(reExport.alias, "${reExportPath}.alias")
            budget.consumeString(reExport.state, "${reExportPath}.state")
            consumeRangeEncoding(reExport.source, "${reExportPath}.source", budget, jsonDepth: 3)
            budget.consumeCollection(reExport.bindings.size, "${reExportPath}.bindings")
            var bindingIndex: Int64 = 0
            for (binding in reExport.bindings) {
                let bindingPath = "${reExportPath}.bindings[${bindingIndex}]"
                budget.consumeObject(bindingPath)
                budget.consumeString(binding.exposedName, "${bindingPath}.exposedName")
                budget.consumeString(binding.importedName, "${bindingPath}.importedName")
                budget.consumeCollection(binding.targetSymbolIds.size,
                    "${bindingPath}.targetSymbolIds")
                var targetIndex: Int64 = 0
                for (targetId in binding.targetSymbolIds) {
                    budget.consumeString(targetId,
                        "${bindingPath}.targetSymbolIds[${targetIndex}]")
                    targetIndex++
                }
                bindingIndex++
            }
            itemIndex++
        }
        index++
    }
    budget.consumeCollection(documentation.files.size, "$.files")
    index = 0
    for (file in documentation.files) {
        let path = "$.files[${index}]"
        budget.consumeObject(path)
        budget.consumeString(file.path, "${path}.path")
        budget.consumeString(file.moduleId, "${path}.moduleId")
        budget.consumeString(file.packageName, "${path}.packageName")
        consumeSourceProvenanceEncoding(file.provenance, "${path}.provenance", budget)
        index++
    }
}

private func consumeDocumentDiagnostics(documentation: DocumentationSet, budget: DocIrEncodingBudget): Unit {
    budget.consumeCollection(documentation.orphanDocComments.size, "$.orphanDocComments")
    var index: Int64 = 0
    for (comment in documentation.orphanDocComments) {
        let path = "$.orphanDocComments[${index}]"
        budget.consumeObject(path); budget.consumeString(comment.rawText, "${path}.rawText")
        consumeRangeEncoding(comment.source, "${path}.source", budget, jsonDepth: 3); index++
    }
    budget.consumeCollection(documentation.macroInvocations.size, "$.macroInvocations")
    index = 0
    for (invocation in documentation.macroInvocations) {
        let path = "$.macroInvocations[${index}]"
        budget.consumeObject(path); budget.consumeString(invocation.name, "${path}.name")
        consumeRangeEncoding(invocation.source, "${path}.source", budget, jsonDepth: 3); index++
    }
    budget.consumeCollection(documentation.unsupportedDeclarations.size, "$.unsupportedDeclarations")
    index = 0
    for (item in documentation.unsupportedDeclarations) {
        let path = "$.unsupportedDeclarations[${index}]"
        budget.consumeObject(path); budget.consumeString(item.kind, "${path}.kind")
        budget.consumeString(item.name, "${path}.name")
        budget.consumeString(item.reason, "${path}.reason")
        consumeRangeEncoding(item.source, "${path}.source", budget, jsonDepth: 3); index++
    }
    budget.consumeCollection(documentation.unboundSemanticDeclarations.size,
        "$.unboundSemanticDeclarations")
    index = 0
    for (item in documentation.unboundSemanticDeclarations) {
        let path = "$.unboundSemanticDeclarations[${index}]"
        budget.consumeObject(path); budget.consumeString(item.provider, "${path}.provider")
        budget.consumeString(item.display, "${path}.display")
        budget.consumeString(item.reason, "${path}.reason"); index++
    }
    budget.nextRecord()
    // Diagnostic ordinals span many package shards, not one JSON array.
    if (!budget.bundle) { budget.consumeCollection(documentation.diagnostics.size, "$.diagnostics") }
    index = 0
    for (diagnostic in documentation.diagnostics) {
        budget.nextRecord()
        let path = "$.diagnostics[${index}]"
        if (diagnostic.symbolId.isSome() && diagnostic.source.isSome()) {
            let range = diagnostic.source.getOrThrow()
            // The 11 field names and separators occupy 128 bytes; strings are charged separately.
            budget.consumeObject(path, depth: 2, fields: 11,
                compactBytes: 128 + positionNumberBytes(range.start) + positionNumberBytes(range.end))
            budget.consumeString(range.path, "${path}.path")
        } else {
            budget.consumeObject(path, depth: 2, fields: 5, compactBytes: 64)
            match (diagnostic.source) {
                case Some(source) => consumeRangeEncoding(source, "${path}.source", budget,
                    jsonDepth: 3)
                case None => budget.consumeBytes(4, "${path}.source")
            }
        }
        budget.consumeString(diagnostic.severity, "${path}.severity")
        budget.consumeString(diagnostic.code, "${path}.code")
        budget.consumeString(diagnostic.message, "${path}.message")
        budget.consumeOptionalString(diagnostic.symbolId, "${path}.symbolId"); index++
    }
}

protected func docIrEncodingBudgetFailure(documentation: DocumentationSet, limit: Int64, bundle!: Bool = false): ?String {
    try {
        let _ = validateDocIrEncodingBudget(documentation, limit, bundle: bundle)
        None
    } catch (error: IllegalArgumentException) {
        Some(error.message)
    }
}

protected func docIrFitsEncodedBudget(documentation: DocumentationSet, limit: Int64, bundle!: Bool = false): Bool {
    docIrEncodingBudgetFailure(documentation, limit, bundle: bundle).isNone()
}
