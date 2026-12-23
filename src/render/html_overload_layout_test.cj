package cjdoc.render

import cjdoc.render.foundation.RenderArtifact
import cjdoc.render.html.RenderProjection
import cjdoc.render.routes.{
    ApiHtmlRoutes, ApiRouteProjection, apiHtmlFileHref, docBlockAnchor, historicalPackagePagePath,
    historicalSymbolPagePath, label, pageRootPrefix, portableFileNameKey, symbolAnchor, symbolReadablePagePath}
import cjdoc.render.codec.{decodeDocIr, encodeDocIr}
import cjdoc.model.*
import cjdoc.render.browser.htmlReaderBundle
import std.collection.*
import std.unittest.*
import std.unittest.testmacro.*

private let OVERLOAD_LAYOUT_PREFIX = "cjdoc:v2:cjdoc%3Amodule%3Av1%3Aoverload-layout::fixture::"
private let CATALOG_ID = OVERLOAD_LAYOUT_PREFIX + "class:Catalog#g0()"
private let ADD_INT_ID = OVERLOAD_LAYOUT_PREFIX + "Catalog::function:add#g0(Int64,Int64)"
private let ADD_STRING_ID = OVERLOAD_LAYOUT_PREFIX + "Catalog::function:add#g0(String)"
private let ADD_ARRAY_ID = OVERLOAD_LAYOUT_PREFIX + "Catalog::function:addAll#g0(Array)"

private func overloadLayoutDocumentation(replacement!: ?String = None): DocumentationSet {
    let moduleId = "cjdoc:module:v1:overload-layout"
    let ownerId = CATALOG_ID
    let intId = ADD_INT_ID
    let stringId = ADD_STRING_ID
    let arrayId = ADD_ARRAY_ID
    let source = SourceRange("src/catalog.cj", SourcePosition(1, 1, 0),
        SourcePosition(1, 42, 41))
    let intType = TypeRef("primitive", "Int64", SemanticType("unavailable"))
    let stringType = TypeRef("primitive", "String", SemanticType("unavailable"))
    let arrayType = TypeRef("generic", "Array<String>", SemanticType("unavailable"),
        arguments: [stringType])
    let owner = SymbolDoc(ownerId, "class", "Catalog", "fixture.Catalog", "fixture",
        moduleId, "public", source, "public class Catalog", SemanticInfo("partial", "ast"))
    let intTags = ArrayList<DocTag>([
        DocTag("throws", "IllegalArgumentException", "radix must equal 10"),
        DocTag("postcondition", "", "new entry matches value.toString()")
    ])
    if (let Some(subject) <- replacement) {
        intTags.add(DocTag("deprecated", "", ""))
        intTags.add(DocTag("replacement", subject, "", referenceState: "resolved",
            targetSymbolId: Some(stringId), navigation: Some(TypeNavigation("resolved", "exact", "captured target",
                symbolKey: stringId, url: historicalSymbolPagePath(stringId)))))
    }
    let intAdd = SymbolDoc(intId, "function", "add", "fixture.Catalog.add", "fixture",
        moduleId, "public", source, "public func add(value: Int64, radix!: Int64 = 10): Unit",
        SemanticInfo("partial", "ast"), ownerId: Some(ownerId),
        parameters: [
            ParameterDoc("value", intType, documentation: Some("Integer input")),
            ParameterDoc("radix", intType, documentation: Some("Only base ten is supported"),
                defaultExpression: Some("10"))
        ], documentation: Some(DocComment("raw", "Append an integer", "",
            MarkdownNode("document"), tags: intTags.toArray())))
    let stringAdd = SymbolDoc(stringId, "function", "add", "fixture.Catalog.add", "fixture",
        moduleId, "public", source, "public func add(value!: String = \"<b>\"): Unit",
        SemanticInfo("partial", "ast"), ownerId: Some(ownerId),
        parameters: [ParameterDoc("value", stringType, documentation: Some("Text input"),
            defaultExpression: Some("\"<b>\""))],
        documentation: Some(DocComment("raw", "Append a string", "",
            MarkdownNode("document"))))
    let addAll = SymbolDoc(arrayId, "function", "addAll", "fixture.Catalog.addAll", "fixture",
        moduleId, "public", source, "public func addAll(entries: Array<String>): Unit",
        SemanticInfo("partial", "ast"), ownerId: Some(ownerId),
        parameters: [ParameterDoc("entries", arrayType)],
        documentation: Some(DocComment("raw", "Append multiple strings", "",
            MarkdownNode("document"))))
    DocumentationSet(GeneratorInfo("cjdoc", "test"), "complete",
        ProjectInfo("overload-layout"), ConfigurationSnapshot(lintProfile: "off"),
        providers: [ProviderInfo("ast", "builtin", moduleId, "partial",
            SemanticCapabilities(false, false, false, false, false))],
        modules: [ModuleDoc(moduleId, "overload-layout", "root", "",
            packageNames: ["fixture"])],
        packages: [PackageDoc("fixture", moduleId,
            sourceFiles: ["src/catalog.cj"],
            symbolIds: [ownerId, intId, stringId, arrayId])],
        files: [FileDoc("src/catalog.cj", moduleId, "fixture")],
        declarations: [owner, intAdd, stringAdd, addAll])
}

