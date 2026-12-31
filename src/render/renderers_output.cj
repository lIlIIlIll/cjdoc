package cjdoc.render

import cjdoc.model.*
import cjdoc.storage.appendDocIrBundle
import cjdoc.render.agent.{DocumentationReadSnapshot, DocumentationReportAttachment, appendAgentReadableArtifacts,
    appendSymbolIndexArtifacts, buildDocumentationSearchProjection, reportAttachmentViews}
import cjdoc.render.foundation.{ReportAttachmentView, RenderTextBuffer, escapeHtml}
import cjdoc.render.codec.{docIrEncodingBudgetFailure, validateBundleModel, validateTypedDocumentationSet}
import cjdoc.render.foundation.{RenderArtifact, RenderArtifactCollector, RenderArtifactStore, RenderPageCache, RenderResourceLimitException}
import cjdoc.render.html.{HtmlFontOptions, RenderProjection, appendCapturedPageArtifacts, appendHtmlArtifacts,
    renderValidationHtml}
import cjdoc.render.markdown.site.appendMarkdownSiteArtifacts
import cjdoc.render.publication.projectDocumentationLanguage
public import cjdoc.render.reading.{ApiOrderGroup, ApiOrderOptions, ApiOrderScope}
import cjdoc.render.routes.{apiHtmlWebPath, percentEncodeRouteComponent}
import cjdoc.render.search.searchStaticProfileName
import std.collection.*
import std.sort.*

public class HtmlDocumentationRenderer <: DocumentationRenderer {
    public prop format: String { get() { "html" } }

    public func render(documentation: DocumentationSet): Array<RenderArtifact> {
        let locale = documentation.readingLanguage.getOrDefault({ => "en" })
        renderDocumentationFormatsWithOptions(documentation, ["html"], locale: locale)
    }
}

internal func appendApiSurfaceArtifacts(artifacts: RenderArtifactStore,
    documentation: DocumentationSet): Unit {
    let _ = artifacts.addText("api-surface/api-surface.json", "application/json",
        renderApiContractSnapshot(documentation))
}

internal func coveragePercent(documented: Int64, total: Int64): Int64 {
    if (total == 0) { 100 } else { documented * 100 / total }
}

public func documentationCoverageCounts(documentation: DocumentationSet):
    (Int64, Int64, Int64, Int64) {
    validateTypedDocumentationSet(documentation)
    let projection = RenderProjection(documentation)
    var symbols: Int64 = 0
    var documentedSymbols: Int64 = 0
    var parameters: Int64 = 0
    var documentedParameters: Int64 = 0
    for (symbol in projection.visibleSymbols) {
        symbols++
        if (symbol.documentation.isSome()) { documentedSymbols++ }
        for (parameter in symbol.parameters where !parameter.name.startsWith("_")) {
            parameters++
            if (parameter.documentation.isSome()) { documentedParameters++ }
        }
    }
    (symbols, documentedSymbols, parameters, documentedParameters)
}

internal func appendCoverageArtifacts(artifacts: RenderArtifactStore,
    documentation: DocumentationSet): Unit {
    let _ = artifacts.addText("coverage/coverage.json", "application/json",
        renderDocumentationCoverageV2(documentation))
    appendDocumentationQualityArtifact(artifacts, documentation)
    appendTranslationCoverageArtifact(artifacts, documentation)
}

public class ApiSurfaceDocumentationRenderer <: DocumentationRenderer {
    public prop format: String { get() { "api-surface" } }

    public func render(documentation: DocumentationSet): Array<RenderArtifact> {
        let artifacts = RenderArtifactCollector()
        appendApiSurfaceArtifacts(artifacts, documentation)
        artifacts.toArray()
    }
}

public class DocumentationCoverageRenderer <: DocumentationRenderer {
    public prop format: String { get() { "coverage" } }

    public func render(documentation: DocumentationSet): Array<RenderArtifact> {
        let artifacts = RenderArtifactCollector()
        appendCoverageArtifacts(artifacts, documentation)
        artifacts.toArray()
    }
}

