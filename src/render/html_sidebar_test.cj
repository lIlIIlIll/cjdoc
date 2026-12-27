package cjdoc.render

import cjdoc.render.html.{
    HtmlWriter, RenderProjection, appendHtmlSidebar, renderSidebarIndexScript, sidebarPackageLabels,
    sidebarPageIsCurrent}
import cjdoc.render.routes.{symbolAnchor, label}
import cjdoc.render.codec.validateDocumentationSet
import cjdoc.model.*
import std.collection.*
import std.unittest.*
import std.unittest.testmacro.*

private func sidebarFixtureDocumentation(moduleId: String, packageName: String,
    declarations: Array<SymbolDoc>): DocumentationSet {
    let ids = ArrayList<String>()
    for (symbol in declarations) { ids.add(symbol.id) }
    DocumentationSet(GeneratorInfo("cjdoc", "test"), "complete",
        ProjectInfo("sidebar-fixture"), ConfigurationSnapshot(audience: "external"),
        modules: [ModuleDoc(moduleId, "sidebar-fixture", "root", "",
            packageNames: [packageName])],
        packages: [PackageDoc(packageName, moduleId, symbolIds: ids.toArray())],
        declarations: declarations)
}

private func sidebarFixtureSource(): SourceRange {
    SourceRange("src/fixture.cj", SourcePosition(1, 1, 0), SourcePosition(1, 24, 23))
}

private func renderSidebarHtml(projection: RenderProjection, currentPackagePath: ?String,
    currentSymbol: ?SymbolDoc, currentPagePath: ?String): String {
    let w = HtmlWriter()
    appendHtmlSidebar(w, projection, "../", "en",
        currentPackagePath: currentPackagePath, currentRoute: "api",
        currentSymbol: currentSymbol, currentPagePath: currentPagePath)
    w.toString()
}

@Test
class HtmlSidebarNavigationTest {
    @TestCase
    func pageIdentityNeverUsesFragmentsOrSuffixMatching(): Unit {
        @Expect(sidebarPageIsCurrent("index.html", Some("index.html")))
        @Expect(!sidebarPageIsCurrent("index.html#packages", Some("index.html")))
        @Expect(!sidebarPageIsCurrent("index.html", Some("concepts/index.html")))
        @Expect(!sidebarPageIsCurrent("index.html", None))
        @Expect(!sidebarPageIsCurrent("symbols/owner.html", Some("symbols/member.html")))
        @Expect(!sidebarPageIsCurrent("packages/a.html?x=1", Some("packages/a.html?x=1")))
    }

    @TestCase
    func currentPackageBranchKeepsEveryDeclarationReachable(): Unit {
        let moduleId = "cjdoc:module:v1:sidebar-limit"
        let declarations = ArrayList<SymbolDoc>()
        var selected: ?SymbolDoc = None
        for (index in 0..270) {
            let name = if (index == 269) { "zz_Last" } else { "Item${index}" }
            let symbol = SymbolDoc("sidebar-${index}", "class", name, "fixture.${name}",
                "fixture", moduleId, "public", sidebarFixtureSource(),
                "public class ${name}", SemanticInfo("partial", "ast"))
            declarations.add(symbol)
            if (index == 269) { selected = Some(symbol) }
        }
        let documentation = sidebarFixtureDocumentation(moduleId, "fixture",
            declarations.toArray())
        let projection = RenderProjection(documentation, buildApiRoutes: true)
        let packagePath = "packages/fixture/index.html"
        let selectedPath = projection.symbolFileHref(selected.getOrThrow().id)
        let html = renderSidebarHtml(projection, Some(packagePath),
            selected, Some(selectedPath))

        // The current declaration stays in the bounded server-rendered branch;
        // its full index keeps declarations outside the window reachable without scripts.
        @Expect(html.contains("data-cjdoc-tree-item=\"package\""))
        @Expect(html.contains("data-cjdoc-current-symbol=\"sidebar-269\""))
        @Expect(html.contains("data-cjdoc-current-page=\"${selectedPath}\""))
        @Expect(html.contains("zz_Last"))
        @Expect(html.contains("aria-current=\"page\""))
        @Expect(html.contains("cj-tree__link--ancestor"))
        @Expect(html.contains("data-cjdoc-sidebar-more"))
        @Expect(html.contains("#declarations"))
        let memberOut = renderSidebarHtml(projection, Some(packagePath),
            selected, Some("symbols/member.html"))
        @Expect(!memberOut.contains("aria-current=\"page\""))
        @Expect(memberOut.contains("cj-tree__link--ancestor"))
    }