private func overloadLayoutContent(artifacts: Array<RenderArtifact>, path: String): String {
    for (artifact in artifacts where artifact.path == path) { return artifact.content }
    throw IllegalArgumentException("missing overload layout artifact")
}

// Route allocation sees the same visible declaration set the HTML renderer does.
private func routeAllocationProjection(declarations: Array<SymbolDoc>,
    pages!: Array<DocumentationPage> = [], routeProjection!: ApiRouteProjection = ReadablePackages,
    legacyRoutesMatch!: (ApiHtmlRoutes) -> Bool = { _ => true }):
    (RenderProjection, HashMap<String, String>) {
    let ids = ArrayList<String>()
    for (symbol in declarations) { ids.add(symbol.id) }
    let documentation = DocumentationSet(GeneratorInfo("cjdoc", "test"), "complete",
        ProjectInfo("route-allocation"), ConfigurationSnapshot(audience: "external",
            lintProfile: "off"),
        modules: [ModuleDoc("cjdoc:module:v1:route-allocation", "route-allocation", "root", "",
            packageNames: ["fixture"])],
        packages: [PackageDoc("fixture", "cjdoc:module:v1:route-allocation",
            sourceFiles: ["src/api.cj"], symbolIds: ids.toArray())],
        files: [FileDoc("src/api.cj", "cjdoc:module:v1:route-allocation", "fixture")],
        declarations: declarations, pages: pages)
    let projection = RenderProjection(documentation, buildApiRoutes: true, routeProjection: routeProjection,
        legacyRoutesMatch: legacyRoutesMatch)
    let paths = HashMap<String, String>()
    for (symbol in declarations where projection.visibleIndex.contains(symbol.id)) {
        paths[symbol.id] = projection.symbolFileHref(symbol.id)
    }
    (projection, paths)
}

@Test
class HtmlOverloadContractLayoutTest {
    @TestCase
    func replayRequiresTheAuthorSelectorToProveTheSameOverload(): Unit {
        for ((subject, allowed) in [("fixture.Catalog.add(String)", true),
            ("fixture.Catalog.add", false), ("fixture.Catalog.addAll", false),
            ("fixture.Catalog.add(Int64, Int64)", false)]) {
            let documentation = decodeDocIr(encodeDocIr(overloadLayoutDocumentation(
                replacement: Some(subject))))
            let projection = RenderProjection(documentation, buildApiRoutes: true)
            let owner = renderTestDeclaration(documentation, CATALOG_ID)
            let expected = renderTestDeclaration(documentation, ADD_STRING_ID)
            let ownerPath = projection.symbolFileHref(owner.id)
            let targetPath = pageRootPrefix(ownerPath) + projection.symbolFileHref(expected.id)
            let rendered = overloadLayoutContent(HtmlDocumentationRenderer().render(documentation), "html/" + ownerPath)
            @Expect(rendered.contains(">Some overloads deprecated</span>"))
            @Expect(rendered.split(">Deprecated</span>").size - 1, 2) // member and sidebar
            @Expect(rendered.contains("class=\"cj-replacement\" href=\"" + targetPath + "\""), allowed)
            let firstSummary = rendered.split("cj-member__summary", 2)[1].split("</summary>", 2)[0]
            @Expect(!firstSummary.contains("cj-replacement"))
        }
    }

