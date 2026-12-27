package cjdoc.render

import cjdoc.model.*
import cjdoc.render.foundation.RenderPageCache
import cjdoc.render.html.HtmlFontOptions
import cjdoc.render.routes.historicalSymbolPagePath
import std.collection.*
import std.sync.*
import std.unittest.*
import std.unittest.testmacro.*

private class MemoryRenderPageCache <: RenderPageCache {
    let mutex = Mutex()
    let entries = HashMap<String, String>()
    var hits: Int64 = 0
    var misses: Int64 = 0

    public func lookup(key: String): ?String {
        synchronized(mutex) {
            match (entries.get(key)) {
                case Some(html) =>
                    hits++
                    Some(html)
                case None =>
                    misses++
                    None
            }
        }
    }

    public func store(key: String, html: String): Unit {
        synchronized(mutex) {
            entries[key] = html
        }
    }
}

private func renderCacheFixture(alphaSummary: String, betaSummary: String,
    betaHeader!: String = "public func beta(): Unit",
    guideParagraph!: ?String = None,
    tagAlpha!: Bool = false): DocumentationSet {
    let moduleId = "cjdoc:module:v1:cache-fixture"
    let idPrefix = "cjdoc:v2:cjdoc%3Amodule%3Av1%3Acache-fixture::"
    let sourceA = SourceRange("src/a.cj", SourcePosition(1, 1, 0), SourcePosition(1, 20, 19))
    let sourceB = SourceRange("src/b.cj", SourcePosition(1, 1, 0), SourcePosition(1, 20, 19))
    let alphaId = "${idPrefix}demo.alpha.alpha"
    let betaId = "${idPrefix}demo.beta.beta"
    let alphaTags: Array<DocTag> = if (tagAlpha) {
        [DocTag("tag", "core", "")]
    } else {
        []
    }
    let alphaDoc = DocComment(alphaSummary, alphaSummary, "",
        MarkdownNode("document", children: [
            MarkdownNode("paragraph", children: [MarkdownNode("text", literal: alphaSummary)])
        ]), tags: alphaTags)
    let betaDoc = DocComment(betaSummary, betaSummary, "",
        MarkdownNode("document", children: [
            MarkdownNode("paragraph", children: [MarkdownNode("text", literal: betaSummary)])
        ]))
    let metadata = if (tagAlpha) {
        DocumentationMetadata(tags: [DocumentationTagDefinition(moduleId, "core", "Core")])
    } else {
        DocumentationMetadata()
    }
    let pages: Array<DocumentationPage> = match (guideParagraph) {
        case Some(body) => [DocumentationPage("pkg-overview", "docs/alpha.md",
            "packages/demo-alpha-overview.html", "Alpha Overview", "package", body,
            MarkdownNode("document", children: [
                MarkdownNode("paragraph", children: [MarkdownNode("text", literal: body)])
            ]), packageName: "demo.alpha")]
        case None => []
    }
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
        ],
        pages: pages,
        metadata: metadata)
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

        // Identical rebuild hits cache for every package and symbol page (including under parallel jobs).
        let missesAfterCold = cache.misses
        let cachedWarmV1 = renderDocumentationFormatsWithOptions(v1, ["html"], locale: "en",
            jobs: 4, pageCache: Some(cache))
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

        // Regression: editing only a conceptual page's Markdown body must invalidate
        // cached HTML pages that embed excerpts or guide links from it.
        let pageV1 = renderCacheFixture("Alpha v1.", "Beta v1.",
            guideParagraph: Some("Conceptual paragraph v1."))
        let cleanPageV1 = renderDocumentationFormatsWithOptions(pageV1, ["html"], locale: "en")
        let cachedPageV1 = renderDocumentationFormatsWithOptions(pageV1, ["html"], locale: "en",
            pageCache: Some(cache))
        expectArtifactArraysEqual(cleanPageV1, cachedPageV1)

        let hitsBeforePageEdit = cache.hits
        let pageV2 = renderCacheFixture("Alpha v1.", "Beta v1.",
            guideParagraph: Some("Conceptual paragraph v2 edited."))
        let cleanPageV2 = renderDocumentationFormatsWithOptions(pageV2, ["html"], locale: "en")
        let cachedPageV2 = renderDocumentationFormatsWithOptions(pageV2, ["html"], locale: "en",
            pageCache: Some(cache))
        expectArtifactArraysEqual(cleanPageV2, cachedPageV2)
        @Expect(cache.hits, hitsBeforePageEdit)

        // Regression: changing another symbol shifts the read snapshotId, which must
        // invalidate pages carrying classification tag links (so snapshotId= updates)
        // without serving stale snapshot links from cache.
        let taggedV1 = renderCacheFixture("Alpha tagged.", "Beta v1.", tagAlpha: true)
        let cleanTaggedV1 = renderDocumentationFormatsWithOptions(taggedV1, ["html"], locale: "en")
        let cachedTaggedV1 = renderDocumentationFormatsWithOptions(taggedV1, ["html"], locale: "en",
            pageCache: Some(cache))
        expectArtifactArraysEqual(cleanTaggedV1, cachedTaggedV1)

        let taggedV2 = renderCacheFixture("Alpha tagged.", "Beta v2 changed snapshot.", tagAlpha: true)
        let cleanTaggedV2 = renderDocumentationFormatsWithOptions(taggedV2, ["html"], locale: "en")
        let cachedTaggedV2 = renderDocumentationFormatsWithOptions(taggedV2, ["html"], locale: "en",
            pageCache: Some(cache))
        expectArtifactArraysEqual(cleanTaggedV2, cachedTaggedV2)
    }

    @TestCase
    func ownerChainAndExtensionTargetDocEditsInvalidateNestedMemberCache(): Unit {
        let cache = MemoryRenderPageCache()
        let makeDoc = { outerSummary: String, targetSummary: String =>
            let moduleId = "cjdoc:module:v1:owner-ctx"
            let idPrefix = "cjdoc:v2:cjdoc%3Amodule%3Av1%3Aowner-ctx::"
            let source = SourceRange("src/a.cj", SourcePosition(1, 1, 0), SourcePosition(1, 20, 19))
            let outerId = "${idPrefix}demo.Outer"
            let innerId = "${idPrefix}demo.Outer.Inner"
            let leafId = "${idPrefix}demo.Outer.Inner.leaf"
            let targetId = "${idPrefix}demo.Target"
            let extId = "${idPrefix}demo.extend<Target>"
            let extMethodId = "${idPrefix}demo.extend<Target>.extFn"
            let mkComment = { text: String =>
                Some(DocComment(text, text, "", MarkdownNode("document", children: [
                    MarkdownNode("paragraph", children: [MarkdownNode("text", literal: text)])
                ])))
            }
            DocumentationSet(GeneratorInfo("cjdoc", "test"), "complete",
                ProjectInfo("owner-ctx"),
                ConfigurationSnapshot(audience: "external", lintProfile: "off"),
                providers: [ProviderInfo("source-ast", "1.0", moduleId, "resolved",
                    SemanticCapabilities(true, false, false, false, false, relationships: true))],
                modules: [ModuleDoc(moduleId, "owner-ctx", "root", "", packageNames: ["demo"])],
                packages: [PackageDoc("demo", moduleId, sourceFiles: ["src/a.cj"],
                    symbolIds: [outerId, innerId, leafId, targetId, extId, extMethodId])],
                files: [FileDoc("src/a.cj", moduleId, "demo")],
                declarations: [
                    SymbolDoc(outerId, "class", "Outer", "demo.Outer", "demo", moduleId, "public",
                        source, "public class Outer", SemanticInfo("resolved", "source-ast"),
                        documentation: mkComment(outerSummary)),
                    SymbolDoc(innerId, "class", "Inner", "demo.Outer.Inner", "demo", moduleId, "public",
                        source, "public class Inner", SemanticInfo("resolved", "source-ast"),
                        ownerId: Some(outerId), documentation: mkComment("Inner doc.")),
                    SymbolDoc(leafId, "func", "leaf", "demo.Outer.Inner.leaf", "demo", moduleId, "public",
                        source, "public func leaf(): Unit", SemanticInfo("resolved", "source-ast"),
                        ownerId: Some(innerId),
                        returnType: Some(TypeRef("named", "Unit", SemanticType("unavailable"))),
                        documentation: mkComment("Leaf doc.")),
                    SymbolDoc(targetId, "struct", "Target", "demo.Target", "demo", moduleId, "public",
                        source, "public struct Target", SemanticInfo("resolved", "source-ast"),
                        documentation: mkComment(targetSummary)),
                    SymbolDoc(extId, "extend", "extend<Target>", "demo.extend<Target>", "demo", moduleId, "public",
                        source, "extend Target", SemanticInfo("resolved", "source-ast"),
                        symbolRelationships: [SymbolRelationship("extensionTarget", "Target",
                            "resolved", targetSymbolId: Some(targetId))],
                        documentation: mkComment("Extension doc.")),
                    SymbolDoc(extMethodId, "func", "extFn", "demo.extend<Target>.extFn", "demo", moduleId, "public",
                        source, "public func extFn(): Unit", SemanticInfo("resolved", "source-ast"),
                        ownerId: Some(extId),
                        returnType: Some(TypeRef("named", "Unit", SemanticType("unavailable"))),
                        documentation: mkComment("ExtFn doc."))
                ])
        }

        let v1 = makeDoc("Outer v1 contract.", "Target v1 contract.")
        let cleanV1 = renderDocumentationFormatsWithOptions(v1, ["html"], locale: "en")
        let cachedV1 = renderDocumentationFormatsWithOptions(v1, ["html"], locale: "en",
            pageCache: Some(cache))
        expectArtifactArraysEqual(cleanV1, cachedV1)

        // Editing outer ancestor doc must invalidate deeply nested leaf's cached HTML.
        let v2 = makeDoc("Outer v2 UPDATED contract.", "Target v1 contract.")
        let cleanV2 = renderDocumentationFormatsWithOptions(v2, ["html"], locale: "en")
        let cachedV2 = renderDocumentationFormatsWithOptions(v2, ["html"], locale: "en",
            pageCache: Some(cache))
        expectArtifactArraysEqual(cleanV2, cachedV2)

        // Editing resolved extension target doc must invalidate extension member's cached HTML.
        let v3 = makeDoc("Outer v2 UPDATED contract.", "Target v3 UPDATED contract.")
        let cleanV3 = renderDocumentationFormatsWithOptions(v3, ["html"], locale: "en")
        let cachedV3 = renderDocumentationFormatsWithOptions(v3, ["html"], locale: "en",
            pageCache: Some(cache))
        expectArtifactArraysEqual(cleanV3, cachedV3)
    }

    @TestCase
    func inlineMemberReverseUsageChangeInvalidatesEnclosingTypeCache(): Unit {
        let cache = MemoryRenderPageCache()
        let makeDoc = { linkConsumerToNested: Bool =>
            let moduleId = "cjdoc:module:v1:member-usage"
            let idPrefix = "cjdoc:v2:cjdoc%3Amodule%3Av1%3Amember-usage::"
            let source = SourceRange("src/a.cj", SourcePosition(1, 1, 0), SourcePosition(1, 20, 19))
            let outerId = "${idPrefix}demo.Outer"
            let nestedId = "${idPrefix}demo.Outer.Nested"
            let consumerId = "${idPrefix}demo.useNested"
            let nestedTypeRef = if (linkConsumerToNested) {
                TypeRef("named", "Nested", SemanticType("unavailable"),
                    navigation: Some(TypeNavigation("resolved", "exact", "captured target",
                        symbolKey: nestedId, url: historicalSymbolPagePath(nestedId))))
            } else {
                TypeRef("named", "Nested", SemanticType("unavailable"))
            }
            DocumentationSet(GeneratorInfo("cjdoc", "test"), "complete",
                ProjectInfo("member-usage"),
                ConfigurationSnapshot(audience: "external", lintProfile: "off"),
                providers: [ProviderInfo("source-ast", "1.0", moduleId, "resolved",
                    SemanticCapabilities(true, false, false, false, false))],
                modules: [ModuleDoc(moduleId, "member-usage", "root", "", packageNames: ["demo"])],
                packages: [PackageDoc("demo", moduleId, sourceFiles: ["src/a.cj"],
                    symbolIds: [outerId, nestedId, consumerId])],
                files: [FileDoc("src/a.cj", moduleId, "demo")],
                declarations: [
                    SymbolDoc(outerId, "class", "Outer", "demo.Outer", "demo", moduleId, "public",
                        source, "public class Outer", SemanticInfo("resolved", "source-ast")),
                    SymbolDoc(nestedId, "struct", "Nested", "demo.Outer.Nested", "demo", moduleId, "public",
                        source, "public struct Nested", SemanticInfo("resolved", "source-ast"),
                        ownerId: Some(outerId)),
                    SymbolDoc(consumerId, "func", "useNested", "demo.useNested", "demo", moduleId, "public",
                        source, "public func useNested(): Nested", SemanticInfo("resolved", "source-ast"),
                        returnType: Some(nestedTypeRef))
                ])
        }

        let v1 = makeDoc(false)
        let cleanV1 = renderDocumentationFormatsWithOptions(v1, ["html"], locale: "en")
        let cachedV1 = renderDocumentationFormatsWithOptions(v1, ["html"], locale: "en",
            pageCache: Some(cache))
        expectArtifactArraysEqual(cleanV1, cachedV1)

        // Adding resolved navigation on consumer without changing any headerSpelling
        // adds a reverse usage to Nested, which renders inline on Outer's page.
        let v2 = makeDoc(true)
        let cleanV2 = renderDocumentationFormatsWithOptions(v2, ["html"], locale: "en")
        let cachedV2 = renderDocumentationFormatsWithOptions(v2, ["html"], locale: "en",
            pageCache: Some(cache))
        expectArtifactArraysEqual(cleanV2, cachedV2)
        var outerContainsUsedBy = false
        for (artifact in cachedV2) {
            if (artifact.path.endsWith(".html") && artifact.content.contains("demo.Outer") &&
                artifact.content.contains("Used by") && artifact.content.contains("demo.useNested")) {
                outerContainsUsedBy = true
            }
        }
        @Expect(outerContainsUsedBy)
    }
}