protected func validateSiteBaseUrl(value: String): Unit {
    let message = "--site-base-url requires an absolute HTTP(S) directory URL without credentials, query or fragment"
    if (value.size >= 2048 || !isSafeAbsoluteDocumentationUrl(value, allowFragment: false, allowQuery: false)) {
        throw IllegalArgumentException(message)
    }
    let location = value.split("://", 2)[1]
    let host = location.split("/", 2)[0].split(":", 2)[0]
    if (location.contains("//") || host.size > 253) { throw IllegalArgumentException(message) }
    for (part in host.split(".") where part.size > 63) { throw IllegalArgumentException(message) }
    // The navigation profile also accepts IRIs. Sitemap loc values must be URLs.
    for (index in 0..location.size) {
        let byte = location[index]
        if (byte >= 0x80 || byte == b'[' || byte == b']' || byte == b'^' || byte == b'`' ||
            byte == b'{' || byte == b'|' || byte == b'}') { throw IllegalArgumentException(message) }
    }
}

private func collectSitemapRoutes(paths: ArrayList<String>, prefix: String,
    context: DocumentationReadSnapshot, projection: RenderProjection): Unit {
    paths.add(prefix + "index.html")
    paths.add(prefix + "validation.html")
    for (page in context.selectedPages()) {
        paths.add(prefix + percentEncodeRouteComponent(page.route, ""))
    }
    for (pkg in projection.packages) {
        paths.add(prefix + apiHtmlWebPath(projection.packageFile(pkg.source.moduleId, pkg.source.name)))
    }
    // Only declarations and overload selectors have a default-language mount.
    let apiPrefix = if (projection.unprefixedApiLocale.isEmpty()) { prefix } else { "" }
    let routes = projection.apiRoutes.getOrThrow()
    for (symbol in projection.visibleSymbols) { paths.add(apiPrefix + routes.webPath(symbol.id)) }
    for (choice in routes.selectionPages) { paths.add(apiPrefix + apiHtmlWebPath(choice.file)) }
}

private func appendSitemap(artifacts: RenderArtifactStore, base: String, paths: ArrayList<String>): Unit {
    if (paths.size > 50000) { throw IllegalArgumentException("sitemap.xml exceeds 50000 URLs") }
    let prefix = base.removeSuffix("/") + "/"
    let escaped = escapeHtml(prefix)
    let out = RenderTextBuffer(limit: 50 * 1024 * 1024)
    out.append("<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n")
    out.append("<urlset xmlns=\"http://www.sitemaps.org/schemas/sitemap/0.9\">\n")
    sort(paths)
    for (path in paths) {
        if (prefix.size + path.size >= 2048) {
            throw IllegalArgumentException("--site-base-url produces a sitemap URL of 2048 characters or more")
        }
        out.append("  <url><loc>")
        out.append(escaped)
        out.append(path)
        out.append("</loc></url>\n")
    }
    out.append("</urlset>\n")
    let _ = artifacts.addTextParts("html/sitemap.xml", "application/xml; charset=utf-8", out.parts())
}

/**
 * Render every requested format into the caller's artifact store. This is the
 * single renderer chain: the public array entry points wrap it with an in-memory
 * collector, and the CLI hands it a rooted spool store.
 */