    @TestCase
    func overloadBoundaryDoesNotAbsorbOtherMemberNames(): Unit {
        let documentation = overloadLayoutDocumentation()
        let owner = renderTestDeclaration(documentation, CATALOG_ID)
        let addAll = renderTestDeclaration(documentation, ADD_ARRAY_ID)
        let artifacts = HtmlDocumentationRenderer().render(documentation)
        let projection = RenderProjection(documentation, buildApiRoutes: true)
        let ownerPath = projection.symbolFileHref(owner.id)
        var html = ""
        for (artifact in artifacts) {
            if (artifact.path == "html/${ownerPath}") { html = artifact.content }
        }
        @Expect(!html.isEmpty(), true)
        // One role="group" wrapper per overload family, never one per member.
        @Expect(html.split("data-cjdoc-overload-group").size, 2)
        @Expect(html.contains("data-overload-total=\"2\""), true)
        @Expect(html.contains("aria-labelledby=\"overloads-"), true)
        @Expect(html.split("data-member-name=\"add\"").size, 3)
        // Distinct signatures, not just the shared "add" name, must appear
        // in the page outline for readers choosing between overloads.
        @Expect(html.contains("data-cjdoc-toc-label=\"add(Int64"), true)
        @Expect(html.contains("data-cjdoc-toc-label=\"add(String"), true)

        // A member is a native <details> whose summary is the signature line.
        @Expect(html.contains("</div>\n<div class=\"cj-member-row\"><details class=\"cj-member\"" +
            " id=\"${symbolAnchor(addAll)}\""), true)
        @Expect(html.contains("data-member-name=\"addAll\""), true)
        @Expect(html.contains("id=\"${symbolAnchor(addAll)}-summary\""), true)
        @Expect(html.contains("aria-labelledby=\"${symbolAnchor(addAll)}-actions-group-label " +
            "${symbolAnchor(addAll)}-summary\""), true)
        @Expect(html.contains("aria-controls=\"${symbolAnchor(addAll)}-actions\""), true)
        @Expect(html.contains("class=\"cj-signature-inline cj-member__signature\""), true)
        @Expect(html.contains("class=\"cj-params__declaration\""), true)
        @Expect(html.contains("Int64</code></span> " +
            "<span class=\"cj-params__default\">= <code>10</code></span>"), true)
        @Expect(html.contains("String</code></span> " +
            "<span class=\"cj-params__default\">= <code>&quot;&lt;b&gt;&quot;</code></span>"), true)
        @Expect(html.contains("Only base ten is supported"), true)
        @Expect(html.contains("id=\"${docBlockAnchor(addAll, "parameters")}\""), true)
        @Expect(html.contains("<dl class=\"cj-throws\""), true)
        @Expect(html.contains("class=\"cj-throws__row\""), true)
        @Expect(html.contains("radix must equal 10"), true)
        // A member detail heading follows its real structural parent. This
        // page has no custom group, so the chain is kind H2 -> overload H3 ->
        // detail H4: the contract inside an overload family is one level below
        // the overload title instead of tying with it.
        @Expect(html.contains(">Postcondition</h4>"), true)
        @Expect(html.contains(">Postcondition</h3>"), false)
        @Expect(html.contains("new entry matches value.toString()"), true)
        @Expect(!html.contains(">Behavior contracts</h3>"), true)
        @Expect(!html.contains(">Behavior contracts</h4>"), true)
    }

    @TestCase
    func memberScriptsKeepTheDataHookContract(): Unit {
        // The controller implementation is free to change, but the hooks the
        // server markup exposes are a contract and must keep being consumed.
        let bundle = htmlReaderBundle(false)
        for (hook in ["data-cjdoc-overload-group", "data-cjdoc-member-actions",
            "data-cjdoc-member-filter", "data-cjdoc-member-origin",
            "data-cjdoc-members-expand", "data-cjdoc-members-collapse",
            "data-cjdoc-copy-link", "data-cjdoc-copy-status"]) {
            @Expect(bundle.contains(hook), true)
        }
    }

