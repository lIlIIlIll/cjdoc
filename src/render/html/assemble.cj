protected package cjdoc.render.html

import cjdoc.model.*
import cjdoc.render.search.DocumentationSearchProjection
import cjdoc.render.foundation.{RenderArtifactStore, RenderPageCache, renderInBoundedWaves}
import cjdoc.render.routes.{
    historicalPackagePagePath, selectedDocumentationPages, symbolPagePath, symbolReadablePagePath}
import cjdoc.render.browser.{HTML_THEME_BOOTSTRAP_SCRIPT, htmlReaderBundle}
import std.collection.*

private class RenderedPackageBatchItem {
    let entries: Array<(String, String)>

    init(entries: Array<(String, String)>) {
        this.entries = entries
    }

    prop byteSize: Int64 {
        get() {
            var total: Int64 = 0
            for ((file, html) in entries) { total += file.size + html.size }
            total
        }
    }
}

private class RenderedSymbolBatchItem {
    let aliases: Array<(String, String)>
    let pageFile: String
    let pageHtml: Array<String>
    let mountedHtml: ?String

    init(aliases: Array<(String, String)>, pageFile: String, pageHtml: Array<String>, mountedHtml: ?String) {
        this.aliases = aliases
        this.pageFile = pageFile
        this.pageHtml = pageHtml
        this.mountedHtml = mountedHtml
    }