    @TestCase
    func nestedTypeAndMemberPagesHighlightOnlyTopLevelOwner(): Unit {
        let moduleId = "cjdoc:module:v1:sidebar-nested-owner"
        let packageName = "fixture"
        let path = "src/nested.cj"
        let source = SourceRange(path, SourcePosition(1, 1, 0), SourcePosition(6, 2, 90))
        let idPrefix = "cjdoc:v2:cjdoc%3Amodule%3Av1%3Asidebar-nested-owner::fixture"
        let outerId = idPrefix + "::class:Outer#g0()"
        let innerId = idPrefix + "::Outer::class:Inner#g0()"
        let memberId = idPrefix + "::Outer::Inner::function:render#g0()"
        let semantic = SemanticInfo("partial", "syntax")
        let outer = SymbolDoc(outerId, "class", "Outer", "fixture.Outer",
            packageName, moduleId, "public", source, "public class Outer", semantic)
        let inner = SymbolDoc(innerId, "class", "Inner", "fixture.Outer.Inner",
            packageName, moduleId, "public", source, "public class Inner", semantic,
            ownerId: Some(outerId))
        let unit = TypeRef("primitive", "Unit",
            SemanticType("partial", provider: Some("syntax")))
        let member = SymbolDoc(memberId, "function", "render",
            "fixture.Outer.Inner.render", packageName, moduleId, "public", source,
            "public func render(): Unit", semantic, ownerId: Some(innerId),
            returnType: Some(unit))
        let documentation = DocumentationSet(GeneratorInfo("cjdoc", "test"),
            "complete", ProjectInfo("nested-sidebar"),
            ConfigurationSnapshot(audience: "external"),
            providers: [ProviderInfo("syntax", "1", moduleId, "partial",
                SemanticCapabilities(true, true, true, false, false))],
            modules: [ModuleDoc(moduleId, "nested-sidebar", "root", "",
                packageNames: [packageName])],
            packages: [PackageDoc(packageName, moduleId,
                sourceFiles: [path], symbolIds: [outerId, innerId, memberId])],
            files: [FileDoc(path, moduleId, packageName,
                provenance: SourceProvenance.unavailable("no_project_repository"))],
            declarations: [outer, inner, member])
        validateDocumentationSet(documentation)
        let projection = RenderProjection(documentation, buildApiRoutes: true)
        let packagePath = "packages/${packageName}/index.html"
        let outerPath = projection.symbolFileHref(outer.id)
        for (current in [inner, member]) {
            let currentPath = projection.symbolFileHref(current.id)
            let html = renderSidebarHtml(projection, Some(packagePath),
                Some(current), Some(currentPath))
            @Expect(html.contains("data-cjdoc-current-symbol=\"${outerId}\""))
            @Expect(html.contains("data-cjdoc-current-page=\"${currentPath}\""))
            // The context owner stays a single, reachable ancestor link.
            @Expect(html.split("href=\"../${outerPath}\"").size - 1, 1)
            @Expect(html.contains("cj-tree__link--ancestor"))
            @Expect(!html.contains("aria-current=\"page\""))
            // Nested declarations stay reachable as fragment links on the owner page.
            @Expect(html.contains("../${outerPath}#${symbolAnchor(inner)}"))
        }
        let artifacts = HtmlDocumentationRenderer().render(documentation)
        let nestedPath = projection.symbolFileHref(inner.id)
        var overview = ""
        var nestedPage = ""
        var sidebar = ""
        for (artifact in artifacts) {
            if (artifact.path == "html/index.html") { overview = artifact.content }
            if (artifact.path == "html/" + nestedPath) { nestedPage = artifact.content }
            if (artifact.path == "html/sidebar-index.js") { sidebar = artifact.content }
        }
        @Expect(overview.split("data-cjdoc-reference-symbol=\"" + memberId + "\"").size, 2)
        @Expect(overview.contains("href=\"" + projection.symbolFileHref(member.id) + "\""))
        @Expect(sidebar.contains("\"href\":\"${nestedPath}\",\"members\":[\"${memberId}\"]"))
        @Expect(nestedPage.contains("id=\"" + symbolAnchor(member) + "\""))
    }

