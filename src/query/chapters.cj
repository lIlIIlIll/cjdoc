protected package cjdoc.query

import cjdoc.render.codec.{appendDiagnostic, appendExpandedComment}
import cjdoc.render.reading as reading_render

import cjdoc.model as query_model
import std.collection.*
import yjson.*

// Structured chapters retain the frozen Doc IR records. In particular, binding
// syntax stays in sourceApiSignature rather than being guessed from a header.
internal func queryChapters(symbol: query_model.SymbolDoc, selected: ArrayList<String>,
    input: QuerySnapshotInput, mandatory: ArrayList<String>): ArrayList<QueryChapter> {
    let chapters = ArrayList<QueryChapter>()
    let raw = input.symbolNodes[symbol.id]
    for (name in selected) {
        let (state, value) = queryCapturedChapter(name, symbol, raw, input)
        let chapter = QueryChapter(name, state, value, mandatory.contains(name))
        if (name == "diagnostics") { chapter.rendered = queryDiagnosticText(value.asArray()) }
        chapters.add(chapter)
    }
    chapters
}

private func queryDiagnosticText(values: JsonArray): String {
    let out = StringBuilder()
    out.append("## Diagnostics\n\n")
    for (index in 0..values.size()) {
        let node = values[index].asObject()
        out.append("- " + queryString(node, "severity") + " [" + queryString(node, "code") +
            "]: " + queryString(node, "message") + "\n")
    }
    if (values.size() == 0) { out.append("No captured diagnostic is bound to this declaration.\n") }
    out.append("\n")
    out.toString()
}

private func queryCapturedChapter(name: String, symbol: query_model.SymbolDoc,
    raw: JsonObject, input: QuerySnapshotInput): (String, JsonNode) {
    match (name) {
        case "signature" =>
            let node = queryCopyCapturedFields(raw,
                ["headerSpelling", "sourceApiSignature", "genericParameters", "semantic"])
            (if (symbol.headerSpelling.trimAscii().isEmpty()) { "missing" } else { "available" }, node)
        case "parameters" =>
            let node = queryCopyCapturedFields(raw, ["parameters"])
            let tags = queryCapturedTags(raw, "parameters")
            let parameters = node.get("parameters").getOrThrow().asArray()
            node.put("parameters", queryDisplayPayloads(parameters, symbol.kind, "name",
                documentation: symbol.documentation))
            node.put("documentationTags", queryDisplayPayloads(tags, symbol.kind, "subject"))
            (if (!symbol.parameters.isEmpty() || tags.size() > 0) { "available" } else { "missing" }, node)
        case "returns" =>
            let node = queryCopyCapturedFields(raw, ["returnType"])
            let tags = queryCapturedTags(raw, "returns")
            node.put("documentationTags", tags)
            (if (symbol.returnType.isSome() || tags.size() > 0) { "available" } else { "missing" }, node)
        case "contracts" | "examples" =>
            let tags = queryCapturedTags(raw, name)
            (if (tags.size() > 0) { "available" } else { "missing" }, tags)
        case "description" => queryCapturedDescription(raw, symbol)
        case "relations" =>
            let value = queryCapturedRelations(input, symbol)
            let references = queryCapturedTags(raw, "relations")
            value.put("documentationReferences", references)
            let any = symbol.ownerId.isSome() || !symbol.typeRelationships.isEmpty() ||
                !symbol.symbolRelationships.isEmpty() || input.importContexts.size() > 0 || references.size() > 0
            (if (any) { "available" } else { "missing" }, value)
        case "source" => ("available", querySymbolSource(input, symbol))
        case "diagnostics" => queryCapturedDiagnostics(input, symbol.id)
        case "validation" | "diff" =>
            let kind = if (name == "validation") { "validation" } else { "api-diff" }
            let report = queryEvidenceReport(input, kind)
            let state = match (queryString(report, "state")) {
                case "attached" => "available"
                case "not_attached" => "missing"
                case _ => "unavailable"
            }
            (state, report)
        case _ => ("missing", JsonNode.nullValue)
    }
}

// Project only the ordinal and its captured prose. The snapshot and the rest
// of each record (including field identity) remain untouched.
private func queryDisplayPayloads(captured: JsonArray, kind: String, field: String,
    documentation!: ?query_model.DocComment = None): JsonArray {
    if (!query_model.positionalPayloadKind(kind) || captured.size() == 0) { return captured }
    let values = JsonArray()
    for (index in 0..captured.size()) {
        let item = captured[index].asObject()
        let name = queryString(item, field)
        let display = query_model.parameterDisplayName(kind, name)
        if (display == name) {
            values.add(item)
            continue
        }
        let projected = JsonObject()
        let prose = if (item.get("documentation").getOrDefault({ => JsonNode.nullValue }).isNull) {
            documentation.flatMap({ doc => query_model.findParameterTag(kind, doc.tags, name) })
        } else { None<query_model.DocTag> }
        for (position in 0..item.size()) {
            let key = item.nameAt(position)
            let value = match (key) {
                case _ where key == field => JsonNode.string(display)
                case "documentation" =>
                    match (prose) {
                        case Some(tag) where tag.translationState.isEmpty() || !tag.description.isEmpty() =>
                            JsonNode.string(tag.description)
                        case _ => item.valueAt(position)
                    }
                case _ => item.valueAt(position)
            }
            projected.put(key, value)
        }
        values.add(projected)
    }
    values
}

