protected package cjdoc.render.html

import cjdoc.model.*
import cjdoc.render.reading.{ApiOrderOptions, ApiReadingSection, apiOrderMemberScope,
    apiOrderPlan, enumDeclarationBlockLines, typeDeclarationBlockLines}
import cjdoc.render.routes.{label, routeKey}
import std.collection.*

// Historical anchors stay stable when a configured order splits one category:
// several configured sections may map to one legacy anchor.
protected func apiPackageSectionAnchor(id: String): String {
    if (["class", "exception", "exception-class", "error-class"].contains(id)) { return "classes" }
    if (id == "struct") { return "structs" }
    if (id == "interface") { return "interfaces" }
    if (id == "enum") { return "enums" }
    if (id == "type-alias") { return "aliases" }
    if (id == "function" || id == "method" || id == "static-method" ||
        id == "instance-method" || id == "operator") { return "functions" }
    if (id == "macro") { return "macros" }
    if (id == "variable" || id == "const" || id == "let" || id == "var" ||
        id == "unknown-variable") { return "variables" }
    if (id == "property") { return "properties" }
    if (id == "extension") { return "extensions" }
    "others"
}

private func configuredMemberAnchor(id: String): String {
    match (id) {
        case "field" | "static-field" | "instance-field" => "variables"
        case "property" | "static-property" | "instance-property" => "properties"
        case "method" | "static-method" | "instance-method" => "functions"
        case "constructor" | "const-constructor" | "primary-constructor" => "constructors"
        case "enum-case" => "enum-cases"
        case "other" => "other-members"
        case _ => id
    }
}

/** The projection's installed ordering. HTML holds the field; Markdown asks. */
protected func apiOrderFor(projection: RenderProjection): ApiOrderOptions {
    projection.apiOrder
}

/** Visible top-level declarations in the configured package order. */
protected func configuredPackageSections(projection: RenderProjection,
    moduleId: String, packageName: String): ArrayList<ApiReadingSection> {
    match (projection.topLevelByPackage.get(routeKey(moduleId, packageName))) {
        case Some(symbols) => match (apiOrderPlan(projection.apiOrder, "package")) {
            case Some(plan) => plan.partition(symbols, projection.visibleIndex)
            case None => ArrayList<ApiReadingSection>()
        }
        case None => ArrayList<ApiReadingSection>()
    }
}

/** Visible members of one type in the configured section order. */
protected func configuredMemberSections(projection: RenderProjection,
    owner: SymbolDoc): ArrayList<ApiReadingSection> {
    let scope = apiOrderMemberScope(owner)
    if (scope.isEmpty()) { return ArrayList<ApiReadingSection>() }
    let symbols = ArrayList<SymbolDoc>()
    for (entry in projection.members(owner).entries) { symbols.add(entry.symbol) }
    if (symbols.isEmpty()) { return ArrayList<ApiReadingSection>() }
    match (apiOrderPlan(projection.apiOrder, scope)) {
        case Some(plan) => plan.partition(symbols, projection.visibleIndex,
            extensionAsSection: true)
        case None => ArrayList<ApiReadingSection>()
    }
}

/**
 * Configured member emission. Sections come from the shared reading plan, so
 * the HTML body, outline and Markdown share one order. Every visible member is
 * emitted exactly once: a member the plan cannot classify falls into "other",
 * never disappearing from the page.
 */
