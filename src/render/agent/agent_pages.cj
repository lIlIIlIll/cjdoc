protected package cjdoc.render.agent

import cjdoc.render.routes.{
    agentDeclarationMarkdownPath, agentPackageJsonPath, agentPackageMarkdownPath, agentPageJsonPath,
    agentPageMarkdownPath}
import cjdoc.render.markdown.appendMarkdownNodeMarkdown
import cjdoc.render.html.{
    RenderProjection, appendCapturedPageBindingsMarkdown, appendGroupedDeclarationMarkdown,
    buildAssetLookup, capturedPageMarkdownWithoutMarkers, capturedPageSourceLinks,
    hasGroupedDeclarations, partitionDeclarationGroups, prepareDeclarationGroupAnchors, projectAssets}
import cjdoc.render.routes.{label, selectedDocumentationPages, pageRootPrefix}
import cjdoc.render.codec.{escapeJsonString, appendPackage, appendDocumentationPages}
import cjdoc.render.foundation.{
    RenderTextBuffer, RenderArtifactStore, appendEscapedMarkdownText, encodeMarkdownDestination}
import cjdoc.model.*
import std.collection.*

internal class AgentPageMarkdownProjection {
    let pages: Array<DocumentationPage>
    private let documentation: DocumentationSet
    private let locale: String
    private let assets: ArrayList<AssetDoc>
    private let rootAssets: HashMap<String, String>
    private let nestedAssets: HashMap<String, String>
    private let projection: RenderProjection

    init(documentation: DocumentationSet, projection: RenderProjection, locale: String) {
        this.documentation = documentation
        this.locale = locale
        this.projection = projection
        pages = selectedDocumentationPages(documentation, locale)
        assets = projectAssets(documentation, projection, pages: pages)
        rootAssets = buildAssetLookup(assets)
        nestedAssets = buildAssetLookup(assets, prefix: "../../")
    }

    func render(page: DocumentationPage, outputPath: String): String {
        let prefix = pageRootPrefix(outputPath)
        let lookup = if (prefix.isEmpty()) { rootAssets } else if (prefix == "../../") { nestedAssets }
            else { buildAssetLookup(assets, prefix: prefix) }
        let links = capturedPageSourceLinks(documentation, page, pages, outputPath: Some(outputPath))
        let (tree, _) = capturedPageMarkdownWithoutMarkers(page.markdown, page)
        let out = RenderTextBuffer()
        appendMarkdownNodeMarkdown(out, tree.getOrThrow(), lookup, 1, pagePath: outputPath,
            symbolIndex: Some(projection.visibleIndex), canonicalHtml: projection.apiRoutes, capturedLinks: Some(links))
        appendCapturedPageBindingsMarkdown(out, page, projection, locale,
            canonicalPagePath: Some(outputPath))
        out.append("\n\n" + label(locale, "Content language: ", "内容语言：") +
            page.language.getOrDefault({ => "unknown" }) + "\n")
        out.toString()
    }
}

private func agentPageEnvelope(context: DocumentationReadSnapshot, id: String, kind: String,
    moduleId: ?String, html: String, markdownPath: String, jsonPath: String,
    markdown: String, pageJson!: String = "null", packageJson!: String = "null"): String {
    let out = StringBuilder()
    out.append("{\"schemaVersion\":\"cjdoc.page/2\",\"id\":${escapeJsonString(id)},\"kind\":${escapeJsonString(kind)},\"scope\":")
    appendAgentReadingScope(out, context, moduleId)
    out.append(",\"page\":${pageJson},\"package\":${packageJson},\"representations\":{\"pathBase\":\"document-root\"," +
        "\"html\":${escapeJsonString(html)},\"markdown\":${escapeJsonString(markdownPath)},\"json\":${escapeJsonString(jsonPath)}}," +
        "\"markdown\":${escapeJsonString(markdown)}}\n")
    out.toString()
}