    prop byteSize: Int64 {
        get() {
            var total: Int64 = pageFile.size
            for (part in pageHtml) { total += part.size }
            for ((alias, html) in aliases) { total += alias.size + html.size }
            if (let Some(html) <- mountedHtml) { total += html.size }
            total
        }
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

    prop byteSize: Int64 {
        get() {
            var total: Int64 = file.size + html.size
            if (let Some(mounted) <- mountedHtml) { total += mounted.size }
            total
        }
    }
}

protected func appendHtmlArtifacts(artifacts: RenderArtifactStore,
    documentation: DocumentationSet, buildSearch: () -> DocumentationSearchProjection, projection: RenderProjection,
    locale!: String = "en", docVersion!: ?String = None,
    htmlFonts!: HtmlFontOptions = HtmlFontOptions(), mountPage!: Option<(String, String) -> Unit> = None,
    jobs!: Int64 = 1, pageCache!: ?RenderPageCache = None,
    readerOnly!: Bool = false): Unit {
        let index = projection.visibleIndex
        let typeLinkIndex = HtmlTypeLinkIndex(documentation, projection)
        let projectedAssets = projectAssets(documentation, projection,
            pages: selectedDocumentationPages(documentation, locale))
        let assetLookup = buildAssetLookup(projectedAssets)
        validateHtmlRouting(projection, projectedAssets, readerOnly: readerOnly)
        let search = buildSearch()
        let searchIndex = renderSearchIndex(search, readerOnly: readerOnly)
        let searchSignatures = renderSearchSignatureIndex(documentation, projection, readerOnly: readerOnly)
        let sidebarIndex = renderSidebarIndexScript(projection, locale)
        let styleCss = renderHtmlStylesheet(htmlFonts)
        let _ = artifacts.addTextParts("html/index.html", "text/html; charset=utf-8",
            renderHtmlIndex(documentation, projection, locale: locale, docVersion: docVersion,
                readerOnly: readerOnly))
        let _ = artifacts.addTextParts("html/search-index.json", "application/json", searchIndex)
        let _ = artifacts.addTextParts("html/search-index.js", "text/javascript; charset=utf-8",
            renderSearchIndexScript(searchIndex, searchSignatures))
        let _ = artifacts.addTextParts("html/sidebar-index.js", "text/javascript; charset=utf-8", sidebarIndex.parts())
        let _ = artifacts.addText("html/theme-bootstrap.js", "text/javascript; charset=utf-8",
            HTML_THEME_BOOTSTRAP_SCRIPT)
        let _ = artifacts.addText("html/search.js", "text/javascript; charset=utf-8",
            htmlReaderBundle(!search.commentFieldDictionary.isEmpty()))
        if (!readerOnly) {
            let _ = artifacts.addText("html/symbol-alias.js", "text/javascript; charset=utf-8",
                HTML_SYMBOL_ALIAS_SCRIPT)
        }
        let _ = artifacts.addText("html/style.css", "text/css; charset=utf-8", styleCss)
        let routes = projection.apiRoutes.getOrThrow()
        let shouldMount = mountPage.isSome()
        if (jobs > 1) {
            projection.prepareForConcurrentRendering(documentation, locale)
        }
        let cacheContext: ?HtmlRenderCacheContext = pageCache.map({ cache =>
            HtmlRenderCacheContext(cache, documentation, projection, assetLookup,
                sidebarIndex.toString(), styleCss, locale, docVersion, readerOnly: readerOnly)
        })
        renderInBoundedWaves(projection.packages.toArray(), jobs, 4, { pkg =>
            let canonical = projection.packageFile(pkg.source.moduleId, pkg.source.name)
            let renderPkgFile = { file: String =>
                match (cacheContext) {
                    case Some(ctx) =>
                        let key = ctx.packagePageKey(pkg, file, projection, index)
                        ctx.getOrRender(key, { =>
                            renderPackagePage(documentation, projection, pkg, file,
                                locale: locale, docVersion: docVersion, readerOnly: readerOnly)
                        })
                    case None =>
                        renderPackagePage(documentation, projection, pkg, file,
                            locale: locale, docVersion: docVersion, readerOnly: readerOnly)
                }
            }
            if (readerOnly) {
                RenderedPackageBatchItem([(canonical, renderPkgFile(canonical))])
            } else {
                let legacy = historicalPackagePagePath(pkg.source.moduleId, pkg.source.name)
                RenderedPackageBatchItem([
                    (canonical, renderPkgFile(canonical)),
                    (legacy, renderPkgFile(legacy))
                ])
            }
        }, { rendered => rendered.byteSize }, { rendered =>
            for ((file, html) in rendered.entries) {
                let _ = artifacts.addText("html/" + file, "text/html; charset=utf-8", html)
            }
        })
        renderInBoundedWaves(projection.visibleSymbols.toArray(), jobs, 16, { symbol =>
            let pageFile = routes.filePath(symbol.id).getOrThrow()
            let aliases: Array<(String, String)> = if (readerOnly) {
                []
            } else {
                let aliasA = symbolPagePath(symbol)
                let aliasB = symbolReadablePagePath(symbol)
                [
                    (aliasA, renderSymbolAlias(symbol, locale, aliasA, pageFile, projection.unprefixedApiLocale)),
                    (aliasB, renderSymbolAlias(symbol, locale, aliasB, pageFile, projection.unprefixedApiLocale))
                ]
            }
            let pageHtml = match (cacheContext) {
                case Some(ctx) =>
                    let key = ctx.symbolPageKey(symbol, pageFile, false, projection, index, typeLinkIndex)
                    [ctx.getOrRender(key, { =>
                        renderSymbolPage(documentation, projection, index, symbol, assetLookup,
                            typeLinkIndex, locale: locale, docVersion: docVersion, readerOnly: readerOnly)
                    })]
                case None =>
                    writeSymbolPage(documentation, projection, index, symbol, assetLookup,
                        typeLinkIndex, locale: locale, docVersion: docVersion,
                        readerOnly: readerOnly).completedBuffer().parts()
            }
            let mountedHtml: ?String = if (shouldMount) {
                Some(match (cacheContext) {
                    case Some(ctx) =>
                        let key = ctx.symbolPageKey(symbol, pageFile, true, projection, index, typeLinkIndex)
                        ctx.getOrRender(key, { =>
                            renderSymbolPage(documentation, projection, index, symbol,
                                assetLookup, typeLinkIndex, locale: locale, docVersion: docVersion,
                                mounted: true, readerOnly: readerOnly)
                        })
                    case None =>
                        renderSymbolPage(documentation, projection, index, symbol,
                            assetLookup, typeLinkIndex, locale: locale, docVersion: docVersion,
                            mounted: true, readerOnly: readerOnly)
                })
            } else { None }
            RenderedSymbolBatchItem(aliases, pageFile, pageHtml, mountedHtml)
        }, { rendered => rendered.byteSize }, { rendered =>
            for ((alias, html) in rendered.aliases) {
                let _ = artifacts.addText("html/" + alias, "text/html; charset=utf-8", html)
            }
            let _ = artifacts.addTextParts("html/" + rendered.pageFile, "text/html; charset=utf-8", rendered.pageHtml)
            if (let Some(mount) <- mountPage) {
                if (let Some(html) <- rendered.mountedHtml) {
                    mount(rendered.pageFile, html)
                }
            }
        })
        renderInBoundedWaves(routes.selectionPages.toArray(), jobs, 8, { choice =>
            let html = renderApiSelectionPage(documentation, projection, choice, locale, docVersion)
            let mountedHtml: ?String = if (shouldMount) {
                Some(renderApiSelectionPage(documentation, projection, choice, locale, docVersion, mounted: true))
            } else { None }
            RenderedSelectionBatchItem(choice.file, html, mountedHtml)
        }, { rendered => rendered.byteSize }, { rendered =>
            let _ = artifacts.addText("html/" + rendered.file, "text/html; charset=utf-8", rendered.html)
            if (let Some(mount) <- mountPage) {
                if (let Some(html) <- rendered.mountedHtml) {
                    mount(rendered.file, html)
                }
            }
        })
        appendAssetArtifacts(artifacts, projectedAssets, "html")
}