    @TestCase
    func memberLinksCarryFragmentsAndNeverClaimPageIdentity(): Unit {
        let moduleId = "cjdoc:module:v1:sidebar-members"
        let source = sidebarFixtureSource()
        let owner = SymbolDoc("type-owner", "class", "Owner", "fixture.Owner",
            "fixture", moduleId, "public", source, "public class Owner",
            SemanticInfo("partial", "ast"))
        let run = SymbolDoc("member-run", "function", "run", "fixture.Owner.run",
            "fixture", moduleId, "public", source, "public func run(): Unit",
            SemanticInfo("partial", "ast"), ownerId: Some("type-owner"))
        let documentation = sidebarFixtureDocumentation(moduleId, "fixture",
            [owner, run])
        let projection = RenderProjection(documentation, buildApiRoutes: true)
        let packagePath = "packages/fixture/index.html"
        let ownerPath = projection.symbolFileHref(owner.id)
        let html = renderSidebarHtml(projection, Some(packagePath),
            Some(owner), Some(ownerPath))

        @Expect(html.contains("data-cjdoc-tree-item=\"member\""))
        @Expect(html.contains("cj-tree__children"))
        // On the owner itself, a fragment cannot reload the document or drop its query.
        @Expect(html.contains("href=\"#${symbolAnchor(run)}\""))
        // Attribute order is fixed by the writer: class, data hook, aria state, href.
        @Expect(html.contains("<a class=\"cj-tree__link\" data-cjdoc-nav-link " +
            "aria-current=\"page\" href=\"../${ownerPath}\">"))
        @Expect(html.contains("data-kind=\"function\""))
    }

