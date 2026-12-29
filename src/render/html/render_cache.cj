protected package cjdoc.render.html

import cjdoc.model.*
import cjdoc.render.codec.{
    appendDependencyMetadata, appendDocumentationMetadata, appendDocumentationPages,
    appendExternalDocumentation, appendPackage, appendSourceProvenance, appendSymbol,
    appendTypeNavigation, escapeJsonString, nullableString}
import cjdoc.render.foundation.RenderPageCache
import std.collection.*
import std.sort.*

private let HTML_PAGE_CACHE_SCHEMA = "cjdoc.html-page-cache/2"

private func appendSortedMapPairs(out: StringBuilder, map: HashMap<String, String>): Unit {
    let keys = ArrayList<String>()
    for (key in map.keys()) { keys.add(key) }
    sort(keys)
    out.append("[")
    for (key in keys) {
        out.append("${escapeJsonString(key)}:${escapeJsonString(map[key])};")
    }
    out.append("]")
}

private func appendGlobalContextDigestInput(out: StringBuilder,
    documentation: DocumentationSet, projection: RenderProjection,
    assetLookup: HashMap<String, String>, sidebarIndex: String, styleCss: String,
    locale: String, docVersion: ?String): Unit {
    out.append("${HTML_PAGE_CACHE_SCHEMA}|gen=${escapeJsonString(documentation.generator.version)}")
    out.append("|loc=${escapeJsonString(locale)}|ver=${nullableString(docVersion)}")
    out.append("|unpref=${escapeJsonString(projection.unprefixedApiLocale)}")
    out.append("|proj=${escapeJsonString(documentation.project.name)}:${escapeJsonString(documentation.project.kind)}")
    match (documentation.project.repository) {
        case Some(repo) => out.append("|repo=${escapeJsonString(repo.url)}@${escapeJsonString(repo.revision)}")
        case None => out.append("|repo=null")
    }
    out.append("|cfg=${escapeJsonString(documentation.configuration.audience)}:${escapeJsonString(documentation.configuration.lintProfile)}:${escapeJsonString(documentation.configuration.cfgProfile)}")
    out.append("|rev=${escapeJsonString(documentation.documentationRevision)}")
    out.append("|order=${escapeJsonString(projection.apiOrder.cacheKey)}")
    out.append("|sidebar=${contractFingerprint(sidebarIndex)}|css=${contractFingerprint(styleCss)}")
    out.append("|assets="); appendSortedMapPairs(out, assetLookup)
    out.append("|mods=[")
    for (module in documentation.modules) {
        out.append("${escapeJsonString(module.id)}:${escapeJsonString(module.name)}:${escapeJsonString(module.role)}:${escapeJsonString(module.sourcePrefix)}:${nullableString(module.organization)};")
    }
    out.append("]|syms=[")
    let routes = projection.apiRoutes.getOrThrow()
    for (symbol in projection.visibleSymbols) {
        let href = routes.fileHref(symbol.id)
        out.append("${escapeJsonString(symbol.id)}|${escapeJsonString(symbol.kind)}|${escapeJsonString(symbol.qualifiedName)}|")
        out.append("${escapeJsonString(symbol.packageName)}|${escapeJsonString(symbol.moduleId)}|${nullableString(symbol.ownerId)}|")
        out.append("${escapeJsonString(symbol.visibility)}|${escapeJsonString(symbol.headerSpelling)}|${escapeJsonString(href)};")
    }
    out.append("]|choices=[")
    for (choice in routes.selectionPages) {
        out.append("${escapeJsonString(choice.file)}:")
        for (option in choice.symbols) { out.append("${escapeJsonString(option.id)},") }
        out.append(";")
    }
    out.append("]|depr=[")
    let deprecations = projection.deprecations().entries
    let deprKeys = ArrayList<String>()
    for (key in deprecations.keys()) { deprKeys.add(key) }
    sort(deprKeys)
    for (key in deprKeys) {
        out.append("${escapeJsonString(key)}:")
        match (deprecations[key]) {
            case Some(action) =>
                out.append("${escapeJsonString(action.name)}|${escapeJsonString(action.href)}|${escapeJsonString(action.kind)}|")
                appendTypeNavigation(out, action.navigation)
                out.append(";")
            case None => out.append("none;")
        }
    }
    out.append("]|ext=")
    appendExternalDocumentation(out, documentation.externalDocumentation)
    out.append("|meta=")
    appendDocumentationMetadata(out, documentation.metadata)
    out.append("|deps={")
    appendDependencyMetadata(out, documentation)
    out.append("}|files=[")
    for (file in documentation.files) {
        out.append("${escapeJsonString(file.path)}|${escapeJsonString(file.moduleId)}|${escapeJsonString(file.packageName)}|")
        appendSourceProvenance(out, file.provenance)
        out.append(";")
    }
    out.append("]|pages=")
    appendDocumentationPages(out, documentation.pages)
    out.append("|pageDiags=[")
    for (diagnostic in documentation.diagnostics where diagnostic.code == "CJDOC3026") {
        if (let Some(source) <- diagnostic.source) {
            out.append("${escapeJsonString(source.path)};")
        }
    }
    out.append("]|hiddenTypes=[")
    let hiddenTypeKeys = ArrayList<String>()
    for (symbol in projection.allIndex.values()) {
        if (projection.visibleIndex.contains(symbol.id)) { continue }
        hiddenTypeKeys.add("${escapeJsonString(symbol.id)}|${escapeJsonString(symbol.kind)}|${escapeJsonString(symbol.qualifiedName)}|${escapeJsonString(symbol.packageName)}|${escapeJsonString(symbol.moduleId)}")
    }
    sort(hiddenTypeKeys)
    for (key in hiddenTypeKeys) {
        out.append(key)
        out.append(";")
    }
    out.append("]")
}

