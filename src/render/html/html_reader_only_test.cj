protected package cjdoc.render.html

import cjdoc.render.foundation.{RenderArtifactCollector, RenderArtifact, ReportAttachmentView}
import cjdoc.render.routes.{historicalPackagePagePath, symbolPagePath, symbolReadablePagePath}
import cjdoc.render.search.{DocumentationSearchProjection, searchContractLimits, searchStaticProfileName}
import cjdoc.model.*
import std.collection.*
import std.unittest.*
import std.unittest.testmacro.*

private let READER_ONLY_MODULE_ID = "cjdoc:module:v1:reader-only"
private let READER_ONLY_FUNC_A_ID =
    "cjdoc:v2:cjdoc%3Amodule%3Av1%3Areader-only::demo::function:run#g0(Int64)"
private let READER_ONLY_FUNC_B_ID =
    "cjdoc:v2:cjdoc%3Amodule%3Av1%3Areader-only::demo::function:run#g0(String)"

private func readerOnlySource(line: Int64): SourceRange {
    SourceRange("src/run.cj", SourcePosition(line, 1, line * 16),
        SourcePosition(line, 32, line * 16 + 31))
}

private func readerOnlyFixture(): DocumentationSet {
    let runInt = SymbolDoc(READER_ONLY_FUNC_A_ID, "function", "run", "demo.run", "demo",
        READER_ONLY_MODULE_ID, "public", readerOnlySource(1), "public func run(x: Int64): Unit",
        SemanticInfo("partial", "ast"))
    let runStr = SymbolDoc(READER_ONLY_FUNC_B_ID, "function", "run", "demo.run", "demo",
        READER_ONLY_MODULE_ID, "public", readerOnlySource(2), "public func run(x: String): Unit",
        SemanticInfo("partial", "ast"))
    let diagnostics = [
        Diagnostic("warning", "CJDOC1001", "sample warning message",
            source: Some(readerOnlySource(1))),
        Diagnostic("error", "CJDOC1002", "sample error message",
            source: Some(readerOnlySource(2)))
    ]
    DocumentationSet(GeneratorInfo("cjdoc", "test"), "complete",
        ProjectInfo("reader-only"), ConfigurationSnapshot(audience: "external",
            lintProfile: "off"),
        modules: [ModuleDoc(READER_ONLY_MODULE_ID, "reader-only", "root", "",
            packageNames: ["demo"])],
        packages: [PackageDoc("demo", READER_ONLY_MODULE_ID,
            sourceFiles: ["src/run.cj"],
            symbolIds: [READER_ONLY_FUNC_A_ID, READER_ONLY_FUNC_B_ID])],
        files: [FileDoc("src/run.cj", READER_ONLY_MODULE_ID, "demo")],
        declarations: [runInt, runStr],
        diagnostics: diagnostics)
}

private func readerOnlySearchProjection(documentation: DocumentationSet): DocumentationSearchProjection {
    DocumentationSearchProjection(
        searchStaticProfileName(), "snap-reader-only", "src-reader-only",
        documentation.documentationRevision, "en", "external", "default",
        "complete", documentation.project.name, searchContractLimits(),
        "content-reader-only")
}

private func artifactMap(artifacts: Array<RenderArtifact>): HashMap<String, String> {
    let map = HashMap<String, String>()
    for (artifact in artifacts) {
        map[artifact.path] = artifact.content
    }
    map
}

@Test
class HtmlReaderOnlyTest {
    @TestCase
    func readerOnlySuppressesAliasesAndOmittedFileLinksWhileRetainingCanonicalPages(): Unit {
        let documentation = readerOnlyFixture()
        let projection = RenderProjection(documentation, buildApiRoutes: true)
        let routes = projection.apiRoutes.getOrThrow()
        let pkg = projection.packages[0]
        let canonicalPkgPath = "html/" + projection.packageFile(pkg.source.moduleId, pkg.source.name)
        let legacyPkgPath = "html/" + historicalPackagePagePath(pkg.source.moduleId, pkg.source.name)
        let symA = projection.visibleIndex[READER_ONLY_FUNC_A_ID]
        let canonicalSymPath = "html/" + routes.filePath(symA.id).getOrThrow()
        let aliasAPath = "html/" + symbolPagePath(symA)
        let aliasBPath = "html/" + symbolReadablePagePath(symA)

        let readerCollector = RenderArtifactCollector()
        appendHtmlArtifacts(readerCollector, documentation,
            { => readerOnlySearchProjection(documentation) }, projection,
            locale: "en", readerOnly: true)
        let reader = artifactMap(readerCollector.toArray())

        // Suppressed legacy aliases and alias helper script.
        @Expect(reader.contains("html/symbol-alias.js"), false)
        @Expect(reader.contains(legacyPkgPath), false)
        @Expect(reader.contains(aliasAPath), false)
        @Expect(reader.contains(aliasBPath), false)

        // Retained canonical pages, search, navigation, and overload selection pages.
        @Expect(reader.contains("html/index.html"), true)
        @Expect(reader.contains("html/search-index.json"), true)
        @Expect(reader.contains("html/search-index.js"), true)
        @Expect(reader.contains("html/sidebar-index.js"), true)
        @Expect(reader.contains("html/search.js"), true)
        @Expect(reader.contains("html/theme-bootstrap.js"), true)
        @Expect(reader.contains("html/style.css"), true)
        @Expect(reader.contains(canonicalPkgPath), true)
        @Expect(reader.contains(canonicalSymPath), true)
        @Expect(routes.selectionPages.isEmpty(), false)
        for (choice in routes.selectionPages) {
            @Expect(reader.contains("html/" + choice.file), true)
        }

        // No broken links to omitted machine/agent companion files.
        for (path in ["html/index.html", canonicalPkgPath, canonicalSymPath]) {
            let html = reader[path]
            @Expect(html.contains("agent/manifest.json"), false)
            @Expect(html.contains("llms.txt"), false)
            @Expect(html.contains("agent/pages/"), false)
            @Expect(html.contains("agent/packages/"), false)
            @Expect(html.contains("agent/symbols/"), false)
        }

        // No alias script reference in rendered HTML pages.
        for (path in ["html/index.html", canonicalPkgPath, canonicalSymPath]) {
            @Expect(reader[path].contains("symbol-alias.js"), false)
        }

        // Bounded home index: keeps package link, omits inline declaration tree and diagnostic rows.
        let readerIndex = reader["html/index.html"]
        @Expect(readerIndex.contains(projection.packageFileHref(pkg.source.moduleId, pkg.source.name)), true)
        @Expect(readerIndex.contains("cj-reference-package"), false)
        @Expect(readerIndex.contains("sample warning message"), false)
        @Expect(readerIndex.contains("sample error message"), false)
        @Expect(readerIndex.contains("2 diagnostics (1 errors, 1 warnings, 0 info)"), true)
    }