protected func appendConfiguredMemberBrowser(w: HtmlWriter, documentation: DocumentationSet,
    projection: RenderProjection, index: HashMap<String, SymbolDoc>, symbol: SymbolDoc,
    assetLookup: HashMap<String, String>, typeLinkIndex: HtmlTypeLinkIndex,
    rootPrefix: String, locale: String): Unit {
    let entries = projection.members(symbol).entries
    let sections = configuredMemberSections(projection, symbol)
    if (sections.isEmpty()) { return }
    let entriesById = HashMap<String, HtmlMemberEntry>()
    for (entry in entries) { entriesById[entry.symbol.id] = entry }
    let ordered = ArrayList<(String, String, ArrayList<HtmlMemberEntry>)>()
    var total: Int64 = 0
    for (section in sections) {
        let group = ArrayList<HtmlMemberEntry>()
        for (member in section.symbols) {
            match (entriesById.get(member.id)) {
                case Some(entry) => group.add(entry)
                case None => ()
            }
        }
        if (group.isEmpty()) { continue }
        ordered.add((section.id, section.title(locale), group))
        total += group.size
    }
    if (total == 0) { return }
    let browserClass = if (total > LARGE_MEMBER_BROWSER_ROWS) {
        "cj-members cj-members--large"
    } else { "cj-members" }
    w.open("section", attrs: [htmlClass(browserClass), htmlFlag("data-cjdoc-member-browser"),
        htmlAttr("aria-label", label(locale, "Members", "成员"))])
    let emitted = HashSet<String>()
    var first = true
    for ((id, title, group) in ordered) {
        let legacy = configuredMemberAnchor(id)
        let anchor = if (first) {
            let _ = emitted.add(legacy)
            "members"
        } else if (emitted.add(legacy)) {
            "configured-" + legacy
        } else {
            "configured-members-" + id
        }
        first = false
        appendMemberSection(w, documentation, projection, index, group, title,
            assetLookup, typeLinkIndex, locale, DeclarationGroupLayout(true, 2, 2),
            anchor, rootPrefix)
    }
    w.close("section")
    w.newline()
}

/**
 * Configured declaration block for an enum: the captured header plus sorted,
 * complete case fragments. Only used when the scope's plan is installed; the
 * default path keeps rendering the captured header alone.
 */
protected func appendConfiguredDeclarationBlock(w: HtmlWriter, projection: RenderProjection,
    symbol: SymbolDoc, typeLinkIndex: HtmlTypeLinkIndex, rootPrefix: String,
    locale: String): Bool {
    let lines = configuredDeclarationBlockLines(symbol, projection)
    if (lines.isEmpty()) { return false }
    let source = joinedLines(lines, 0)
    // The header keeps its normal linked/highlighted rendering; only the case
    // list and closing brace are added, so type links and highlighting are not
    // traded away for the extra lines.
    var tail = "\n" + joinedLines(lines, 1)
    w.open("pre", attrs: [htmlClass("cj-signature"),
        htmlAttr("aria-label", label(locale, "Signature", "签名"))])
    w.open("code", attrs: [codeSourceAttr(source)])
    // `headerSpelling` stops before the body, so the opening brace belongs to
    // this block, not to the linked header text.
    appendLinkedSignatureHtml(w, symbol, typeLinkIndex, rootPrefix)
    w.text(" {")
    w.text(tail)
    w.close("code")
    w.close("pre")
    w.newline()
    true
}

/** Complete declaration lines for a type, or empty when it must stay as captured. */
protected func configuredDeclarationBlockLines(symbol: SymbolDoc,
    projection: RenderProjection): ArrayList<String> {
    // `membersByOwner` groups direct children once during projection
    // construction; rescanning the whole inventory per type would be
    // O(types x symbols) on a large corpus.
    let children = projection.membersByOwner.get(symbol.id).getOrDefault(
        { => ArrayList<SymbolDoc>() })
    match (symbol.kind) {
        case "enum" => return enumDeclarationBlockLines(symbol, children)
        case "class" | "interface" | "extend" =>
            return typeDeclarationBlockLines(symbol, children, projection.visibleIndex)
        case _ => ()
    }
    ArrayList<String>()
}

private func joinedLines(lines: ArrayList<String>, from: Int64): String {
    let builder = StringBuilder()
    var index = from
    while (index < lines.size) {
        if (index > from) { builder.append("\n") }
        builder.append(lines[index])
        index++
    }
    builder.toString()
}

/**
 * Whether this symbol's declaration block expands to its members. Completing a
 * declaration block is a standard-library presentation profile rule, not part
 * of any single section's order: a custom `members.*` scope reorders sections
 * without rewriting what the declaration block contains.
 */
protected func apiOrderExpandsDeclarationBlock(projection: RenderProjection,
    symbol: SymbolDoc): Bool {
    projection.apiOrder.usesStandardLibraryProfile() &&
        projection.apiOrder.has(apiOrderMemberScope(symbol))
}