protected func renderDocumentationInto(artifacts: RenderArtifactStore,
    documentation: DocumentationSet, formats: Array<String>,
    locale!: String = "zh-CN", docVersion!: ?String = None,
    allLanguages!: Bool = false, agentFull!: Bool = false,
    reports!: Array<DocumentationReportAttachment> = [],
    htmlFonts!: HtmlFontOptions = HtmlFontOptions(),
    apiOrder!: ApiOrderOptions = ApiOrderOptions(),
    jobs!: Int64 = 1, pageCache!: ?RenderPageCache = None, siteBaseUrl!: ?String = None,
    maxDocIrBytes!: Int64 = DOC_IR_MAX_JSON_DOCUMENT_BYTES,
    allowFlatHtmlBudgetFallback!: Bool = false): Unit {
    if (formats.contains("reader")) {
        if (allLanguages || !reports.isEmpty() || artifacts is RenderArtifactCollector) {
            throw IllegalArgumentException("--format reader requires single-language directory output without reports")
        }
        if (agentFull) {
            throw IllegalArgumentException("--format reader does not support --agent-full")
        }
        for (format in formats where format != "reader" && format != "json") {
            throw IllegalArgumentException("--format reader cannot be combined with --format ${format}")
        }
    }
    let sitemap = siteBaseUrl.map({ base =>
        if (!formats.contains("html") && !formats.contains("reader")) {
            throw IllegalArgumentException("--site-base-url requires HTML directory output")
        }
        validateSiteBaseUrl(base)
        ArrayList<String>()
    })
    var selected = formats
    if (formats.contains("json") && !(artifacts is RenderArtifactCollector)) {
        appendDocIrBundle(artifacts, documentation)
        let remaining = ArrayList<String>()
        for (format in formats where format != "json") { remaining.add(format) }
        selected = remaining.toArray()
        if (selected.isEmpty() && !allLanguages) { return }
    }
    if (allLanguages) {
        renderAllDocumentationLanguagesInto(artifacts, documentation, selected, docVersion,
            agentFull: agentFull, reports: reports, htmlFonts: htmlFonts, apiOrder: apiOrder,
            jobs: jobs, pageCache: pageCache, sitemap: sitemap, maxDocIrBytes: maxDocIrBytes,
            allowFlatHtmlBudgetFallback: allowFlatHtmlBudgetFallback)
    } else {
        let fallbackDiagnostic = renderDocumentationLocaleInto(artifacts, documentation, selected,
            documentationLanguage(locale), docVersion, agentFull, reports, htmlFonts, apiOrder,
            jobs: jobs, pageCache: pageCache, sitemap: sitemap,
            maxDocIrBytes: maxDocIrBytes, allowFlatHtmlBudgetFallback: allowFlatHtmlBudgetFallback)
        if (let Some(diagnostic) <- fallbackDiagnostic) {
            documentation.appendDiagnostic(diagnostic)
        }
    }
    if (let Some(paths) <- sitemap) { appendSitemap(artifacts, siteBaseUrl.getOrThrow(), paths) }
}