    @TestCase
    func readerOnlyValidationAndCapturedPagesOmitBrokenAgentAndAliasLinks(): Unit {
        let moduleId = READER_ONLY_MODULE_ID
        let page = DocumentationPage(
            "guide-overview", "docs/guide.md", "concepts/guide.html", "Guide", "guide",
            "Reader guide content.",
            MarkdownNode("document", children: [
                MarkdownNode("paragraph", children: [
                    MarkdownNode("text", literal: "Reader guide content.")
                ])
            ]),
            language: Some("en"))
        let runInt = SymbolDoc(READER_ONLY_FUNC_A_ID, "function", "run", "demo.run", "demo",
            moduleId, "public", readerOnlySource(1), "public func run(x: Int64): Unit",
            SemanticInfo("partial", "ast"))
        let documentation = DocumentationSet(GeneratorInfo("cjdoc", "test"), "complete",
            ProjectInfo("reader-only"), ConfigurationSnapshot(audience: "external",
                lintProfile: "off"),
            modules: [ModuleDoc(moduleId, "reader-only", "root", "",
                packageNames: ["demo"])],
            packages: [PackageDoc("demo", moduleId,
                sourceFiles: ["src/run.cj"],
                symbolIds: [READER_ONLY_FUNC_A_ID])],
            files: [FileDoc("src/run.cj", moduleId, "demo")],
            declarations: [runInt],
            pages: [page])
        let projection = RenderProjection(documentation, buildApiRoutes: true)

        let validationHtml = renderValidationHtml(documentation, projection, Some("1.0"), "en",
            reports: [ReportAttachmentView("validation", "agent/reports/validation.json",
                "cjdoc:snapshot:v1:0000000000000000000000000000000000000000000000000000000000000000")],
            readerOnly: true)
        @Expect(validationHtml.contains("agent/manifest.json"), false)
        @Expect(validationHtml.contains("llms.txt"), false)
        @Expect(validationHtml.contains("agent/reports/validation.json"), false)
        @Expect(validationHtml.contains("symbol-alias.js"), false)

        let collector = RenderArtifactCollector()
        appendCapturedPageArtifacts(collector, documentation, ["html"], "en", Some("1.0"),
            Some(projection), readerOnly: true)
        let captured = artifactMap(collector.toArray())
        let guideHtml = captured["html/concepts/guide.html"]
        @Expect(guideHtml.contains("agent/manifest.json"), false)
        @Expect(guideHtml.contains("llms.txt"), false)
        @Expect(guideHtml.contains("agent/pages/"), false)
        @Expect(guideHtml.contains("symbol-alias.js"), false)
        @Expect(guideHtml.contains("Reader guide content."), true)
    }

    @TestCase
    func defaultHtmlRetainsAliasesAndAgentLinksAndFullHomeIndex(): Unit {
        let documentation = readerOnlyFixture()
        let projection = RenderProjection(documentation, buildApiRoutes: true)
        let routes = projection.apiRoutes.getOrThrow()
        let pkg = projection.packages[0]
        let legacyPkgPath = "html/" + historicalPackagePagePath(pkg.source.moduleId, pkg.source.name)
        let symA = projection.visibleIndex[READER_ONLY_FUNC_A_ID]
        let canonicalSymPath = "html/" + routes.filePath(symA.id).getOrThrow()

        let defaultCollector = RenderArtifactCollector()
        appendHtmlArtifacts(defaultCollector, documentation,
            { => readerOnlySearchProjection(documentation) }, projection,
            locale: "en")
        let defaultHtml = artifactMap(defaultCollector.toArray())

        @Expect(defaultHtml.contains("html/symbol-alias.js"), true)
        @Expect(defaultHtml.contains(legacyPkgPath), true)
        @Expect(defaultHtml.contains("html/" + symbolPagePath(symA)), true)
        @Expect(defaultHtml.contains("html/" + symbolReadablePagePath(symA)), true)
        @Expect(defaultHtml["html/index.html"].contains("agent/manifest.json"), true)
        @Expect(defaultHtml["html/index.html"].contains("llms.txt"), true)
        @Expect(defaultHtml["html/index.html"].contains("cj-reference-package"), true)
        @Expect(defaultHtml["html/index.html"].contains("sample warning message"), true)
        @Expect(defaultHtml[canonicalSymPath].contains("agent/symbols/"), true)
    }
}
