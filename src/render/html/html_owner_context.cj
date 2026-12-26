protected package cjdoc.render.html

import cjdoc.render.routes.{symbolAnchor, label}
import cjdoc.model.*
import std.collection.*

protected func visibleOwnerChain(index: HashMap<String, SymbolDoc>,
    symbol: SymbolDoc): ArrayList<SymbolDoc> {
    let owners = ArrayList<SymbolDoc>()
    if (symbol.ownerId.isNone()) { return owners }
    let visited = HashSet<String>()
    let _ = visited.add(symbol.id)
    var current = symbol.ownerId
    while (let Some(ownerId) <- current) {
        if (!visited.add(ownerId)) { break }
        match (findSymbol(index, ownerId)) {
            case Some(owner) => owners.add(owner); current = owner.ownerId
            case None => current = None
        }
    }
    owners
}

internal func appendOwnerBreadcrumbs(w: HtmlWriter, projection: RenderProjection,
    owners: ArrayList<SymbolDoc>, rootPrefix: String, locale: String): Unit {
    var position = owners.size
    while (position > 0) {
        position--
        let owner = owners[position]
        w.element("li", [htmlClass("cj-breadcrumbs__item")], { item =>
            item.open("a", attrs: [htmlHref(SafeUrl.siteRoute(
                projection.publicSymbolHref(rootPrefix, owner.id)))])
            item.textElement("code", readerSymbolTitle(owner, locale))
            item.close("a")
        })
    }
}

private func appendOwnerContextSource(w: HtmlWriter,
    projection: RenderProjection, source: SymbolDoc,
    assetLookup: HashMap<String, String>, rootPrefix: String, locale: String,
    contextRole: String): Unit {
    let sourcePrefix = "owner-context-${contractFingerprint(source.id)}"
    let sourceFieldNamespace = sourcePrefix + ":"
    let headingId = "${sourcePrefix}-heading"
    let targetContext = contextRole == "extension-target"
    let headingLevel = if (targetContext) { 4 } else { 3 }
    let headingTag = "h${headingLevel}"
    w.open("section", attrs: [htmlClass("cj-owner-context__source"),
        htmlAttr("data-cjdoc-owner-context-source", source.id),
        htmlAttr("data-context-role", contextRole)])
    w.open(headingTag, attrs: [htmlAttr("id", headingId),
        htmlClass("cj-owner-context__heading")])
    if (targetContext) {
        w.text(label(locale, "Resolved extension target: ", "已解析的扩展目标："))
    }
    w.open("a", attrs: [htmlHref(SafeUrl.siteRoute(projection.publicSymbolHref(rootPrefix, source.id)))])
    w.textElement("code", readerSymbolTitle(source, locale))
    w.close("a")
    w.close(headingTag)
    w.textElement("p", ownerContextResponsibilityNote(targetContext, locale),
        attrs: [htmlClass("cj-owner-context__provenance")])
    if (!targetContext && source.kind == "extend" && !source.headerSpelling.trimAscii().isEmpty()) {
        w.element("div", [htmlClass("cj-owner-context__signature")], { signature =>
            signature.textElement("p", label(locale, "Extension declaration", "扩展声明"))
            signature.open("pre", attrs: [htmlClass("cj-signature")])
            signature.textElement("code", source.headerSpelling.trimAscii())
            signature.close("pre")
        })
    }
    appendOwnerContextDocumentation(w, source, assetLookup, rootPrefix, locale, targetContext,
        sourceFieldNamespace, headingLevel + 1)
    w.close("section")
}

private func ownerContextResponsibilityNote(targetContext: Bool, locale: String): String {
    if (targetContext) {
        return label(locale,
            "Shared from the resolved target type; not an additional guarantee specific to this extension member.",
            "以下说明来自已解析的目标类型，并非为当前扩展成员单独补充的保证。")
    }
    label(locale,
        "Shared from the enclosing declaration; not an additional guarantee specific to this member.",
        "以下说明来自所属声明，并非为当前成员单独补充的保证。")
}

private func appendOwnerContextDocumentation(w: HtmlWriter, source: SymbolDoc,
    assetLookup: HashMap<String, String>, rootPrefix: String, locale: String,
    targetContext: Bool, sourceFieldNamespace: String, sectionLevel: Int64): Unit {
    match (source.documentation) {
        case Some(comment) =>
            let markdownContext = markdownHtmlContext(comment, source, sectionLevel, locale: locale,
                fieldAnchorNamespace: sourceFieldNamespace)
            appendSummaryHtml(w, comment, source, assetLookup, rootPrefix,
                locale: locale, context: Some(markdownContext))
            appendDocumentationIntroductionHtml(w, source, rootPrefix,
                assetLookup, sectionLevel, locale, context: Some(markdownContext))
            appendDocumentationContractsHtml(w, comment, locale, symbolAnchor(source),
                assetLookup: assetLookup, rootPrefix: rootPrefix,
                markdownContext: markdownContext, headingLevel: sectionLevel)
        case None =>
            w.textElement("p", ownerContextMissingText(targetContext, locale),
                attrs: [htmlClass("cj-empty cj-owner-context__empty")])
    }
}

private func ownerContextMissingText(targetContext: Bool, locale: String): String {
    if (targetContext) {
        return label(locale, "No documentation is available for this resolved target type.",
            "此已解析目标类型暂无文档。")
    }
    label(locale,
        "The enclosing declaration has no documentation yet; verify usage requirements against the source.",
        "所属声明暂无文档，使用约束请结合源码确认。")
}

protected func appendOwnerDocumentationContext(w: HtmlWriter,
    projection: RenderProjection, symbol: SymbolDoc, owners: ArrayList<SymbolDoc>,
    assetLookup: HashMap<String, String>, rootPrefix: String, locale: String): Unit {
    if (owners.isEmpty()) { return }
    w.open("section", attrs: [htmlClass("cj-owner-context"), htmlFlag("data-cjdoc-owner-context")])
    w.textElement("h2", label(locale, "From enclosing declaration",
        "所属声明说明"), attrs: [htmlClass("cj-owner-context__title"),
        htmlAttr("id", "owner-context-heading")])
    w.open("ol", attrs: [htmlClass("cj-owner-context__list")])
    let sourceIds = HashSet<String>()
    let _ = sourceIds.add(symbol.id)
    var position = owners.size
    while (position > 0) {
        position--
        let owner = owners[position]
        if (!sourceIds.add(owner.id)) { continue }
        w.open("li", attrs: [htmlClass("cj-owner-context__item")])
        appendOwnerContextSource(w, projection, owner, assetLookup, rootPrefix, locale, "owner")
        appendOwnerExtensionTargets(w, projection, owner, sourceIds, assetLookup, rootPrefix, locale)
        w.close("li")
    }
    w.close("ol")
    w.close("section")
}

private func appendOwnerExtensionTargets(w: HtmlWriter, projection: RenderProjection,
    owner: SymbolDoc, sourceIds: HashSet<String>, assetLookup: HashMap<String, String>,
    rootPrefix: String, locale: String): Unit {
    if (owner.kind != "extend") { return }
    for (relationship in owner.symbolRelationships) {
        if (relationship.kind != "extensionTarget" || relationship.state != "resolved") { continue }
        match (relationship.targetSymbolId) {
            case Some(targetId) => match (projection.visibleIndex.get(targetId)) {
                case Some(target) =>
                    if (sourceIds.add(target.id)) {
                        appendOwnerContextSource(w, projection, target,
                            assetLookup, rootPrefix, locale, "extension-target")
                    }
                case None => ()
            }
            case None => ()
        }
    }
}