private func queryCopyCapturedFields(raw: JsonObject, fields: Array<String>): JsonObject {
    let node = JsonNode.object()
    for (field in fields) {
        node.put(field, raw.get(field).getOrDefault({ => JsonNode.nullValue }))
    }
    node
}

private func queryCapturedTags(raw: JsonObject, section: String): JsonArray {
    let values = JsonNode.array()
    let comment = raw.get("documentation").getOrDefault({ => JsonNode.nullValue })
    if (comment.isNull) { return values }
    let tags = comment.asObject().get("tags").getOrDefault({ => JsonNode.array() }).asArray()
    for (index in 0..tags.size()) {
        let tag = tags[index].asObject()
        let name = queryString(tag, "name")
        let selected = match (section) {
            case "parameters" => name == "param"
            case "returns" => name == "return" || name == "returns"
            case "contracts" => reading_render.isCallContractTag(name)
            case "examples" => name == "example"
            case "relations" => name == "see" ||
                !tag.get("navigation").getOrDefault({ => JsonNode.nullValue }).isNull
            case _ => false
        }
        if (selected) { values.add(tag) }
    }
    values
}

private func queryCapturedDescription(raw: JsonObject, symbol: query_model.SymbolDoc): (String, JsonNode) {
    let comment = raw.get("documentation").getOrDefault({ => JsonNode.nullValue })
    if (comment.isNull) { return ("missing", JsonNode.nullValue) }
    // The query contract exposes the full field and tree, not the compact Doc IR record.
    let captured = if (comment.asObject().contains("plainSummary")) {
        let out = StringBuilder()
        appendExpandedComment(out, symbol.documentation.getOrThrow())
        querySnapshotJson(out.toString())
    } else { comment.asObject() }
    let node = queryCopyCapturedFields(captured,
        ["summary", "description", "markdown", "defaultLanguage"])
    let localized = JsonNode.array()
    let texts = captured.get("localizedTexts").getOrDefault({ => JsonNode.array() }).asArray()
    for (index in 0..texts.size()) {
        let kind = queryString(texts[index].asObject(), "kind")
        if (kind == "summary" || kind == "description" ||
            query_model.isAdmonitionLevel(kind)) { localized.add(texts[index]) }
    }
    node.put("localizedTexts", localized)
    let documentationTags = JsonNode.array()
    var hasAdmonitionBody = false
    let tags = captured.get("tags").getOrDefault({ => JsonNode.array() }).asArray()
    for (index in 0..tags.size()) {
        let tag = tags[index].asObject()
        let name = queryString(tag, "name")
        if (!query_model.isAdmonitionLevel(name)) { continue }
        documentationTags.add(tags[index])
        if (!queryString(tag, "description").trimAscii().isEmpty()) {
            hasAdmonitionBody = true
        }
        let markdown = tag.get("descriptionMarkdown").getOrDefault({ => JsonNode.nullValue })
        if (!markdown.isNull) {
            let children = markdown.asObject().get("children").getOrDefault({ => JsonNode.array() })
            if (children.asArray().size() > 0) { hasAdmonitionBody = true }
        }
    }
    node.put("documentationTags", documentationTags)
    var available = !queryString(captured, "summary").trimAscii().isEmpty() ||
        !queryString(captured, "description").trimAscii().isEmpty() || hasAdmonitionBody
    if (let Some(markdown) <- captured.get("markdown")) {
        if (!markdown.isNull) {
            let children = markdown.asObject().get("children")
            if (let Some(values) <- children) { available = available || values.asArray().size() > 0 }
        }
    }
    if (available) { ("available", node) } else { ("missing", JsonNode.nullValue) }
}

private func queryCapturedDiagnostics(input: QuerySnapshotInput, symbolId: String): (String, JsonNode) {
    let values = JsonNode.array()
    let diagnostics = input.raw.get("diagnostics").getOrDefault({ => JsonNode.array() }).asArray()
    for (index in 0..diagnostics.size()) {
        let diagnostic = diagnostics[index].asObject()
        if (queryString(diagnostic, "symbolId") != symbolId) { continue }
        if (diagnostic.contains("path")) {
            let out = StringBuilder()
            appendDiagnostic(out, input.documentation.diagnostics[index])
            values.add(querySnapshotJson(out.toString()))
        } else { values.add(diagnostic) }
    }
    (if (values.size() > 0) { "available" } else { "missing" }, values)
}
