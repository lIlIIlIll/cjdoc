protected package cjdoc.render.html

import cjdoc.render.reading.contentLanguageLabel
import cjdoc.render.routes.uiLanguage
import cjdoc.model.*
import std.collection.*

internal func appendUiFallback(w: HtmlWriter, locale: String): Unit {
    let ui = uiLanguage(locale)
    if (ui == locale) { return }
    w.textElement("p", "The interface is shown in English because it is not available in ${locale}.",
        attrs: [htmlClass("cj-content-language"), htmlAttr("lang", ui),
            htmlAttr("data-cjdoc-ui-fallback", ui)])
}

internal func appendContentLanguageHtml(w: HtmlWriter, tag: DocTag, locale: String): Unit {
    if (tag.translationState.isEmpty()) { return }
    let text = if (tag.translationState == "unknown") { "" } else {
        contentLanguageLabel(tag, locale)
    }
    let attrs = ArrayList<HtmlAttr>([htmlClass("cj-content-language"),
        htmlAttr("data-translation-state", tag.translationState)])
    if (text.isEmpty()) { attrs.add(htmlFlag("hidden")) }
    if (let Some(value) <- tag.contentLanguage) { attrs.add(htmlAttr("lang", value)) }
    w.open("span", attrs: attrs.toArray())
    w.text(text)
    w.close("span")
}

internal func appendDocumentationTagHtml(w: HtmlWriter, tag: DocTag,
    locale: String, assets: HashMap<String, String>, rootPrefix: String,
    context: HtmlMarkdownContext): Unit {
    appendDocumentationTagHtml(w, tag, locale, assets, rootPrefix,
        headingBase: max(3, context.headingBase), fieldAnchorNamespace: context.fieldAnchorNamespace)
}

// An independently headed notice does not inherit the structured field floor.
internal func appendDocumentationTagHtml(w: HtmlWriter, tag: DocTag,
    locale: String, assets: HashMap<String, String>, rootPrefix: String,
    headingBase!: Int64, fieldAnchorNamespace!: String = ""): Unit {
    let fieldIdentity = if (fieldAnchorNamespace.isEmpty()) { tag.fieldId }
        else { fieldAnchorNamespace + tag.fieldId }
    if (!tag.fieldId.isEmpty()) {
        w.open("div", attrs: [htmlAttr("id", documentationFieldAnchor(fieldIdentity))])
    }
    appendContentLanguageHtml(w, tag, locale)
    if (let Some(language) <- tag.contentLanguage) {
        w.open("div", attrs: [htmlAttr("lang", language)])
    }
    appendDocumentationTagBodyHtml(w, tag, locale, assets, rootPrefix, headingBase, fieldIdentity)
    if (tag.contentLanguage.isSome()) { w.close("div") }
    if (!tag.fieldId.isEmpty()) { w.close("div") }
}

private func appendDocumentationTagBodyHtml(w: HtmlWriter, tag: DocTag, locale: String,
    assets: HashMap<String, String>, rootPrefix: String, headingBase: Int64,
    fieldIdentity: String): Unit {
    match (tag.descriptionMarkdown) {
        case Some(tree) =>
            if (!tag.description.trimAscii().isEmpty() &&
                !markdownTreeHasDescriptionContent(tree, assets)) {
                appendStructuredTextHtml(w, tag.description)
                return
            }
            let fieldContext = HtmlMarkdownContext(headingBase, locale: locale)
            collectMarkdownHeadings(tree, "field-" + contractFingerprint(
                fieldIdentity + tag.name + tag.subject),
                HashMap<String, Int64>(), fieldContext)
            // Field Markdown belongs to this row, not to the preceding row.
            let enclosingHeadingRanks = w.enterHeadingScope(headingBase)
            appendMarkdownNodeHtml(w, tree, assets, rootPrefix, fieldContext)
            w.leaveHeadingScope(enclosingHeadingRanks)
        case None => appendStructuredTextHtml(w, tag.description)
    }
}

protected func documentationFieldAnchor(fieldId: String): String { "doc-field-" + contractFingerprint(fieldId) }