    @TestCase
    func authoredGroupOrderDrivesSidebarPreviewLazyPayloadAndCount(): Unit {
        let moduleId = "cjdoc:module:v1:sidebar-authored-order"
        let source = sidebarFixtureSource()
        let metadata = DocumentationMetadata(groups: [
            // The authored order contradicts both group-id and declaration-name
            // order, so only the published group order can produce this preview.
            DocumentationGroupDefinition(moduleId, "fixture", "zz-application",
                "Application API", order: Some(10)),
            DocumentationGroupDefinition(moduleId, "fixture", "aa-generated-spi",
                "Generated SPI", order: Some(20))
        ])
        let application = SymbolDoc("sidebar-zz-application", "class", "ZApplication",
            "fixture.ZApplication", "fixture", moduleId, "public", source,
            "public class ZApplication", SemanticInfo("partial", "ast"),
            documentation: Some(DocComment("raw", "Application entry.", "",
                MarkdownNode("document"), tags: [DocTag("group", "zz-application", "Application API")])))
        let generated = SymbolDoc("sidebar-aa-generated", "class", "AGenerated",
            "fixture.AGenerated", "fixture", moduleId, "public", source,
            "public class AGenerated", SemanticInfo("partial", "ast"),
            documentation: Some(DocComment("raw", "Generated entry.", "",
                MarkdownNode("document"), tags: [DocTag("group", "aa-generated-spi", "Generated SPI")])))
        // A member is reachable through its owner and is not a package entry.
        let member = SymbolDoc("sidebar-mm-member", "function", "render",
            "fixture.ZApplication.render", "fixture", moduleId, "public", source,
            "public func render(): Unit", SemanticInfo("partial", "ast"),
            ownerId: Some(application.id))
        let ids = ArrayList<String>()
        // Publish in the order that contradicts the authored group order, so
        // both insertion order and ASCII name order would put AGenerated first.
        for (symbol in [generated, application, member]) { ids.add(symbol.id) }
        let documentation = DocumentationSet(GeneratorInfo("cjdoc", "test"), "complete",
            ProjectInfo("sidebar-authored-order"), ConfigurationSnapshot(audience: "external"),
            metadata: metadata,
            modules: [ModuleDoc(moduleId, "sidebar-authored-order", "root", "",
                packageNames: ["fixture"])],
            packages: [PackageDoc("fixture", moduleId, symbolIds: ids.toArray())],
            declarations: [generated, application, member])
        let projection = RenderProjection(documentation, buildApiRoutes: true)
        let packagePath = "packages/fixture/index.html"
        let html = renderSidebarHtml(projection, Some(packagePath), None, Some(packagePath))

        // The count is the package body's top-level entry count, never pkg.symbols
        // (which also holds members) and never a nested member total.
        @Expect(html.contains("<span class=\"cj-tree__count\" title=\"Top-level declarations\">2</span>"))
        // The server preview lists the authored 10-application declaration
        // before the alphabetically earlier 20-generated-spi one.
        let applicationIndex = html.indexOf("data-cjdoc-tree-key=\"${application.id}\"")
        let generatedIndex = html.indexOf("data-cjdoc-tree-key=\"${generated.id}\"")
        @Expect(applicationIndex.isSome() && generatedIndex.isSome())
        @Expect(applicationIndex.getOrThrow() < generatedIndex.getOrThrow())
        @Expect(!html.contains("data-cjdoc-tree-key=\"${member.id}\""))

        // The lazy payload expands in that same order, not a second sort.
        let script = renderSidebarIndexScript(projection, "en").toString()
        @Expect(script.contains("\"types\":[\"${application.id}\",\"${generated.id}\"]"))
    }

    @TestCase
    func overloadedTopLevelDeclarationsKeepDistinctVisibleLabels(): Unit {
        let moduleId = "cjdoc:module:v1:sidebar-overloads"
        let source = sidebarFixtureSource()
        let intType = TypeRef("primitive", "Int64", SemanticType("unavailable"))
        let stringType = TypeRef("primitive", "String", SemanticType("unavailable"))
        let numeric = SymbolDoc("makeBox-int", "function", "makeBox", "fixture.makeBox",
            "fixture", moduleId, "public", source, "public func makeBox(value: Int64): Unit",
            SemanticInfo("partial", "ast"), parameters: [ParameterDoc("value", intType)])
        let textual = SymbolDoc("makeBox-string", "function", "makeBox", "fixture.makeBox",
            "fixture", moduleId, "public", source, "public func makeBox(value: String): Unit",
            SemanticInfo("partial", "ast"), parameters: [ParameterDoc("value", stringType)])
        let documentation = sidebarFixtureDocumentation(moduleId, "fixture",
            [numeric, textual])
        let projection = RenderProjection(documentation)
        let labels = sidebarPackageLabels(projection, moduleId, "fixture")
        @Expect(labels["makeBox-int"], "makeBox(Int64)")
        @Expect(labels["makeBox-string"], "makeBox(String)")
    }

