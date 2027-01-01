package cjdoc.render

import cjdoc.render.foundation.{RenderArtifact, escapeHtml}
import cjdoc.render.html.{
    HtmlAttr, HtmlWriter, TrustedHtml, documentationRouteHref, htmlAttr, htmlClass, htmlFlag,
    htmlHref}
import cjdoc.render.agent.DocumentationReportAttachment
import cjdoc.render.routes.{label, languageName, selectedDocumentationPages, pageRootPrefix,
    portableLanguageDirectory, uiLanguage}
import cjdoc.render.codec.{escapeJsonString, nullableString}
import cjdoc.render.reading.ApiOrderOptions
import cjdoc.render.foundation.{
    RenderArtifactCollector, RenderPageCache, RenderTextBuffer, RENDER_ARTIFACT_LIMIT, RenderArtifactStore}
import cjdoc.model.*
import std.collection.*

private func appendLanguageSwitcherStart(w: HtmlWriter, locale: String): Unit {
    let current = languageName(locale)
    let title = label(locale, "Documentation language", "文档语言")
    w.open("details", attrs: [htmlClass("cj-lang-toggle")])
    w.open("summary", attrs: [htmlClass("cj-lang-toggle__summary"),
        htmlAttr("aria-label", title + ": " + current)])
    w.icon("language")
    w.textElement("span", current, attrs: [htmlClass("cj-lang-toggle__current")])
    w.close("summary")
    w.open("nav", attrs: [htmlClass("cj-lang-toggle__menu"), htmlAttr("aria-label", title)])
}

private func appendLanguageSwitcherEnd(w: HtmlWriter): Unit {
    w.close("nav")
    w.close("details")
}

internal func languagePageIdentity(documentation: DocumentationSet, route: String,
    locale: String): String {
    for (page in selectedDocumentationPages(documentation, locale)) {
        if (page.route == route) { return "page:" + page.id }
    }
    route
}

private func languageHomeNotice(locale: String): String {
    label(locale, "This page is unavailable; open the language home", "该语言无此页面，打开语言首页")
}

private func replaceLanguageLabel(content: String, locale: String, switcher: String): String {
    let marker = "<span class=\"language-label\" lang=\"" + escapeHtml(locale) + "\">" +
        escapeHtml(languageName(locale)) + "</span>"
    content.replace(marker, switcher)
}

private func appendLanguageOption(w: HtmlWriter, locale: String, target: String,
    href: String, routes: String, current!: Bool, homeFallback!: Bool, apiTarget!: Bool = false): Unit {
    let name = languageName(target)
    let notice = languageHomeNotice(locale)
    let attrs = ArrayList<HtmlAttr>([htmlClass("cj-lang-toggle__option")])
    // Language routes are generated page routes; characters an attribute
    // cannot carry are percent-encoded so the same page stays the target.
    attrs.add(htmlHref(documentationRouteHref(href)))
    if (apiTarget) { attrs.add(htmlFlag("data-language-api-route")) }
    attrs.add(htmlAttr("hreflang", target))
    attrs.add(htmlAttr("lang", target))
    attrs.add(htmlAttr("data-language-routes", routes))
    if (current) { attrs.add(htmlAttr("aria-current", "page")) }
    if (homeFallback) {
        attrs.add(htmlAttr("data-switch-state", "language-home"))
        attrs.add(htmlAttr("data-position-state", "language-home"))
        attrs.add(htmlAttr("title", notice))
    }
    w.open("a", attrs: attrs.toArray())
    w.textElement("span", name, attrs: [htmlClass("cj-lang-toggle__name"),
        htmlAttr("lang", target)])
    let noticeAttrs = ArrayList<HtmlAttr>([htmlClass("cj-lang-toggle__notice"),
        htmlAttr("lang", uiLanguage(locale))])
    if (!homeFallback) { noticeAttrs.add(htmlFlag("hidden")) }
    w.open("span", attrs: noticeAttrs.toArray())
    if (homeFallback) { w.text(notice) }
    w.close("span")
    w.close("a")
}

