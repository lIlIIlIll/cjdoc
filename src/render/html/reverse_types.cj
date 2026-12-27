protected package cjdoc.render.html

import cjdoc.model.*
import cjdoc.render.foundation.{RenderTextBuffer, appendMarkdownCodeSpan}
import cjdoc.render.markdown.{markdownCanonicalSymbolDestination, markdownRelativeDestination, markdownTargetPagePath}
import cjdoc.render.publication.{isReverseTypeKind, isTypeDeclaration}
import cjdoc.render.reading.genericTypeDisplaySpelling
import cjdoc.render.routes.{label, symbolAnchor}
import std.collection.*

protected func isReverseTypeRelationship(symbol: SymbolDoc, relation: SymbolRelationship): Bool {
    isReverseTypeKind(relation.kind) &&
        (relation.state == "resolved" || relation.state == "partial") && isTypeDeclaration(symbol)
}

private func reverseTypeTitle(kind: String, locale: String): String {
    match (kind) {
        case "implementedBy" => label(locale, "Implementors", "已知实现者")
        case "subType" => label(locale, "Subtypes", "子类型")
        case _ => label(locale, "Extensions", "扩展")
    }
}

// Filter before counting. A partial edge without an identity is text only;
// never try to recover its link or module by matching a display name.
private class ReverseTypeRow {
    let target: ?SymbolDoc
    let name: String
    let detail: String

    init(projection: RenderProjection, relation: SymbolRelationship, target: ?SymbolDoc, locale: String) {
        this.target = target
        let state = htmlStateLabel(relation.state, locale)
        if (let Some(symbol) <- target) {
            let prefix = if (symbol.kind == "extend" && relation.kind == "implementedBy") { "extend " } else { "" }
            name = prefix + readerQualifiedName(symbol)
            let module = findProjectedModule(projection, symbol.moduleId).getOrThrow()
            detail = label(locale, "Module: ", "模块：") + module.name + " · " + state
        } else {
            name = genericTypeDisplaySpelling(relation.targetDisplay)
            detail = state
        }
    }
}

private func forEachReverseTypeGroup(projection: RenderProjection, symbol: SymbolDoc, locale: String,
    emit: (String, ArrayList<ReverseTypeRow>) -> Unit): Unit {
    if (symbol.symbolRelationships.isEmpty() || !isTypeDeclaration(symbol)) { return }
    let rows = ArrayList<ReverseTypeRow>()
    for (kind in ["implementedBy", "subType", "extendedBy"]) {
        for (relation in symbol.symbolRelationships where relation.kind == kind &&
            isReverseTypeRelationship(symbol, relation)) {
            let target = relation.targetSymbolId.flatMap({ id => projection.visibleIndex.get(id) })
            if (relation.targetSymbolId.isSome() && target.isNone()) { continue }
            rows.add(ReverseTypeRow(projection, relation, target, locale))
        }
        if (!rows.isEmpty()) {
            emit(reverseTypeTitle(kind, locale), rows)
            rows.clear()
        }
    }
}

internal func appendReverseTypesHtml(w: HtmlWriter, projection: RenderProjection, symbol: SymbolDoc,
    rootPrefix: String, locale: String): Unit {
    forEachReverseTypeGroup(projection, symbol, locale, { title, rows =>
        let css = htmlClass("cj-reverse-types cj-disclosure")
        w.open("details", attrs: if (rows.size == 1) { [css, htmlFlag("open")] } else { [css] })
        w.textElement("summary", "${title} · ${rows.size}", attrs: [htmlClass("cj-disclosure__summary")])
        w.open("ul")
        for (row in rows) {
            w.open("li")
            if (let Some(target) <- row.target) {
                w.open("a", attrs: [htmlHref(SafeUrl.siteRoute(projection.publicSymbolHref(rootPrefix, target.id)))])
                w.textElement("code", row.name)
                w.close("a")
            } else { w.textElement("code", row.name) }
            w.text(" ")
            w.textElement("span", row.detail)
            w.close("li")
        }
        w.close("ul")
        w.close("details")
        w.newline()
    })
}

protected func appendReverseTypesMarkdown(out: RenderTextBuffer, projection: RenderProjection,
    symbol: SymbolDoc, pagePath: String, locale: String, canonicalHtml!: Bool = false): Unit {
    forEachReverseTypeGroup(projection, symbol, locale, { title, rows =>
        out.append(if (canonicalHtml) { "### " } else { "## " })
        out.append("${title}\n\n")
        let collapsible = !canonicalHtml && rows.size > 1
        if (collapsible) {
            out.append("<details open><summary>${rows.size}${label(locale, " entries", " 项")}</summary>\n\n")
        }
        for (row in rows) {
            let destination = row.target.flatMap({ target =>
                if (canonicalHtml) {
                    markdownCanonicalSymbolDestination(target.id, pagePath, projection.apiRoutes.getOrThrow())
                } else {
                    let page = markdownTargetPagePath(target, projection.visibleIndex)
                    Some(markdownRelativeDestination(page, pagePath) + "#" + symbolAnchor(target))
                }
            })
            out.append("- ")
            if (destination.isSome()) { out.append("[") }
            appendMarkdownCodeSpan(out, row.name)
            if (let Some(href) <- destination) { out.append("](${href})") }
            out.append(" · ")
            appendMarkdownCodeSpan(out, row.detail)
            out.append("\n")
        }
        if (collapsible) { out.append("\n</details>\n") }
        out.append("\n")
    })
}