internal func renderDocumentationLocaleInto(artifacts: RenderArtifactStore,
    documentation: DocumentationSet, formats: Array<String>, locale: String, docVersion: ?String,
    agentFull: Bool, reports: Array<DocumentationReportAttachment>, htmlFonts: HtmlFontOptions,
    apiOrder: ApiOrderOptions,
    mountedApi!: ?LanguageArtifactStore = None,
    jobs!: Int64 = 1, pageCache!: ?RenderPageCache = None,
    sitemap!: ?ArrayList<String> = None, sitePrefix!: String = "",
    maxDocIrBytes!: Int64 = DOC_IR_MAX_JSON_DOCUMENT_BYTES,
    allowFlatHtmlBudgetFallback!: Bool = false): ?Diagnostic {
    var fallbackDiagnostic: ?Diagnostic = None
    var localized = projectDocumentationLanguage(documentation, locale)
    let readerOnly = formats.contains("reader")
    let hasHtmlSite = formats.contains("html") || readerOnly
    let flatBudget = if (allowFlatHtmlBudgetFallback && formats.contains("html")) {
        maxDocIrBytes
    } else {
        DOC_IR_MAX_JSON_DOCUMENT_BYTES
    }
    if (readerOnly) {
        validateBundleModel(localized)
    } else if (let Some(failure) <- docIrEncodingBudgetFailure(localized, flatBudget)) {
        if (!allowFlatHtmlBudgetFallback || !formats.contains("html")) {
            throw RenderResourceLimitException(
                "selected documentation exceeds the existing Doc IR budget: ${failure}")
        }
        let encoded = try {
            encodeDocIrWithoutHighlights(localized)
        } catch (error: IllegalArgumentException) {
            throw RenderResourceLimitException(
                "selected documentation exceeds the existing Doc IR budget: ${failure}")
        }
        let stripped = decodeDocIr(encoded)
        if (let Some(strippedFailure) <- docIrEncodingBudgetFailure(stripped, flatBudget)) {
            throw RenderResourceLimitException(
                "selected documentation exceeds the existing Doc IR budget: ${strippedFailure}")
        }
        let diagnostic = flatDocIrFallbackDiagnostic(localized, failure)
        fallbackDiagnostic = Some(diagnostic)
        let withDiagnostic = decodeDocIr(encoded)
        withDiagnostic.appendDiagnostic(diagnostic)
        localized = if (docIrEncodingBudgetFailure(withDiagnostic, flatBudget).isSome()) {
            stripped
        } else {
            withDiagnostic
        }
    }
    let htmlSnapshot: ?DocumentationReadSnapshot = if (hasHtmlSite) {
        Some(DocumentationReadSnapshot(localized, locale: Some(locale), version: docVersion,
            readerOnly: readerOnly))
    } else { None }
    // Search and Agent companions share one captured reader snapshot. HTML keeps
    // the source view: publication pruning removes asset and hidden-target context.
    let htmlProjection: ?RenderProjection = match (htmlSnapshot) {
        case Some(snapshot) => Some(RenderProjection(localized,
            snapshotId: snapshot.snapshotId, apiRoutes: snapshot.htmlRoutes(),
            unprefixedApiLocale: if (mountedApi.isSome()) { locale } else { "" },
            apiOrder: apiOrder))
        case None => None
    }
    for (format in formats) {
        match (format) {
            case "json" => appendJsonArtifacts(artifacts, documentation)
            case "markdown" => appendMarkdownSiteArtifacts(artifacts, localized, locale,
                apiOrder: apiOrder, jobs: jobs)
            case "html" | "reader" => match (htmlSnapshot) {
                case Some(context) =>
                    let mountPage = mountedApi.map({ store => { file: String, content: String => store.addMountedApiPage(file, content) } })
                    appendHtmlArtifacts(artifacts, localized,
                        { => buildDocumentationSearchProjection(context, searchStaticProfileName()) },
                        htmlProjection.getOrThrow(),
                        locale: locale, docVersion: docVersion, htmlFonts: htmlFonts, mountPage: mountPage,
                        jobs: jobs, pageCache: pageCache, readerOnly: readerOnly)
                case None => throw IllegalArgumentException(
                    "HTML rendering requires its captured reader snapshot")
            }
            case "api-surface" => appendApiSurfaceArtifacts(artifacts, documentation)
            case "coverage" =>
                appendCoverageArtifacts(artifacts, documentation)
            case "symbol-index" => appendSymbolIndexArtifacts(artifacts, localized, version: docVersion)
            case _ => throw IllegalArgumentException(
                "unsupported documentation format '${format}'")
        }
    }
    let capturedFormats = ArrayList<String>()
    for (format in formats) {
        if (format == "html" || format == "reader") {
            capturedFormats.add("html")
        } else if (format == "markdown") {
            capturedFormats.add("markdown")
        }
    }
    if (!capturedFormats.isEmpty()) {
        appendCapturedPageArtifacts(artifacts, localized, capturedFormats.toArray(), locale, docVersion,
            htmlProjection, readerOnly: readerOnly)
    }
    if (hasHtmlSite) {
        // The evidence page and the machine manifest read one attachment model,
        // so a report the manifest lists is the report the page links.
        let attachmentViews = if (readerOnly) {
            Array<ReportAttachmentView>()
        } else {
            match (htmlSnapshot) {
                case Some(context) => reportAttachmentViews(context.snapshotId, reports)
                case None => Array<ReportAttachmentView>()
            }
        }
        let _ = artifacts.addText("html/validation.html", "text/html; charset=utf-8",
            renderValidationHtml(localized, htmlProjection.getOrThrow(), docVersion, locale,
                reports: attachmentViews, readerOnly: readerOnly))
        // Machine companions are emitted at their original position, after the
        // validation page, through the same store instead of a second collector.
        match (htmlSnapshot) {
            case Some(context) =>
                appendAgentReadableArtifacts(artifacts, context,
                    includeFull: agentFull,
                    version: docVersion, includeValidation: true,
                    reports: reports,
                    readerOnly: readerOnly)
                if (let Some(paths) <- sitemap) {
                    collectSitemapRoutes(paths, sitePrefix, context, htmlProjection.getOrThrow())
                }
            case None => ()
        }
    }
    fallbackDiagnostic
}