    @TestCase
    func memberRowsKeepStableAnchorsAndActionChains(): Unit {
        let documentation = overloadLayoutDocumentation()
        let owner = renderTestDeclaration(documentation, CATALOG_ID)
        let intAdd = renderTestDeclaration(documentation, ADD_INT_ID)
        let artifacts = HtmlDocumentationRenderer().render(documentation)
        let projection = RenderProjection(documentation, buildApiRoutes: true)
        let ownerPath = projection.symbolFileHref(owner.id)
        let intAddPath = projection.symbolFileHref(intAdd.id)
        var html = ""
        for (artifact in artifacts) {
            if (artifact.path == "html/${ownerPath}") { html = artifact.content }
        }
        let anchor = symbolAnchor(intAdd)
        @Expect(html.contains("role=\"group\""), true)
        @Expect(html.contains("data-cjdoc-member-actions"), true)
        @Expect(html.contains("data-cjdoc-member-actions-toggle"), true)
        // The inline member copy resolves to that overload's own canonical page,
        // relative to the owning type page, not to the type page itself.
        @Expect(html.contains("data-cjdoc-copy-link=\"" +
            pageRootPrefix(ownerPath) + intAddPath + "\""), true)
        // The old readable slug stays a real redirect alias for this overload.
        let alias = symbolReadablePagePath(intAdd)
        @Expect(overloadLayoutContent(artifacts, "html/" + alias).contains(
            "data-cjdoc-route=\"symbol-alias\""), true)
        @Expect(overloadLayoutContent(artifacts, "html/" + alias).contains(
            pageRootPrefix(alias) + intAddPath), true)
        @Expect(html.contains("id=\"${anchor}-actions-copy-label\""), true)
        @Expect(html.contains("id=\"${anchor}-actions-standalone-label\""), true)
        @Expect(html.contains("data-cjdoc-copy-status"), true)
        // Legacy vocabulary must not come back.
        for (legacy in ["class=\"member-row\"", "class=\"declaration-summary member-detail\"",
            "class=\"declaration-signature\"", "class=\"parameter-declaration\"",
            "class=\"type-link\"", "class=\"signature-block\"", "class=\"member-detail-actions\"",
            "class=\"member-browser-toolbar\"", "class=\"parameter-row\""]) {
            @Expect(html.contains(legacy), false)
        }
    }

