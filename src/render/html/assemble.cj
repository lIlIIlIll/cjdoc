protected package cjdoc.render.html

import cjdoc.model.*
import cjdoc.render.search.DocumentationSearchProjection
import cjdoc.render.foundation.RenderArtifactStore
import cjdoc.render.routes.{
    historicalPackagePagePath, selectedDocumentationPages, symbolPagePath, symbolReadablePagePath}
import cjdoc.render.browser.{HTML_THEME_BOOTSTRAP_SCRIPT, htmlReaderBundle}
import std.collection.*

private class RenderedPackageBatchItem {
    let entries: Array<(String, String)>

    init(entries: Array<(String, String)>) {
        this.entries = entries
    }
}

private class RenderedSymbolBatchItem {
    let aliases: Array<(String, String)>
    let pageFile: String
    let pageHtml: String
    let mountedHtml: ?String

    init(aliases: Array<(String, String)>, pageFile: String, pageHtml: String, mountedHtml: ?String) {
        this.aliases = aliases
        this.pageFile = pageFile
        this.pageHtml = pageHtml
        this.mountedHtml = mountedHtml
    }
}

private class RenderedSelectionBatchItem {
    let file: String
    let html: String
    let mountedHtml: ?String

    init(file: String, html: String, mountedHtml: ?String) {
        this.file = file
        this.html = html
        this.mountedHtml = mountedHtml
    }
}

private func renderHtmlInWaves<T, R>(items: Array<T>, jobs: Int64, chunkSize: Int64,
    renderItem: (T) -> R, consume: (R) -> Unit): Unit {
    if (items.isEmpty()) { return }
    let workerCount = if (jobs < 1) { 1 } else { jobs }
    if (workerCount == 1 || items.size <= 1) {
        for (item in items) { consume(renderItem(item)) }
        return
    }
    let perWorker = if (chunkSize < 1) { 1 } else { chunkSize }
    let waveSize = workerCount * perWorker
    var waveStart: Int64 = 0
    while (waveStart < items.size) {
        let waveEnd = if (waveStart + waveSize < items.size) { waveStart + waveSize } else { items.size }
        let futures = ArrayList<Future<ArrayList<R>>>()
        var cursor = waveStart
        while (cursor < waveEnd) {
            let chunkStart = cursor
            let chunkEnd = if (cursor + perWorker < waveEnd) { cursor + perWorker } else { waveEnd }
            futures.add(spawn {
                let batch = ArrayList<R>()
                var index = chunkStart
                while (index < chunkEnd) {
                    batch.add(renderItem(items[index]))
                    index++
                }
                batch
            })
            cursor = chunkEnd
        }
        for (future in futures) {
            for (rendered in future.get()) { consume(rendered) }
        }
        waveStart = waveEnd
    }
}