/** Set siteBaseUrl to the public HTTP(S) root of html/ to include a canonical sitemap. */
public func renderDocumentationFormatsWithOptions(documentation: DocumentationSet,
    formats: Array<String>, locale!: String = "zh-CN", docVersion!: ?String = None,
    allLanguages!: Bool = false, agentFull!: Bool = false,
    reports!: Array<DocumentationReportAttachment> = [],
    htmlFonts!: HtmlFontOptions = HtmlFontOptions(),
    apiOrder!: ApiOrderOptions = ApiOrderOptions(),
    jobs!: Int64 = 1, pageCache!: ?RenderPageCache = None, siteBaseUrl!: ?String = None):
    Array<RenderArtifact> {
    let collected = RenderArtifactCollector()
    renderDocumentationInto(collected, documentation, formats, locale: locale,
        docVersion: docVersion, allLanguages: allLanguages, agentFull: agentFull, siteBaseUrl: siteBaseUrl,
        reports: reports, htmlFonts: htmlFonts, apiOrder: apiOrder, jobs: jobs, pageCache: pageCache)
    collected.toArray()
}

/** Render CLI HTML with a flat Doc IR budget after locale selection. */
protected func renderDocumentationFormatsWithCommandBudget(documentation: DocumentationSet,
    formats: Array<String>, maxDocIrBytes: Int64,
    locale!: String = "zh-CN", docVersion!: ?String = None,
    allLanguages!: Bool = false, agentFull!: Bool = false,
    reports!: Array<DocumentationReportAttachment> = [],
    htmlFonts!: HtmlFontOptions = HtmlFontOptions(),
    apiOrder!: ApiOrderOptions = ApiOrderOptions(),
    jobs!: Int64 = 1): Array<RenderArtifact> {
    let collected = RenderArtifactCollector()
    renderDocumentationInto(collected, documentation, formats, locale: locale,
        docVersion: docVersion, allLanguages: allLanguages, agentFull: agentFull,
        reports: reports, htmlFonts: htmlFonts, apiOrder: apiOrder, jobs: jobs,
        maxDocIrBytes: maxDocIrBytes, allowFlatHtmlBudgetFallback: true)
    collected.toArray()
}


/** Render all author variants through the same selection used by the CLI. */
public func renderDocumentationWithLanguageOptions(documentation: DocumentationSet,
    formats: Array<String>, options: LanguageRenderOptions): Array<RenderArtifact> {
    renderDocumentationFormatsWithOptions(documentation, formats,
        locale: options.locale, allLanguages: options.allLanguages)
}

public func rendererFor(format: String): DocumentationRenderer {
    match (format) {
        case "json" => JsonDocumentationRenderer()
        case "markdown" => MarkdownDocumentationRenderer()
        case "html" => HtmlDocumentationRenderer()
        case "api-surface" => ApiSurfaceDocumentationRenderer()
        case "coverage" => DocumentationCoverageRenderer()
        case "symbol-index" => SymbolIndexDocumentationRenderer()
        case _ => throw IllegalArgumentException("unsupported documentation format '${format}'")
    }
}