    @TestCase
    func duplicateExtensionTargetsHaveDistinctReadableLinks(): Unit {
        let moduleId = "cjdoc:module:v1:sidebar-extension"
        let source = SourceRange("src/fixture.cj", SourcePosition(2, 1, 16),
            SourcePosition(2, 36, 51))
        let pretty = SymbolDoc("ext-pretty", "extend", "Box<String>",
            "fixture.Box<String>", "fixture", moduleId, "public", source,
            "extend Box<String>", SemanticInfo("partial", "ast"))
        let length = SymbolDoc("ext-length", "extend", "Box<String>",
            "fixture.Box<String>", "fixture", moduleId, "public", source,
            "extend Box<String>", SemanticInfo("partial", "ast"))
        let prettyMethod = SymbolDoc("method-pretty", "function", "pretty",
            "fixture.Box.pretty", "fixture", moduleId, "public", source,
            "public func pretty(): String", SemanticInfo("partial", "ast"),
            ownerId: Some("ext-pretty"))
        let lengthMethod = SymbolDoc("method-length", "function", "length",
            "fixture.Box.length", "fixture", moduleId, "public", source,
            "public func length(): Int64", SemanticInfo("partial", "ast"),
            ownerId: Some("ext-length"))
        let emptyFirst = SymbolDoc("empty-first", "extend", "Box<Int64>",
            "fixture.Box<Int64>", "fixture", moduleId, "public", source,
            "extend Box<Int64>", SemanticInfo("partial", "ast"))
        let emptySecond = SymbolDoc("empty-second", "extend", "Box<Int64>",
            "fixture.Box<Int64>", "fixture", moduleId, "public", source,
            "extend Box<Int64>", SemanticInfo("partial", "ast"))
        let documentation = sidebarFixtureDocumentation(moduleId, "fixture",
            [pretty, length, prettyMethod, lengthMethod, emptyFirst, emptySecond])
        let projection = RenderProjection(documentation)
        let labels = sidebarPackageLabels(projection, moduleId, "fixture")
        @Expect(labels["ext-pretty"], "Box<String> · pretty()")
        @Expect(labels["ext-length"], "Box<String> · length()")
        @Expect(labels["empty-first"], "Box<Int64>")
        @Expect(labels["empty-second"], "Box<Int64> · #2")
    }
}

@Test
class HtmlSidebarIndexTest {
    @TestCase
    func publishesVersionThreeNavigationWithSortedKeysAndResolvableTargets(): Unit {
        let moduleId = "cjdoc:module:v1:sidebar-index"
        let source = sidebarFixtureSource()
        let owner = SymbolDoc("type-b", "class", "Box", "fixture.Box",
            "fixture", moduleId, "public", source, "public class Box",
            SemanticInfo("partial", "ast"))
        let second = SymbolDoc("type-a", "class", "Axis", "fixture.Axis",
            "fixture", moduleId, "public", source, "public class Axis",
            SemanticInfo("partial", "ast"))
        let run = SymbolDoc("member-b", "function", "run", "fixture.Box.run",
            "fixture", moduleId, "public", source, "public func run(): Unit",
            SemanticInfo("partial", "ast"), ownerId: Some("type-b"))
        let stop = SymbolDoc("member-a", "function", "stop", "fixture.Box.stop",
            "fixture", moduleId, "public", source, "public func stop(): Unit",
            SemanticInfo("partial", "ast"), ownerId: Some("type-b"))
        let documentation = sidebarFixtureDocumentation(moduleId, "fixture",
            [owner, second, run, stop])
        let projection = RenderProjection(documentation, buildApiRoutes: true)
        let script = renderSidebarIndexScript(projection, "en").toString()
        let packagePath = "packages/fixture/index.html"

        @Expect(script.startsWith("globalThis.__CJDOC_SIDEBAR_INDEX__={\"version\":3,"))
        @Expect(script.endsWith("}};\n"))
        @Expect(script.contains("\"packages\":[{\"id\":\"${packagePath}\""))
        @Expect(script.contains("\"href\":\"${packagePath}\""))
        @Expect(script.contains("\"types\":{\"type-a\":{\"label\":\"Axis\""))
        @Expect(script.contains("\"kind\":\"class\""))
        @Expect(script.contains("\"href\":\"${projection.symbolFileHref(second.id)}\""))
        // The members array keeps reader display order; the JSON object keys are
        // sorted separately and asserted below.
        @Expect(script.contains("\"members\":[\"member-b\",\"member-a\"]"))
        @Expect(script.contains("\"members\":{\"member-a\":{\"label\":\"stop()\""))
        @Expect(script.contains("\"anchor\":\"${symbolAnchor(stop)}\""))
        // Object keys are byte ordered so the shared payload stays deterministic.
        let firstType = script.indexOf("\"type-a\":")
        let lastType = script.indexOf("\"type-b\":")
        @Expect(firstType.isSome() && lastType.isSome())
        @Expect(firstType.getOrThrow() < lastType.getOrThrow())
        let firstMember = script.indexOf("\"member-a\":{\"label\"")
        let lastMember = script.indexOf("\"member-b\":{\"label\"")
        @Expect(firstMember.isSome() && lastMember.isSome())
        @Expect(firstMember.getOrThrow() < lastMember.getOrThrow())
        // Hrefs stay root-relative; the browser adds the per-page prefix.
        @Expect(!script.contains("\"href\":\"../"))
        @Expect(!script.contains("\"deprecated\":"))
    }