    // Route allocation is an identity problem: same-name declarations that are
    // not overloads must not share a body, hidden declarations get no route, and
    // input order never moves a declaration. Cross-kind name twins, an overload
    // family and a filtered member in one fixture cover that boundary.
    @TestCase
    func routeAllocationSeparatesKindsOverloadsAndHiddenMembers(): Unit {
        let moduleId = "cjdoc:module:v1:route-allocation"
        let prefix = "cjdoc:v2:cjdoc%3Amodule%3Av1%3Aroute-allocation::fixture::"
        let source = SourceRange("src/api.cj", SourcePosition(1, 1, 0), SourcePosition(1, 24, 23))
        let semantic = SemanticInfo("partial", "ast")
        let typeTwin = SymbolDoc(prefix + "class:makeBox#g0()", "class", "makeBox",
            "fixture.makeBox", "fixture", moduleId, "public", source,
            "public class makeBox", semantic)
        let functionTwin = SymbolDoc(prefix + "function:makeBox#g0()", "function", "makeBox",
            "fixture.makeBox", "fixture", moduleId, "public", source,
            "public func makeBox(): Unit", semantic)
        let intAdd = SymbolDoc(prefix + "function:add#g0(Int64)", "function", "add",
            "fixture.add", "fixture", moduleId, "public", source,
            "public func add(value: Int64): Unit", semantic,
            parameters: [ParameterDoc("value", TypeRef("primitive", "Int64",
                SemanticType("unavailable")))])
        let stringAdd = SymbolDoc(prefix + "function:add#g0(String)", "function", "add",
            "fixture.add", "fixture", moduleId, "public", source,
            "public func add(value: String): Unit", semantic,
            parameters: [ParameterDoc("value", TypeRef("primitive", "String",
                SemanticType("unavailable")))])
        let hidden = SymbolDoc(prefix + "function:secret#g0()", "function", "secret",
            "fixture.secret", "fixture", moduleId, "private", source,
            "private func secret(): Unit", semantic)

        let ordered = [typeTwin, functionTwin, intAdd, stringAdd, hidden]
        let reversed = [hidden, stringAdd, intAdd, functionTwin, typeTwin]
        let (projection, paths) = routeAllocationProjection(ordered.toArray())
        let (_, reversedPaths) = routeAllocationProjection(reversed.toArray())
        @Expect(paths.size, 4)
        // Swapping the input order cannot move any declaration's address.
        let forward = ArrayList<String>()
        let backward = ArrayList<String>()
        for (symbol in ordered) {
            if (let Some(path) <- paths.get(symbol.id)) { forward.add(symbol.id + "|" + path) }
            if (let Some(path) <- reversedPaths.get(symbol.id)) { backward.add(symbol.id + "|" + path) }
        }
        @Expect(forward.size, 4)
        @Expect(backward.toArray(), forward.toArray())

        // Cross-kind name twins are distinct identities, not overloads: neither
        // may occupy the bare `makeBox/` URL the other could claim.
        let typePath = paths[typeTwin.id]
        let functionPath = paths[functionTwin.id]
        @Expect(typePath != functionPath, true)
        @Expect(typePath != "fixture/makeBox/index.html", true)
        @Expect(functionPath != "fixture/makeBox/index.html", true)

        // Overloads share one signature-choice page and get distinct bodies.
        let intPath = paths[intAdd.id]
        let stringPath = paths[stringAdd.id]
        @Expect(intPath != stringPath, true)
        // Overload signatures are readable directories, not opaque digests.
        @Expect(intPath, "fixture/add/signature-Int64/index.html")
        @Expect(stringPath, "fixture/add/signature-String/index.html")
        var choiceFile = ""
        var choiceSymbols = 0
        for (choice in projection.apiRoutes.getOrThrow().selectionPages where
            choice.file == "fixture/add/index.html") {
            choiceFile = choice.file
            choiceSymbols = choice.symbols.size
        }
        @Expect(choiceFile, "fixture/add/index.html")
        @Expect(choiceSymbols, 2)
        // The choice page is its own page identity, not a fabricated SymbolId.
        for (symbol in ordered where projection.visibleIndex.contains(symbol.id)) {
            @Expect(projection.symbolFileHref(symbol.id) != "fixture/add/index.html", true)
        }

        // A filtered declaration is outside the audience: it owns no body.
        @Expect(projection.visibleIndex.contains(hidden.id), false)
        @Expect(projection.apiRoutes.getOrThrow().filePath(hidden.id).isNone(), true)
        // Every published body is a real directory index below the document root.
        for ((_, path) in paths) {
            @Expect(path.endsWith("/index.html"), true)
            @Expect(!path.startsWith("symbols/"), true)
            @Expect(!path.contains(".."), true)
        }
    }

    @TestCase
    func overloadRoutesKeepCanonicalTypeWhenSourceSpellingCollides(): Unit {
        let moduleId = "cjdoc:module:v1:route-allocation"
        let source = SourceRange("src/api.cj", SourcePosition(1, 1, 0), SourcePosition(1, 24, 23))
        let overload = { canonical: String, spelling: String, kind: String =>
            SymbolDoc("cjdoc:v2:cjdoc%3Amodule%3Av1%3Aroute-allocation::fixture::function:set#g0(${canonical})",
                "function", "set", "fixture.set", "fixture", moduleId, "public", source,
                "public func set(value: ${spelling}): Unit", SemanticInfo("partial", "ast"),
                parameters: [ParameterDoc("value", TypeRef(kind, spelling,
                    SemanticType("resolved", canonical: Some(canonical), provider: Some("ast"))))])
        }
        let earlier = overload("a.Token", "Token", "named")
        let existing = overload("b.Token", "Token", "named")
        let integer = overload("Int64", "Int64", "primitive")
        let (_, before) = routeAllocationProjection([existing, integer])
        let (_, after) = routeAllocationProjection([earlier, existing, integer])
        @Expect(after[existing.id], before[existing.id])
        @Expect(after[earlier.id] != after[existing.id], true)
        @Expect(after[integer.id], "fixture/set/signature-Int64/index.html")
        @Expect(after[existing.id].startsWith("fixture/set/signature-"), true)

        let (_, historical) = routeAllocationProjection([existing, integer], routeProjection: ReadablePackagesV3)
        @Expect(historical[integer.id], "fixture/set/signature-1/index.html")
        @Expect(historical[existing.id], "fixture/set/signature-2/index.html")

        // The original publisher used the same read version but named each
        // overload by the first twelve hex digits of its symbol ID's SHA-256.
        let intPath = "fixture/set/~944a7fa69028/index.html"
        let namedPath = "fixture/set/~7616db3e9942/index.html"
        for (version in [ApiRouteProjection.ReadableSymbols, ApiRouteProjection.ReadablePackagesV3]) {
            let (_, replay) = routeAllocationProjection([existing, integer], routeProjection: version,
                legacyRoutesMatch: { routes =>
                    routes.filePath(integer.id) == Some(intPath) && routes.filePath(existing.id) == Some(namedPath)
                })
            @Expect(replay[integer.id], intPath)
            @Expect(replay[existing.id], namedPath)
        }
    }

