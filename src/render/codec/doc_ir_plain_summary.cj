protected package cjdoc.render.codec

import cjdoc.model.*
import yjson.*

// A plain summary has one fixed AST. No Markdown parsing or language selection
// takes place on replay; the field and the optional reading tag share that tree.
private func plainNode(node: MarkdownNode, kind: String, literal: String, children: Int64): Bool {
    node.kind == kind && node.literal == literal && node.source.isNone() &&
        node.metadata.isNone() && node.children.size == children
}

private func plainSummaryTree(root: MarkdownNode, summary: String): Bool {
    plainNode(root, "document", "", 1) && plainNode(root.children[0], "paragraph", "", 1) &&
        plainNode(root.children[0].children[0], "text", summary, 0)
}

internal func isPlainSummary(comment: DocComment): Bool {
    if (comment.localizedTexts.size != 1 || comment.tags.size > 1 || comment.defaultLanguage.isNone() ||
        comment.localizationScope != "all" || !comment.description.isEmpty() || comment.summary.isEmpty() ||
        !plainSummaryTree(comment.markdown, comment.summary)) { return false }
    let field = comment.localizedTexts[0]
    if (field.source.isNone() || field.kind != "summary" || !field.subject.isEmpty() || field.language != comment.defaultLanguage ||
        field.text != comment.summary || field.state != "valid" || field.referenceState != "unavailable" ||
        field.targetSymbolId.isSome() || !field.directives.isEmpty() || field.navigation.isSome() ||
        field.entryId.isSome() || !plainSummaryTree(field.markdown, comment.summary)) { return false }
    if (comment.tags.isEmpty()) { return true }
    let tag = comment.tags[0]
    tag.name == "summary" && tag.subject.isEmpty() && tag.description == comment.summary &&
        tag.referenceState == "unavailable" && tag.targetSymbolId.isNone() && tag.directives.isEmpty() &&
        tag.exampleMarkdown.isNone() && tag.contentLanguage == field.language && tag.fieldId == field.fieldId &&
        (tag.translationState == "complete" || tag.translationState == "fallback") &&
        tag.navigation.isNone() && tag.entryId.isNone() && tag.source.isNone() &&
        tag.descriptionMarkdown.isSome() && plainSummaryTree(tag.descriptionMarkdown.getOrThrow(), comment.summary)
}

internal func appendPlainSummary(out: StringBuilder, comment: DocComment): Unit {
    let field = comment.localizedTexts[0]
    out.append("{\"rawText\":${escapeJsonString(comment.rawText)},\"plainSummary\":${escapeJsonString(comment.summary)},")
    out.append("\"defaultLanguage\":${nullableString(comment.defaultLanguage)},\"fieldId\":${escapeJsonString(field.fieldId)},")
    appendFlatRange(out, field.source.getOrThrow())
    out.append(",\"translationState\":")
    out.append(if (comment.tags.isEmpty()) { "null" } else { escapeJsonString(comment.tags[0].translationState) })
    out.append("}")
}

internal func consumePlainSummary(comment: DocComment, path: String, depth: Int64, budget: DocIrEncodingBudget): Unit {
    let field = comment.localizedTexts[0]
    let range = field.source.getOrThrow()
    // 162 fixed bytes plus at most 10 for translationState (null, "complete" or "fallback").
    budget.consumeObject(path, depth: depth, fields: 12,
        compactBytes: 172 + positionNumberBytes(range.start) + positionNumberBytes(range.end))
    budget.consumeString(comment.rawText, path + ".rawText")
    budget.consumeString(comment.summary, path + ".plainSummary")
    budget.consumeOptionalString(comment.defaultLanguage, path + ".defaultLanguage")
    budget.consumeString(field.fieldId, path + ".fieldId")
    budget.consumeString(range.path, path + ".path")
    // Charge the complete expanded document, paragraph and text, including both edges.
    budget.consumeMarkdownShape(1, path)
    budget.consumeMarkdownShape(1, path)
    budget.consumeMarkdownShape(0, path)
}

internal func decodePlainSummary(node: JsonNode, path: String): DocComment {
    let record = strictObject(node, path, ["rawText", "plainSummary", "defaultLanguage", "fieldId", "translationState",
        "path", "startLine", "startColumn", "startByte", "endLine", "endColumn", "endByte"])
    let summary = stringAt(record, "plainSummary", path)
    let language = Some(stringAt(record, "defaultLanguage", path))
    let id = stringAt(record, "fieldId", path)
    let tree = MarkdownNode("document", children: [MarkdownNode("paragraph", children: [
        MarkdownNode("text", literal: summary)])])
    let field = DocumentationText(id, "summary", "", language, summary, tree,
        source: Some(decodeFlatRange(record, path)))
    let tags: Array<DocTag> = match (nullableStringAt(record, "translationState", path)) {
        case None => []
        case Some(state) => [DocTag("summary", "", summary, contentLanguage: language,
            translationState: state, fieldId: id, descriptionMarkdown: Some(tree))]
    }
    DocComment(stringAt(record, "rawText", path), summary, "", tree, tags: tags,
        defaultLanguage: language, localizedTexts: [field])
}