internal func appendLanguageToggle(w: HtmlWriter, locale: String, languages: Array<String>,
    routes: HashMap<String, String>, sourceFile: String, canonicalFile: String,
    identity: String, published: ArrayList<PublishedLanguageRoute>): Unit {
    appendLanguageSwitcherStart(w, locale)
    for (target in languages) {
        let same = routes.get(target + ":" + identity)
        let destination = same.getOrDefault({ => target + "/index.html" })
        let href = pageRootPrefix(sourceFile) + destination
        appendLanguageOption(w, locale, target, href,
            languagePositionRoutes(published, locale, canonicalFile, sourceFile, target),
            current: target == locale, homeFallback: same.isNone(),
            apiTarget: same.isSome() && (identity.startsWith("symbol:") ||
                identity.startsWith("api-choice:") || identity.startsWith("package:")))
    }
    appendLanguageSwitcherEnd(w)
}

internal func languageToggleHtml(locale: String, languages: Array<String>,
    routes: HashMap<String, String>, sourceFile: String, canonicalFile: String,
    identity: String, published: ArrayList<PublishedLanguageRoute>): String {
    TrustedHtml.capture({ w =>
        appendLanguageToggle(w, locale, languages, routes, sourceFile, canonicalFile, identity, published)
    }).value
}

private func publishedDefaultLanguage(documentation: DocumentationSet): String {
    let options = documentation.languageOptions.getOrThrow()
    let languages = options.languages.toArray()
    if (languages.contains(options.defaultLanguage)) { return options.defaultLanguage }
    // A selected single-language publication may omit the authoring default.
    languages[0]
}

internal func renderAllDocumentationLanguagesInto(artifacts: RenderArtifactStore,
    documentation: DocumentationSet, formats: Array<String>, version: ?String,
    agentFull!: Bool = false, reports!: Array<DocumentationReportAttachment> = [],
    htmlFonts!: HtmlFontOptions = HtmlFontOptions(),
    apiOrder!: ApiOrderOptions = ApiOrderOptions(),
    jobs!: Int64 = 1, pageCache!: ?RenderPageCache = None, sitemap!: ?ArrayList<String> = None,
    maxDocIrBytes!: Int64 = DOC_IR_MAX_JSON_DOCUMENT_BYTES,
    allowFlatHtmlBudgetFallback!: Bool = false): Unit {
    let options = match (documentation.languageOptions) {
        case Some(value) => value
        case None => throw IllegalArgumentException("--all-languages requires explicit [i18n] languages")
    }
    for (language in options.languages where !portableLanguageDirectory(language)) {
        throw IllegalArgumentException("reserved publication directory '${language}'; use --locale instead")
    }
    let defaultLanguage = publishedDefaultLanguage(documentation)
    let inventory = LanguageHtmlInventory()
    let fallbackDiagnostics = ArrayList<Diagnostic>()
    let fallbackDiagnosticKeys = HashSet<String>()
    var firstLanguage = true
    for (language in options.languages) {
        let localized = LanguageArtifactStore(artifacts, documentation, language,
            firstLanguage, inventory)
        let mounted: ?LanguageArtifactStore = if (language == defaultLanguage && formats.contains("html")) {
            Some(localized)
        } else { None }
        let fallbackDiagnostic = renderDocumentationLocaleInto(localized, documentation, formats, language,
            version, agentFull, reports, htmlFonts, apiOrder, mountedApi: mounted,
            jobs: jobs, pageCache: pageCache, sitemap: sitemap, sitePrefix: language + "/",
            maxDocIrBytes: maxDocIrBytes,
            allowFlatHtmlBudgetFallback: allowFlatHtmlBudgetFallback)
        if (let Some(diagnostic) <- fallbackDiagnostic) {
            // These warnings have no source or symbol; code and message define identity.
            let identity = diagnostic.code + "\n" + diagnostic.message
            if (fallbackDiagnosticKeys.add(identity)) {
                fallbackDiagnostics.add(diagnostic)
            }
        }
        firstLanguage = false
    }
    for (diagnostic in fallbackDiagnostics) { documentation.appendDiagnostic(diagnostic) }
    if (formats.contains("html")) {
        finalizeLanguageStore(artifacts, documentation, options.languages.toArray(), inventory, version)
    }
}