internal class HtmlRenderCacheContext {
    let cache: RenderPageCache
    let globalDigest: String

    init(cache: RenderPageCache, documentation: DocumentationSet, projection: RenderProjection,
        assetLookup: HashMap<String, String>, sidebarIndex: String, styleCss: String,
        locale: String, docVersion: ?String, readerOnly!: Bool = false) {
        this.cache = cache
        let out = StringBuilder()
        appendGlobalContextDigestInput(out, documentation, projection, assetLookup,
            sidebarIndex, styleCss, locale, docVersion)
        if (readerOnly) { out.append("|reader=1") }
        this.globalDigest = contractFingerprint(out.toString())
    }

    func packagePageKey(pkg: ProjectedPackage, file: String,
        projection: RenderProjection, index: HashMap<String, SymbolDoc>): String {
        let out = StringBuilder()
        out.append("${globalDigest}|pkg|${escapeJsonString(file)}|")
        appendPackage(out, pkg.source)
        var usesSnapshotId = false
        out.append("|syms=[")
        for (symbol in pkg.symbols) {
            if (!projection.catalog.classificationFor(symbol).tags.isEmpty()) { usesSnapshotId = true }
            appendSymbol(out, symbol)
            out.append(",")
        }
        out.append("]|reexportTargets=[")
        for (reExport in pkg.source.reExports) {
            for (binding in reExport.bindings) {
                for (targetId in binding.targetSymbolIds) {
                    if (let Some(target) <- index.get(targetId)) {
                        if (!projection.catalog.classificationFor(target).tags.isEmpty()) { usesSnapshotId = true }
                        appendSymbol(out, target)
                        out.append(",")
                    }
                }
            }
        }
        out.append("]")
        if (usesSnapshotId) {
            out.append("|snap=${escapeJsonString(projection.snapshotId)}")
        }
        contractFingerprint(out.toString())
    }

    func symbolPageKey(symbol: SymbolDoc, pageFile: String, mounted: Bool,
        projection: RenderProjection, index: HashMap<String, SymbolDoc>,
        typeLinkIndex: HtmlTypeLinkIndex): String {
        let out = StringBuilder()
        out.append("${globalDigest}|sym|${escapeJsonString(pageFile)}|m=${mounted}|")
        var usesSnapshotId = !projection.catalog.classificationFor(symbol).tags.isEmpty()
        appendSymbol(out, symbol)
        let owners = visibleOwnerChain(index, symbol)
        out.append("|owners=[")
        let seenContextIds = HashSet<String>()
        let _ = seenContextIds.add(symbol.id)
        for (owner in owners) {
            if (!seenContextIds.add(owner.id)) { continue }
            appendSymbol(out, owner)
            out.append(",")
            if (owner.kind == "extend") {
                for (rel in owner.symbolRelationships) {
                    if (rel.kind == "extensionTarget" && rel.state == "resolved") {
                        if (let Some(targetId) <- rel.targetSymbolId) {
                            if (let Some(target) <- index.get(targetId)) {
                                if (seenContextIds.add(target.id)) {
                                    out.append("extTarget:")
                                    appendSymbol(out, target)
                                    out.append(",")
                                }
                            }
                        }
                    }
                }
            }
        }
        out.append("]")
        out.append("|members=[")
        for (entry in projection.members(symbol).entries) {
            if (!projection.catalog.classificationFor(entry.symbol).tags.isEmpty()) { usesSnapshotId = true }
            out.append("${escapeJsonString(entry.origin)}:")
            if (let Some(declaredBy) <- entry.declaredBy) {
                out.append("${escapeJsonString(declaredBy.id)}|${escapeJsonString(declaredBy.qualifiedName)}|${escapeJsonString(declaredBy.headerSpelling)}:")
            }
            appendSymbol(out, entry.symbol)
            out.append("|mrels=[")
            for (rel in entry.symbol.symbolRelationships) {
                if (let Some(targetId) <- rel.targetSymbolId) {
                    if (let Some(target) <- index.get(targetId)) {
                        let summary = target.documentation.map({ d => d.summary }).getOrDefault({ => "" })
                        out.append("${escapeJsonString(rel.kind)}:${escapeJsonString(target.id)}:${escapeJsonString(summary)};")
                    }
                }
            }
            out.append("]|musages=[")
            for (usage in typeLinkIndex.reverseUsages(entry.symbol.id)) {
                out.append("${escapeJsonString(usage.source.id)}:${escapeJsonString(usage.kind)};")
            }
            out.append("],")
        }
        out.append("]|rels=[")
        for (rel in symbol.symbolRelationships) {
            if (let Some(targetId) <- rel.targetSymbolId) {
                if (let Some(target) <- index.get(targetId)) {
                    let summary = target.documentation.map({ d => d.summary }).getOrDefault({ => "" })
                    out.append("${escapeJsonString(rel.kind)}:${escapeJsonString(target.id)}:${escapeJsonString(summary)};")
                }
            }
        }
        out.append("]|usages=[")
        for (usage in typeLinkIndex.reverseUsages(symbol.id)) {
            out.append("${escapeJsonString(usage.source.id)}:${escapeJsonString(usage.kind)};")
        }
        out.append("]")
        if (usesSnapshotId) {
            out.append("|snap=${escapeJsonString(projection.snapshotId)}")
        }
        contractFingerprint(out.toString())
    }

    func getOrRender(key: String, render: () -> String): String {
        if (let Some(cached) <- cache.lookup(key)) {
            return cached
        }
        let html = render()
        cache.store(key, html)
        html
    }
}
