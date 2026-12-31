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