    @TestCase
    func flatExtensionReplaySurvivesAnImpossibleSubtreeLayout(): Unit {
        let moduleId = "cjdoc:module:v1:route-allocation"
        let source = SourceRange("src/api.cj", SourcePosition(1, 1, 0), SourcePosition(1, 24, 23))
        let declarations = ArrayList<SymbolDoc>()
        for (name in ["Foo", "foo", "FOO"]) {
            let id = "extend:${name}"
            declarations.add(SymbolDoc(id, "extend", name, "fixture.${name}", "fixture", moduleId, "public",
                source, "extend ${name}", SemanticInfo("partial", "ast")))
            declarations.add(SymbolDoc("member:${name}", "function", "get", "fixture.${name}.get", "fixture",
                moduleId, "public", source, "public func get(): Unit", SemanticInfo("partial", "ast"),
                ownerId: Some(id)))
        }
        for (version in [ApiRouteProjection.ReadableSymbols, ApiRouteProjection.ReadablePackagesV3]) {
            let (_, paths) = routeAllocationProjection(declarations.toArray(), routeProjection: version)
            for (name in ["Foo", "foo", "FOO"]) {
                let path = paths["extend:${name}"]
                @Expect(path.startsWith("fixture/${name}~"))
                @Expect(paths["member:${name}"], path.removeSuffix("index.html") + "get/index.html")
            }
        }
    }

    @TestCase
    func canonicalUnicodeClaimsProtectBothApiAndAuthoredRoutes(): Unit {
        let moduleId = "cjdoc:module:v1:route-allocation"
        let source = SourceRange("src/api.cj", SourcePosition(1, 1, 0), SourcePosition(1, 24, 23))
        let declare = { name: String =>
            SymbolDoc("route:" + name, "class", name, "fixture." + name, "fixture", moduleId,
                "public", source, "public class " + name, SemanticInfo("partial", "ast"))
        }
        let page = { id: String, directory: String =>
            DocumentationPage(id, "docs/" + id + ".md", "fixture/" + directory + "/index.html",
                id, "guide", "", MarkdownNode("document"))
        }
        // Greek tonos/oxia are canonically equivalent, without combining marks
        // in either declaration name. Authored paths need not be canonical.
        let names = ["ά", "ά", "Hậ", "가", "解析", "नमस्ते", "हिन्दी", "A\u{030a}", "Å"]
        let symbols = names.map(declare)
        let pages = [page("accented", "Ha\u{0302}\u{0323}"), page("hangul", "가")]
        let (projection, _) = routeAllocationProjection(symbols, pages: pages)
        let routes = projection.apiRoutes.getOrThrow()
        for (name in names[..4]) {
            @Expect(routes.filePath("route:" + name).getOrThrow().startsWith("fixture/" + name + "~"), true)
        }
        for (name in names[4..7]) {
            @Expect(routes.filePath("route:" + name), Some("fixture/${name}/index.html"))
        }
        for (name in names[7..]) {
            @Expect(routes.filePath("route:" + name).getOrThrow().startsWith("fixture/${name}~"))
        }
        // Once a filesystem normalizes the names, only the suffixes distinguish each pair.
        for ((first, second) in [("ά", "ά"), ("A\u{030a}", "Å")]) {
            let left = routes.filePath("route:" + first).getOrThrow()
            let right = routes.filePath("route:" + second).getOrThrow()
            @Expect(left.removePrefix("fixture/${first}~") != right.removePrefix("fixture/${second}~"))
            @Expect(portableFileNameKey(left) != portableFileNameKey(right))
        }
        for (version in [ApiRouteProjection.ReadableSymbols, ApiRouteProjection.ReadablePackagesV3]) {
            // Both original publishers already decomposed Hangul for filename claims.
            for (flat in [false, true]) {
                let (historical, _) = routeAllocationProjection([declare("가")], pages: [page("hangul", "가")],
                    routeProjection: version, legacyRoutesMatch: { _ => !flat })
                let route = historical.apiRoutes.getOrThrow().filePath("route:가").getOrThrow()
                @Expect(route.startsWith("fixture/가~"))
            }
            let (_, legacy) = routeAllocationProjection([declare("नमस्ते")], routeProjection: version)
            @Expect(legacy["route:नमस्ते"], "fixture/~ddb08d77c2d511947652161b35987022711aa216387b041dd459a03eb66a8304/index.html")
        }
    }