private func finalizeLanguageStore(artifacts: RenderArtifactStore,
    documentation: DocumentationSet, languages: Array<String>,
    inventory: LanguageHtmlInventory, version: ?String): Unit {
    let published = publishedLanguageRoutes(documentation, languages, inventory)
    for (page in inventory.pages where page.needsToggle) {
        let identity = inventory.identity(documentation, page)
        let primary = if (page.packageAliasFor.isSome()) {
            inventory.generatedPages[page.language + ":" + identity]
        } else { inventory.files[page.language + ":" + page.route] }
        let switcher = languageToggleHtml(page.language, languages, inventory.routes,
            page.file, primary.file, identity, published)
        let content = artifacts.readText(page.entry, RENDER_ARTIFACT_LIMIT)
        artifacts.replaceText(page.entry, replaceLanguageLabel(content, page.language, switcher))
    }
    appendSiteLanguageManifest(artifacts, documentation, published, version)
}

internal func appendSiteLanguageManifest(artifacts: RenderArtifactStore, documentation: DocumentationSet,
    routes: ArrayList<PublishedLanguageRoute>, version: ?String): Unit {
    let out = RenderTextBuffer()
    let defaultLanguage = documentation.languageOptions.map({ _ => publishedDefaultLanguage(documentation) })
    out.append("{\"schemaVersion\":\"cjdoc.site-manifest/1\",\"project\":${escapeJsonString(documentation.project.name)},\"version\":${nullableString(version)},\"defaultLanguage\":${nullableString(defaultLanguage)},\"routes\":[")
    var first = true
    for (route in routes) {
        if (!first) { out.append(",") }; first = false
        let href = "html/" + route.href
        out.append("{\"language\":${escapeJsonString(route.language)},\"pageId\":${nullableString(route.pageId)},\"symbolId\":${nullableString(route.symbolId)},\"sectionId\":${nullableString(route.sectionId)},\"ownerSymbolId\":${nullableString(route.ownerSymbolId)},\"href\":${escapeJsonString(href)}}")
    }
    out.append("]}\n")
    let _ = artifacts.addText("site-manifest.json", "application/json", out.toString())
}

/** Include caller-appended utility HTML in the actual publication inventory. */
public func finalizeDocumentationLanguageArtifacts(documentation: DocumentationSet,
    values: Array<RenderArtifact>, docVersion!: ?String = None): Array<RenderArtifact> {
    let languages = documentation.languageOptions.getOrThrow().languages.toArray()
    let defaultLanguage = publishedDefaultLanguage(documentation)
    let inventory = LanguageHtmlInventory()
    let artifacts = RenderArtifactCollector()
    for (artifact in values) {
        if (artifact.path == "site-manifest.json") { continue }
        let entry = if (artifact.hasBinaryPayload) {
            artifacts.addOwnedBytes(artifact.path, artifact.mediaType, artifact.ownedBytes)
        } else {
            artifacts.addText(artifact.path, artifact.mediaType, artifact.content)
        }
        var scoped = false
        for (language in languages) {
            let prefix = "html/" + language + "/"
            if (artifact.path.startsWith(prefix)) {
                inventory.capture(documentation, language, artifact.path.removePrefix(prefix),
                    entry, artifact.content)
                scoped = true
                break
            }
        }
        if (!scoped && artifact.path.startsWith("html/") && artifact.path.endsWith("/index.html") &&
            (generatedHtmlBodyAttribute(artifact.content, "data-cjdoc-symbol-id").isSome() ||
                generatedHtmlBodyAttribute(artifact.content, "data-cjdoc-page-id").isSome())) {
            inventory.capture(documentation, defaultLanguage, artifact.path.removePrefix("html/"),
                entry, artifact.content, mounted: true)
        }
    }
    finalizeLanguageStore(artifacts, documentation, languages, inventory, docVersion)
    artifacts.toArray()
}