private func agentPackageMarkdown(context: DocumentationReadSnapshot, pkg: PackageDoc): String {
    let out = RenderTextBuffer()
    out.append("# Package ")
    appendEscapedMarkdownText(out, pkg.name)
    out.append("\n\nSnapshot: " + context.snapshotId + "\n\nThis is a declaration directory; each linked declaration is independently readable.\n\n")
    out.append("[Package HTML](" + encodeMarkdownDestination("../../" +
        context.projection.packageFile(pkg.moduleId, pkg.name)) + ")\n\n")
    let symbols = ArrayList<SymbolDoc>()
    for (symbol in context.projection.visibleSymbols where symbol.moduleId == pkg.moduleId && symbol.packageName == pkg.name) {
        symbols.add(symbol)
    }
    let groups = partitionDeclarationGroups(symbols, context.projection.catalog)
    let grouped = hasGroupedDeclarations(groups)
    if (grouped) { prepareDeclarationGroupAnchors(groups, pkg.moduleId, pkg.name, None) }
    for (group in groups) {
        if (grouped) { appendGroupedDeclarationMarkdown(out, group, "##", context.locale) }
        for (symbol in group.symbols) {
        out.append("- [")
        appendEscapedMarkdownText(out, symbol.qualifiedName)
        out.append("](" + encodeMarkdownDestination("../../" + context.projection.symbolFileHref(symbol.id)) + ") — [Markdown](" +
            encodeMarkdownDestination("../../" + agentDeclarationMarkdownPath(symbol)) + ")\n")
    }
    }
    out.toString()
}

// The ordinal belongs to this exact snapshot. Resolve it against the same
// visible lists as static publication; discovery never renders the body.
protected func readingResourceCount(context: DocumentationReadSnapshot): Int64 {
    1 + context.selectedPages().size + context.projection.packages.size + context.projection.visibleSymbols.size
}

protected func readingResource(context: DocumentationReadSnapshot, ordinal: Int64):
    (String, String, () -> String) {
    if (ordinal == 0) {
        return ("project", context.documentation.project.name, { => agentProjectMarkdown(context) })
    }
    let pages = context.selectedPages()
    if (ordinal <= pages.size) {
        let page = pages[ordinal - 1]
        return ("guides", page.title, { => context.renderPageMarkdown(page.id,
            pagePath: agentPageMarkdownPath(page)).getOrThrow() })
    }
    let packages = context.projection.packages
    let index = ordinal - 1 - pages.size
    if (index < packages.size) {
        let pkg = packages[index].source
        return ("packages", pkg.name, { => agentPackageMarkdown(context, pkg) })
    }
    let symbol = context.projection.visibleSymbols[index - packages.size]
    return ("symbols", symbol.qualifiedName, { => context.renderDeclarationMarkdown(symbol.id,
        pagePath: agentDeclarationMarkdownPath(symbol)).getOrThrow() })
}

private func agentProjectMarkdown(context: DocumentationReadSnapshot): String {
    "# " + context.documentation.project.name + "\n\nSnapshot: " + context.snapshotId +
        "\n\n- [API reference](../../index.html)\n- [Navigation and continuation](../../navigation-index.json)\n" +
        "- [Representations and machine data](../manifest.json)\n"
}

internal func appendAgentPageArtifacts(artifacts: RenderArtifactStore,
    context: DocumentationReadSnapshot): Unit {
    for (page in context.selectedPages()) {
        let markdownPath = agentPageMarkdownPath(page)
        let jsonPath = agentPageJsonPath(page)
        let markdown = context.renderPageMarkdown(page.id, pagePath: markdownPath).getOrThrow()
        let raw = StringBuilder()
        appendDocumentationPages(raw, ArrayList<DocumentationPage>([page]))
        let array = raw.toString()
        let _ = artifacts.addText("html/" + markdownPath, "text/markdown; charset=utf-8", markdown)
        let _ = artifacts.addText("html/" + jsonPath, "application/json",
            agentPageEnvelope(context, page.id, "concept", None, page.route, markdownPath, jsonPath,
                markdown, pageJson: array[1..array.size - 1]))
    }
    for (pkg in context.projection.packages) {
        let source = pkg.source
        let id = "cjdoc:package:${source.moduleId}:${source.name}"
        let markdownPath = agentPackageMarkdownPath(source.moduleId, source.name)
        let jsonPath = agentPackageJsonPath(source.moduleId, source.name)
        let markdown = agentPackageMarkdown(context, source)
        let raw = StringBuilder()
        appendPackage(raw, source, capturedSelectors: false)
        let _ = artifacts.addText("html/" + markdownPath, "text/markdown; charset=utf-8", markdown)
        let _ = artifacts.addText("html/" + jsonPath, "application/json",
            agentPageEnvelope(context, id, "package", Some(source.moduleId),
                context.projection.packageFile(source.moduleId, source.name),
                markdownPath, jsonPath, markdown, packageJson: raw.toString()))
    }
    let markdown = agentProjectMarkdown(context)
    let _ = artifacts.addText("html/agent/pages/index.md", "text/markdown; charset=utf-8", markdown)
    let _ = artifacts.addText("html/agent/pages/index.json", "application/json",
        agentPageEnvelope(context, "cjdoc:page:index", "project", None, "index.html",
            "agent/pages/index.md", "agent/pages/index.json", markdown))
}
