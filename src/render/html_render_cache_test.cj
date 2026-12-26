package cjdoc.render

import cjdoc.model.*
import cjdoc.render.foundation.RenderPageCache
import cjdoc.render.html.HtmlFontOptions
import std.collection.*
import std.unittest.*
import std.unittest.testmacro.*

private class MemoryRenderPageCache <: RenderPageCache {
    let entries = HashMap<String, String>()
    var hits: Int64 = 0
    var misses: Int64 = 0

    public func lookup(key: String): ?String {
        match (entries.get(key)) {
            case Some(html) =>
                hits++
                Some(html)
            case None =>
                misses++
                None
        }
    }

    public func store(key: String, html: String): Unit {
        entries[key] = html
    }
}

private func renderCacheFixture(alphaSummary: String, betaSummary: String,
    betaHeader!: String = "public func beta(): Unit"): DocumentationSet {
    let moduleId = "cjdoc:module:v1:cache-fixture"
    let idPrefix = "cjdoc:v2:cjdoc%3Amodule%3Av1%3Acache-fixture::"
    let sourceA = SourceRange("src/a.cj", SourcePosition(1, 1, 0), SourcePosition(1, 20, 19))
    let sourceB = SourceRange("src/b.cj", SourcePosition(1, 1, 0), SourcePosition(1, 20, 19))
    let alphaId = "${idPrefix}demo.alpha.alpha"
    let betaId = "${idPrefix}demo.beta.beta"
    let alphaDoc = DocComment(alphaSummary, alphaSummary, "",
        MarkdownNode("document", children: [
            MarkdownNode("paragraph", children: [MarkdownNode("text", literal: alphaSummary)])
        ]))
    let betaDoc = DocComment(betaSummary, betaSummary, "",
        MarkdownNode("document", children: [
            MarkdownNode("paragraph", children: [MarkdownNode("text", literal: betaSummary)])
        ]))
    DocumentationSet(GeneratorInfo("cjdoc", "test"), "complete",
        ProjectInfo("cache-fixture"),
        ConfigurationSnapshot(audience: "external", lintProfile: "off"),
        providers: [ProviderInfo("source-ast", "1.0", moduleId, "resolved",
            SemanticCapabilities(true, false, false, false, false))],
        modules: [ModuleDoc(moduleId, "cache-fixture", "root", "",
            packageNames: ["demo.alpha", "demo.beta"])],
        packages: [
            PackageDoc("demo.alpha", moduleId, sourceFiles: ["src/a.cj"], symbolIds: [alphaId]),
            PackageDoc("demo.beta", moduleId, sourceFiles: ["src/b.cj"], symbolIds: [betaId])
        ],
        files: [
            FileDoc("src/a.cj", moduleId, "demo.alpha"),
            FileDoc("src/b.cj", moduleId, "demo.beta")
        ],
        declarations: [
            SymbolDoc(alphaId, "func", "alpha", "demo.alpha.alpha", "demo.alpha", moduleId, "public",
                sourceA, "public func alpha(): Unit", SemanticInfo("resolved", "source-ast"),
                returnType: Some(TypeRef("named", "Unit", SemanticType("unavailable"))),
                documentation: Some(alphaDoc)),
            SymbolDoc(betaId, "func", "beta", "demo.beta.beta", "demo.beta", moduleId, "public",
                sourceB, betaHeader, SemanticInfo("resolved", "source-ast"),
                returnType: Some(TypeRef("named", "Unit", SemanticType("unavailable"))),
                documentation: Some(betaDoc))
        ])
}

private func expectArtifactArraysEqual(expected: Array<RenderArtifact>,
    actual: Array<RenderArtifact>): Unit {
    @Assert(actual.size == expected.size)
    for (index in 0..expected.size) {
        @Expect(actual[index].path, expected[index].path)
        @Expect(actual[index].content, expected[index].content)
    }
}

@Test
class HtmlRenderCacheTest {
    @TestCase
    func incrementalCacheReusesUnchangedPagesAndInvalidatesOnCommentSignatureOrStyleChange(): Unit {
        let cache = MemoryRenderPageCache()
        let v1 = renderCacheFixture("Alpha v1.", "Beta v1.")
        let cleanV1 = renderDocumentationFormatsWithOptions(v1, ["html"], locale: "en")
        let cachedColdV1 = renderDocumentationFormatsWithOptions(v1, ["html"], locale: "en",
            pageCache: Some(cache))
        expectArtifactArraysEqual(cleanV1, cachedColdV1)
        @Expect(cache.hits, 0)
        @Expect(cache.misses > 0)

        // Identical rebuild hits cache for every package and symbol page.
        let missesAfterCold = cache.misses
        let cachedWarmV1 = renderDocumentationFormatsWithOptions(v1, ["html"], locale: "en",
            pageCache: Some(cache))
        expectArtifactArraysEqual(cleanV1, cachedWarmV1)
        @Expect(cache.misses, missesAfterCold)
        @Expect(cache.hits == missesAfterCold)

        // Editing only alpha's comment invalidates alpha & demo.alpha, while beta & demo.beta hit cache.
        let hitsBeforeEdit = cache.hits
        let missesBeforeEdit = cache.misses
        let v2 = renderCacheFixture("Alpha v2 updated.", "Beta v1.")
        let cleanV2 = renderDocumentationFormatsWithOptions(v2, ["html"], locale: "en")
        let cachedV2 = renderDocumentationFormatsWithOptions(v2, ["html"], locale: "en",
            pageCache: Some(cache))
        expectArtifactArraysEqual(cleanV2, cachedV2)
        @Expect(cache.hits > hitsBeforeEdit)
        @Expect(cache.misses > missesBeforeEdit)

        // Changing a signature or font style fails closed and invalidates affected pages.
        let hitsBeforeSig = cache.hits
        let v3 = renderCacheFixture("Alpha v2 updated.", "Beta v1.",
            betaHeader: "public func beta(x: Int64): Unit")
        let cleanV3 = renderDocumentationFormatsWithOptions(v3, ["html"], locale: "en")
        let cachedV3 = renderDocumentationFormatsWithOptions(v3, ["html"], locale: "en",
            pageCache: Some(cache))
        expectArtifactArraysEqual(cleanV3, cachedV3)
        @Expect(cache.hits, hitsBeforeSig)

        let hitsBeforeFont = cache.hits
        let customFonts = HtmlFontOptions(sans: Some("Inter, sans-serif"))
        let cleanFont = renderDocumentationFormatsWithOptions(v3, ["html"], locale: "en",
            htmlFonts: customFonts)
        let cachedFont = renderDocumentationFormatsWithOptions(v3, ["html"], locale: "en",
            htmlFonts: customFonts, pageCache: Some(cache))
        expectArtifactArraysEqual(cleanFont, cachedFont)
        @Expect(cache.hits, hitsBeforeFont)
    }
}