    @TestCase
    func sidebarIndexOnlyListsVisibleCanonicalDeprecatedDeclarations(): Unit {
        let moduleId = "cjdoc:module:v1:sidebar-deprecation"
        let declarations = ArrayList<SymbolDoc>()
        for ((name, visibility, deprecated) in [
            ("zed", "public", true), ("normal", "public", false),
            ("alpha", "public", true), ("hidden", "private", true)
        ]) {
            let annotation: Array<AnnotationDoc> = if (deprecated) { [AnnotationDoc("@Deprecated")] } else { [] }
            declarations.add(SymbolDoc("cjdoc:v2:sidebar:" + name, "function", name, "fixture." + name,
                "fixture", moduleId, visibility, sidebarFixtureSource(),
                "${visibility} func ${name}(): Unit", SemanticInfo("partial", "ast"), annotations: annotation))
        }
        let documentation = sidebarFixtureDocumentation(moduleId, "fixture", declarations.toArray())
        let script = renderSidebarIndexScript(RenderProjection(documentation, buildApiRoutes: true), "en").toString()
        @Expect(script.endsWith("\"deprecated\":{\"cjdoc:v2:sidebar:alpha\":null,\"cjdoc:v2:sidebar:zed\":null}};\n"))
        @Expect(!script.contains("cjdoc:v2:sidebar:hidden"))
    }

    @TestCase
    func navigationPayloadEscapesAuthorTextAsJsonStrings(): Unit {
        let moduleId = "cjdoc:module:v1:sidebar-index-plain"
        let owner = SymbolDoc("type-escape", "class", "Box\"quoted\"", "fixture.Box",
            "fixture", moduleId, "public", sidebarFixtureSource(),
            "public class Box", SemanticInfo("partial", "ast"))
        let documentation = sidebarFixtureDocumentation(moduleId, "fixture", [owner])
        let script = renderSidebarIndexScript(
            RenderProjection(documentation, buildApiRoutes: true), "en").toString()
        // The payload is an external JSON literal: quotes are escaped, never raw.
        @Expect(script.contains("\"label\":\"Box\\\"quoted\\\"\""))
        @Expect(!script.contains("Box\"quoted\""))
    }

    @TestCase
    func sidebarLabelTitleAttributeEscapesSpecialCharacters(): Unit {
        let moduleId = "cjdoc:module:v1:sidebar-title-escape"
        let owner = SymbolDoc("type-title-escape", "class", "Box\"<script>", "fixture.Box",
            "fixture", moduleId, "public", sidebarFixtureSource(),
            "public class Box", SemanticInfo("partial", "ast"))
        let documentation = sidebarFixtureDocumentation(moduleId, "fixture", [owner])
        let projection = RenderProjection(documentation, buildApiRoutes: true)
        let html = renderSidebarHtml(projection, Some("packages/fixture/index.html"),
            Some(owner), Some(projection.symbolFileHref(owner.id)))
        @Expect(html.contains("title=\"Box&quot;&lt;script&gt;\""))
        @Expect(!html.contains("<script>"))
    }
}