    @TestCase
    func packageRoutesKeepPortableIdentityAndAuthoredFiles(): Unit {
        let cases = [("a", "pocketkit"), ("a", "pocketkit.authoring"),
            ("a", "twin"), ("b", "twin"), ("a", "Upper.a"), ("a", "upper.b"),
            ("a", "Hậ"), ("a", "Ha\u{0302}\u{0323}"), ("a", "guide"), ("a", "blocked.child"),
            ("a", "解析"), ("a", "नमस्ते"), ("a", "con"), ("a", ""), ("a", "../unsafe"),
            ("a", "very_long_package_name_very_long_package_name_very_long_package_name_very_long_package_name_very_long_package_name")]
        let page = { id: String, route: String =>
            DocumentationPage(id, "docs/" + id + ".md", route, id, "guide", "", MarkdownNode("document"))
        }
        let docs = DocumentationSet(GeneratorInfo("cjdoc", "test"), "complete",
            ProjectInfo("route-allocation"), ConfigurationSnapshot(lintProfile: "off"),
            pages: [page("guide", "packages/guide/index.html"), page("file", "packages/blocked")])
        let forward = ArrayList<PackageDoc>()
        let backward = ArrayList<PackageDoc>()
        for (i in 0..cases.size) {
            let (moduleId, name) = cases[i]
            forward.add(PackageDoc(name, moduleId))
            let (reversedId, reversedName) = cases[cases.size - i - 1]
            backward.add(PackageDoc(reversedName, reversedId))
        }
        let routes = { packages: ArrayList<PackageDoc>, projection: ApiRouteProjection =>
            ApiHtmlRoutes(docs, HashMap<String, SymbolDoc>(), HashMap<String, ArrayList<SymbolDoc>>(),
                packages.toArray(), projection)
        }
        let current = routes(forward, ReadablePackages)
        let reversed = routes(backward, ReadablePackages)
        let historical = routes(forward, ReadableSymbols)
        let seen = HashSet<String>()
        for ((moduleId, name) in cases) {
            let path = current.packageFile(moduleId, name)
            @Expect(path, reversed.packageFile(moduleId, name))
            @Expect(seen.add(portableFileNameKey(path)))
            @Expect(path.size <= 116 && path.startsWith("packages/") && path.endsWith("/index.html"))
            @Expect(!path.contains(".."))
            @Expect(historical.packageFile(moduleId, name), historicalPackagePagePath(moduleId, name))
        }
        @Expect(current.packageFile("a", "pocketkit"), "packages/pocketkit/index.html")
        @Expect(current.packageFile("a", "नमस्ते"), "packages/नमस्ते/index.html")
        @Expect(routes(forward, ReadablePackagesV3).packageFile("a", "नमस्ते").startsWith("packages/~"))
        @Expect(current.packageFile("a", "pocketkit.authoring"), "packages/pocketkit/authoring/index.html")
        @Expect(apiHtmlFileHref(current.packageFile("a", "解析")), "packages/%E8%A7%A3%E6%9E%90/index.html")
        @Expect(current.packageFile("a", "twin").startsWith("packages/twin~"))
        @Expect(current.packageFile("b", "twin").startsWith("packages/twin~"))
        @Expect(!current.packageFile("a", "Upper.a").startsWith("packages/Upper/"))
        @Expect(!current.packageFile("a", "upper.b").startsWith("packages/upper/"))
        @Expect(current.packageFile("a", "Hậ").startsWith("packages/Hậ~"))
        @Expect(current.packageFile("a", "guide").startsWith("packages/guide~"))
        @Expect(!current.packageFile("a", "blocked.child").startsWith("packages/blocked/"))
        @Expect(current.packageFile("a", "con"), "packages/~636f6e/index.html")
    }
}