protected func appendHtmlArtifacts(artifacts: RenderArtifactStore,
    documentation: DocumentationSet, buildSearch: () -> DocumentationSearchProjection, projection: RenderProjection,
    locale!: String = "en", docVersion!: ?String = None,
    htmlFonts!: HtmlFontOptions = HtmlFontOptions(), mountPage!: Option<(String, String) -> Unit> = None,
    jobs!: Int64 = 1): Unit {
        let index = projection.visibleIndex
        let typeLinkIndex = HtmlTypeLinkIndex(documentation, projection)
        let projectedAssets = projectAssets(documentation, projection,
            pages: selectedDocumentationPages(documentation, locale))
        let assetLookup = buildAssetLookup(projectedAssets)
        validateHtmlRouting(projection, projectedAssets)
        let search = buildSearch()
        let searchIndex = renderSearchIndex(search)
        let searchSignatures = renderSearchSignatureIndex(documentation, projection)
        let _ = artifacts.addText("html/index.html", "text/html; charset=utf-8",
            renderHtmlIndex(documentation, projection, locale: locale, docVersion: docVersion))
        let _ = artifacts.addText("html/search-index.json", "application/json", searchIndex)
        let _ = artifacts.addText("html/search-index.js", "text/javascript; charset=utf-8",
            renderSearchIndexScript(searchIndex, searchSignatures))
        let _ = artifacts.addText("html/sidebar-index.js", "text/javascript; charset=utf-8",
            renderSidebarIndexScript(projection, locale))
        let _ = artifacts.addText("html/theme-bootstrap.js", "text/javascript; charset=utf-8",
            HTML_THEME_BOOTSTRAP_SCRIPT)
        let _ = artifacts.addText("html/search.js", "text/javascript; charset=utf-8",
            htmlReaderBundle(!search.commentFieldDictionary.isEmpty()))
        let _ = artifacts.addText("html/symbol-alias.js", "text/javascript; charset=utf-8",
            HTML_SYMBOL_ALIAS_SCRIPT)
        let _ = artifacts.addText("html/style.css", "text/css; charset=utf-8",
            renderHtmlStylesheet(htmlFonts))
        let routes = projection.apiRoutes.getOrThrow()
        let shouldMount = mountPage.isSome()
        if (jobs > 1) {
            projection.prepareForConcurrentRendering(documentation, locale)
        }
        renderHtmlInWaves(projection.packages.toArray(), jobs, 4, { pkg =>
            let canonical = projection.packageFile(pkg.source.moduleId, pkg.source.name)
            let legacy = historicalPackagePagePath(pkg.source.moduleId, pkg.source.name)
            RenderedPackageBatchItem([
                (canonical, renderPackagePage(documentation, projection, pkg, canonical,
                    locale: locale, docVersion: docVersion)),
                (legacy, renderPackagePage(documentation, projection, pkg, legacy,
                    locale: locale, docVersion: docVersion))
            ])
        }, { rendered =>
            for ((file, html) in rendered.entries) {
                let _ = artifacts.addText("html/" + file, "text/html; charset=utf-8", html)
            }
        })
        renderHtmlInWaves(projection.visibleSymbols.toArray(), jobs, 16, { symbol =>
            let pageFile = routes.filePath(symbol.id).getOrThrow()
            let aliasA = symbolPagePath(symbol)
            let aliasB = symbolReadablePagePath(symbol)
            let aliases = [
                (aliasA, renderSymbolAlias(symbol, locale, aliasA, pageFile, projection.unprefixedApiLocale)),
                (aliasB, renderSymbolAlias(symbol, locale, aliasB, pageFile, projection.unprefixedApiLocale))
            ]
            let pageHtml = renderSymbolPage(documentation, projection, index, symbol, assetLookup,
                typeLinkIndex, locale: locale, docVersion: docVersion)
            let mountedHtml: ?String = if (shouldMount) {
                Some(renderSymbolPage(documentation, projection, index, symbol,
                    assetLookup, typeLinkIndex, locale: locale, docVersion: docVersion, mounted: true))
            } else { None }
            RenderedSymbolBatchItem(aliases, pageFile, pageHtml, mountedHtml)
        }, { rendered =>
            for ((alias, html) in rendered.aliases) {
                let _ = artifacts.addText("html/" + alias, "text/html; charset=utf-8", html)
            }
            let _ = artifacts.addText("html/" + rendered.pageFile, "text/html; charset=utf-8", rendered.pageHtml)
            if (let Some(mount) <- mountPage) {
                if (let Some(html) <- rendered.mountedHtml) {
                    mount(rendered.pageFile, html)
                }
            }
        })
        renderHtmlInWaves(routes.selectionPages.toArray(), jobs, 8, { choice =>
            let html = renderApiSelectionPage(documentation, projection, choice, locale, docVersion)
            let mountedHtml: ?String = if (shouldMount) {
                Some(renderApiSelectionPage(documentation, projection, choice, locale, docVersion, mounted: true))
            } else { None }
            RenderedSelectionBatchItem(choice.file, html, mountedHtml)
        }, { rendered =>
            let _ = artifacts.addText("html/" + rendered.file, "text/html; charset=utf-8", rendered.html)
            if (let Some(mount) <- mountPage) {
                if (let Some(html) <- rendered.mountedHtml) {
                    mount(rendered.file, html)
                }
            }
        })
        appendAssetArtifacts(artifacts, projectedAssets, "html")
}
