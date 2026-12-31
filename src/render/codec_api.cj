package cjdoc.render

import cjdoc.model as api_model
import cjdoc.render.codec as encoding_codec

public import cjdoc.render.codec.{
    decodeDocIr, encodeDocIr, escapeJsonString, validateDocumentationArtifactJson, validateDocumentationSet}

public import cjdoc.render.search.searchTextExcerpt
public import cjdoc.render.html.{
    HtmlFontOptions, attachReportEvidence, escapeStandaloneHtml, isValidHtmlFontFamilyList,
    renderStandaloneMarkdownHtml, standaloneMarkdownFragment}
public import cjdoc.render.publication.{SourceReference, sourceReferenceJson, projectPublicationDocumentation,
    projectDocumentationLanguage}
public import cjdoc.render.agent.{
    DocumentationReadSnapshot, DocumentationReportAttachment, DocumentationStore, DocumentationStoreManifest,
    documentationSnapshotId, renderAgentReadableArtifacts}
protected func flatDocIrEncodingBudgetFailure(documentation: api_model.DocumentationSet,
    maxDocumentBytes!: Int64 = api_model.DOC_IR_MAX_JSON_DOCUMENT_BYTES): ?String {
    encoding_codec.docIrEncodingBudgetFailure(documentation, maxDocumentBytes)
}

protected func encodeDocIrWithoutHighlights(documentation: api_model.DocumentationSet,
    maxDocumentBytes!: Int64 = api_model.DOC_IR_MAX_JSON_DOCUMENT_BYTES): String {
    encoding_codec.encodeDocIrWithoutHighlights(documentation, maxDocumentBytes: maxDocumentBytes)
}

private func markdownCodeHighlightCount(node: api_model.MarkdownNode): Int64 {
    var count: Int64 = 0
    if (let Some(metadata) <- node.metadata) {
        if (metadata.codeHighlight.isSome()) { count++ }
    }
    for (child in node.children) { count += markdownCodeHighlightCount(child) }
    count
}

private func docCommentCodeHighlightCount(comment: api_model.DocComment): Int64 {
    var count = markdownCodeHighlightCount(comment.markdown)
    for (tag in comment.tags) {
        if (let Some(description) <- tag.descriptionMarkdown) {
            count += markdownCodeHighlightCount(description)
        }
        if (let Some(example) <- tag.exampleMarkdown) { count += markdownCodeHighlightCount(example) }
    }
    for (text in comment.localizedTexts) { count += markdownCodeHighlightCount(text.markdown) }
    count
}

protected func flatDocIrFallbackDiagnostic(documentation: api_model.DocumentationSet,
    reason: String): api_model.Diagnostic {
    var omittedSignatures: Int64 = 0
    var omittedCodeBlocks: Int64 = 0
    for (declaration in documentation.declarations) {
        if (declaration.signatureHighlight.isSome()) { omittedSignatures++ }
        if (let Some(comment) <- declaration.documentation) {
            omittedCodeBlocks += docCommentCodeHighlightCount(comment)
        }
    }
    for (page in documentation.pages) { omittedCodeBlocks += markdownCodeHighlightCount(page.markdown) }
    api_model.Diagnostic("warning", "CJDOC3028",
        "flat Doc IR output exceeded its codec budget (${reason}); omitted ${omittedSignatures} signature " +
            "highlights and ${omittedCodeBlocks} code-block highlights; code text and declarations were preserved")
}
