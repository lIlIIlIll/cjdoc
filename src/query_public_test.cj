package cjdoc

import cjdoc.filesystem.testRepositoryRoot
import cjdoc.model.*
import cjdoc.model as api_model
import cjdoc.output.withOutputPublication
import cjdoc.render as api_render
import cjdoc.storage.appendDocIrBundle
import std.collection.*
import std.env.getTempDirectory
import std.fs.*
import std.unittest.*
import std.unittest.testmacro.*
import yjson.*

// Public consumer tests: they build real captured Doc IR, query it through the
// public session surface, and assert the documented observable behaviour. No test
// names a private helper or pins a wiring detail.

private let PUBLIC_TEST_MODULE = "cjdoc:module:v1:query-public"
private let PUBLIC_TEST_SYMBOL_PREFIX = "cjdoc:v2:cjdoc%3Amodule%3Av1%3Aquery-public::fixture::"
private let PUBLIC_TEST_TAG_MODULE = "cjdoc:module:v1:query-public-tags"
private let PUBLIC_TEST_TAG_SYMBOL_PREFIX = "cjdoc:v2:cjdoc%3Amodule%3Av1%3Aquery-public-tags::peer::"
private let PUBLIC_TEST_EMPTY_MODULE = "cjdoc:module:v1:query-empty"

private func chainSymbolId(kind: String, name: String, parameters: String): String {
    "${PUBLIC_TEST_SYMBOL_PREFIX}${kind}:${name}#g0(${parameters})"
}

private func catalogId(): String { chainSymbolId("class", "Catalog", "") }
private func addIntId(): String { chainSymbolId("function", "Catalog.add", "Int64") }
private func addStringId(): String { chainSymbolId("function", "Catalog.add", "String") }
private func windowId(): String { chainSymbolId("function", "Catalog.window", "Int64,Int64") }
private func opaqueId(): String { chainSymbolId("function", "opaque", "") }
private func readerId(): String { chainSymbolId("class", "Reader", "") }
private func streamPeerId(): String {
    "${PUBLIC_TEST_TAG_SYMBOL_PREFIX}function:streamPeer#g0()"
}

private func testRange(line: Int64): SourceRange {
    SourceRange("src/catalog.cj", SourcePosition(line, 1, 0), SourcePosition(line, 60, 59))
}

private func testType(spelling: String): api_model.TypeRef {
    api_model.TypeRef("primitive", spelling, SemanticType("unavailable"))
}

private let TEST_EXAMPLE = "```cangjie\nimport fixture.*\n\nlet catalog = Catalog()\n" +
    "catalog.add(42)\n```\n\nExpected output:\n\n```text\n## Relationships\n42 汉\n```"

private func addContractTags(): Array<api_model.DocTag> {
    let tags = ArrayList<api_model.DocTag>([
        api_model.DocTag("param", "value", "value to append"),
        api_model.DocTag("param", "radix", "base used when formatting"),
        api_model.DocTag("return", "", "no return value"),
        api_model.DocTag("throws", "IllegalArgumentException", "radix other than 10 is rejected"),
        api_model.DocTag("deprecated", "", "use append instead"),
        api_model.DocTag("since", "", "0.2.0"),
        api_model.DocTag("example", "Appending", TEST_EXAMPLE),
        api_model.DocTag("requires", "value", "the catalogue is open"),
        api_model.DocTag("guarantees", "", "the length grows by one"),
        api_model.DocTag("invariant", "entries", "entries keep insertion order"),
        api_model.DocTag("performance", "", "amortized constant time"),
        api_model.DocTag("state", "", "the catalogue must stay open"),
        api_model.DocTag("concurrency", "", "callers synchronize externally"),
        api_model.DocTag("platform", "", "every supported platform"),
        api_model.DocTag("compatibility", "", "keeps the 0.1.0 calling convention"),
        api_model.DocTag("error", "IllegalArgumentException", "radix other than 10 is rejected")
    ])
    tags.toArray()
}

private func addFunction(id: String, parameterType: String, header: String,
    ownerId: String): api_model.SymbolDoc {
    api_model.SymbolDoc(id, "function", "add", "fixture.Catalog.add", "fixture", PUBLIC_TEST_MODULE,
        "public", testRange(40), header, SemanticInfo("partial", "ast"),
        ownerId: Some(ownerId),
        parameters: [
            api_model.ParameterDoc("value", testType(parameterType)),
            api_model.ParameterDoc("radix", testType("Int64"), defaultExpression: Some("10"))
        ],
        documentation: Some(api_model.DocComment("raw", "Budgeted append of a value",
            "Budgeted append of a value to the catalogue.", MarkdownNode("document",
                children: [MarkdownNode("paragraph", children: [
                    MarkdownNode("text", literal: "Budgeted append of a value to the catalogue.")
                ])]), tags: taggedAddTags(parameterType))))
}

private func taggedAddTags(parameterType: String): Array<api_model.DocTag> {
    let tags = ArrayList<api_model.DocTag>(addContractTags())
    tags.add(api_model.DocTag("tag", "stream", ""))
    if (parameterType == "Int64") { tags.add(api_model.DocTag("tag", "io", "")) }
    tags.toArray()
}

private func streamPeer(): api_model.SymbolDoc {
    api_model.SymbolDoc(streamPeerId(), "function", "streamPeer", "peer.streamPeer", "peer",
        PUBLIC_TEST_TAG_MODULE, "public",
        SourceRange("src/peer.cj", SourcePosition(1, 1, 0), SourcePosition(1, 45, 44)),
        "public func streamPeer(): Unit", SemanticInfo("partial", "ast"),
        documentation: Some(api_model.DocComment("", "A budgeted peer stream", "",
            MarkdownNode("document"), tags: [
                api_model.DocTag("tag", "stream", ""),
                api_model.DocTag("tag", "io", ""),
                api_model.DocTag("tag", "peerOnly", "")
            ])))
}

private func queryDocumentation(projectName!: String = "query-fixture",
    apiCollectionState!: ?String = None): api_model.DocumentationSet {
    let catalog = api_model.SymbolDoc(catalogId(), "class", "Catalog", "fixture.Catalog", "fixture",
        PUBLIC_TEST_MODULE, "public", testRange(1), "public class Catalog",
        SemanticInfo("partial", "ast"),
        documentation: Some(api_model.DocComment("", "A value catalogue", "",
            MarkdownNode("document", children: [
                MarkdownNode("paragraph", children: [
                    MarkdownNode("text", literal: "A value catalogue with no internal synchronization.")
                ])
            ]))))
    let addInt = addFunction(addIntId(), "Int64",
        "public func add(value: Int64, radix!: Int64 = 10): Unit", catalogId())
    let addString = addFunction(addStringId(), "String",
        "public func add(value: String): Unit", catalogId())
    let window = api_model.SymbolDoc(windowId(), "function", "window", "fixture.Catalog.window", "fixture",
        PUBLIC_TEST_MODULE, "public", testRange(195),
        "public func window(start!: Int64 = 0, limit!: Int64 = 20): Array<String>",
        SemanticInfo("partial", "ast"), ownerId: Some(catalogId()),
        returnType: Some(testType("Array<String>")),
        parameters: [
            api_model.ParameterDoc("start", testType("Int64"), defaultExpression: Some("0")),
            api_model.ParameterDoc("limit", testType("Int64"), defaultExpression: Some("20"))
        ],
        documentation: Some(api_model.DocComment("", "Read a window", "",
            MarkdownNode("document"), tags: [
                api_model.DocTag("requires", "", "start is within 0..=size"),
                api_model.DocTag("error", "", "negative limit or start outside the range is rejected")
            ])))
    let opaque = api_model.SymbolDoc(opaqueId(), "function", "opaque", "fixture.opaque", "fixture",
        PUBLIC_TEST_MODULE, "public", testRange(70), "public func opaque(): Unit",
        SemanticInfo("partial", "ast"),
        documentation: Some(api_model.DocComment("", "", "",
            MarkdownNode("document"), tags: [api_model.DocTag("tag", "mainOnly", "")])))
    let hidden = api_model.SymbolDoc("${PUBLIC_TEST_SYMBOL_PREFIX}function:secret#g0()",
        "function", "secret", "fixture.secret", "fixture", PUBLIC_TEST_MODULE, "private",
        testRange(300), "private func secret(): Unit", SemanticInfo("partial", "ast"))
    let privateOnlyId = "cjdoc:v2:cjdoc%3Amodule%3Av1%3Aquery-public::privateonly::function:secret#g0()"
    let privateOnly = api_model.SymbolDoc(privateOnlyId, "function", "secret",
        "privateonly.secret", "privateonly", PUBLIC_TEST_MODULE, "private",
        SourceRange("src/privateonly.cj", SourcePosition(1, 1, 0), SourcePosition(1, 42, 41)),
        "private func secret(): Unit", SemanticInfo("partial", "ast"))
    let reader = api_model.SymbolDoc(readerId(), "class", "Reader", "fixture.Reader", "fixture",
        PUBLIC_TEST_MODULE, "public", testRange(11), "public class Reader",
        SemanticInfo("partial", "ast"))
    let peer = streamPeer()
    let ids: Array<String> = [catalogId(), addIntId(), addStringId(), windowId(),
        opaqueId(), hidden.id, readerId()]
    api_model.DocumentationSet(GeneratorInfo("cjdoc", "test"), "complete", ProjectInfo(projectName),
        ConfigurationSnapshot(lintProfile: "off"),
        providers: [
            ProviderInfo("ast", "builtin", PUBLIC_TEST_MODULE, "partial",
                api_model.SemanticCapabilities(false, false, false, false, false)),
            ProviderInfo("ast", "builtin", PUBLIC_TEST_TAG_MODULE, "partial",
                api_model.SemanticCapabilities(false, false, false, false, false)),
            ProviderInfo("ast", "builtin", PUBLIC_TEST_EMPTY_MODULE, "partial",
                api_model.SemanticCapabilities(false, false, false, false, false))
        ],
        modules: [
            api_model.ModuleDoc(PUBLIC_TEST_MODULE, "query-fixture", "root", "",
                packageNames: ["fixture", "privateonly"]),
            api_model.ModuleDoc(PUBLIC_TEST_TAG_MODULE, "query-tag-peer", "root", "",
                packageNames: ["peer"]),
            api_model.ModuleDoc(PUBLIC_TEST_EMPTY_MODULE, "query-empty", "root", "",
                packageNames: [])
        ],
        packages: [
            api_model.PackageDoc("fixture", PUBLIC_TEST_MODULE, sourceFiles: ["src/catalog.cj"],
                symbolIds: ids),
            api_model.PackageDoc("privateonly", PUBLIC_TEST_MODULE,
                sourceFiles: ["src/privateonly.cj"], symbolIds: [privateOnlyId]),
            api_model.PackageDoc("peer", PUBLIC_TEST_TAG_MODULE, sourceFiles: ["src/peer.cj"],
                symbolIds: [streamPeerId()])
        ],
        files: [
            FileDoc("src/catalog.cj", PUBLIC_TEST_MODULE, "fixture"),
            FileDoc("src/privateonly.cj", PUBLIC_TEST_MODULE, "privateonly"),
            FileDoc("src/peer.cj", PUBLIC_TEST_TAG_MODULE, "peer")
        ],
        declarations: [catalog, addInt, addString, window, opaque, hidden, privateOnly, reader, peer],
        pages: [queryGuidePage()],
        diagnostics: [api_model.Diagnostic("warning", "CJDOC9001", "captured fixture warning",
            symbolId: Some(addIntId()))],
        apiCollectionState: apiCollectionState)
}

private func queryGuidePage(): DocumentationPage {
    let text = StringBuilder()
    for (_ in 0..80) { text.append("Guide body keeps Unicode 汉 and complete captured paragraphs. ") }
    let body = text.toString()
    DocumentationPage("query-guide", "docs/query-guide.md", "concepts/query-guide.html",
        "Budgeted guide", "guide", body,
        MarkdownNode("document", children: [MarkdownNode("paragraph",
            children: [MarkdownNode("text", literal: body)])]), language: Some("en"))
}

private func queryPreviewDocumentation(summary: String, defaultValue: String): api_model.DocumentationSet {
    let id = chainSymbolId("function", "preview", "String")
    let expression = "\"${defaultValue}\""
    let header = "public func preview(value!: String = ${expression}): Unit"
    let symbol = api_model.SymbolDoc(id, "function", "preview", "fixture.preview", "fixture",
        PUBLIC_TEST_MODULE, "public", testRange(1), header, SemanticInfo("partial", "ast"),
        parameters: [api_model.ParameterDoc("value", testType("String"),
            defaultExpression: Some(expression))],
        documentation: Some(api_model.DocComment("", summary, "", MarkdownNode("document",
            children: [MarkdownNode("paragraph", children: [MarkdownNode("text", literal: summary)])]))))
    api_model.DocumentationSet(GeneratorInfo("cjdoc", "test"), "complete", ProjectInfo("unicode-preview"),
        ConfigurationSnapshot(lintProfile: "off"),
        providers: [ProviderInfo("ast", "builtin", PUBLIC_TEST_MODULE, "partial",
            api_model.SemanticCapabilities(false, false, false, false, false))],
        modules: [api_model.ModuleDoc(PUBLIC_TEST_MODULE, "unicode-preview", "root", "",
            packageNames: ["fixture"])],
        packages: [api_model.PackageDoc("fixture", PUBLIC_TEST_MODULE,
            sourceFiles: ["src/catalog.cj"], symbolIds: [id])],
        files: [FileDoc("src/catalog.cj", PUBLIC_TEST_MODULE, "fixture")],
        declarations: [symbol])
}

private func session(): DocumentationQuerySession {
    DocumentationQuerySession(queryDocumentation())
}

private func queryResult(session: DocumentationQuerySession, request: String): JsonObject {
    JsonNode.parse(session.execute(request)).asObject()
}
private func querySearchItems(result: JsonObject): JsonArray {
    result.get("result").getOrThrow().asObject().get("items").getOrThrow().asArray()
}

private func querySearchTagFacets(result: JsonObject): JsonArray {
    result.get("result").getOrThrow().asObject().get("facets").getOrThrow()
        .asObject().get("tags").getOrThrow().asArray()
}


@Test
class DocumentationQueryPublicTest {
    @TestCase
    func searchRanksExactIdentityAboveNameAndPreservesOverloads(): Unit {
        let query = session()
        let byName = queryResult(query, "{\"operation\":\"search\",\"name\":\"add\"}")
        @Expect(byName.get("status").getOrThrow().asString(), "ambiguous")
        let items = byName.get("result").getOrThrow().asObject().get("items").getOrThrow().asArray()
        @Expect(items.size(), 2)
        for (index in 0..items.size()) {
            let item = items[index].asObject()
            @Expect(item.get("kind").getOrThrow().asString(), "symbol")
            let relevance = item.get("match").getOrThrow().asObject()
            @Expect(relevance.get("reason").getOrThrow().asString(), "declaration_name")
            @Expect(item.get("representations").getOrThrow().asObject()
                .get("json").getOrThrow().asString().startsWith("agent/symbols/symbol-"), true)
        }
        // Exact identity is a different, unambiguous level.
        let byId = queryResult(query,
            "{\"operation\":\"search\",\"symbolId\":\"${addIntId()}\"}")
        @Expect(byId.get("status").getOrThrow().asString(), "ok")
        let exact = byId.get("result").getOrThrow().asObject().get("items").getOrThrow()
            .asArray()[0].asObject()
        @Expect(exact.get("match").getOrThrow().asObject().get("reason").getOrThrow().asString(), "symbol_id")
        @Expect(exact.get("identity").getOrThrow().asObject().get("symbolId").getOrThrow().asString(),
            addIntId())
        // An overload selector is a captured source spelling, not a type inference.
        let bySelector = queryResult(query, "{\"operation\":\"search\",\"name\":\"add\"," +
            "\"parameterTypes\":[\"Int64\",\"Int64\"],\"genericArity\":0}")
        @Expect(bySelector.get("status").getOrThrow().asString(), "ok")
    }

    @TestCase
    func tagFiltersUseCanonicalModuleMembershipAndCountAllMatchesBeforePaging(): Unit {
        let query = session()
        let filtered = queryResult(query,
            "{\"operation\":\"search\",\"tags\":[\"stream\"],\"limit\":1}")
        @Expect(filtered.get("status").getOrThrow().asString(), "ok")
        let filteredQuery = filtered.get("completeness").getOrThrow().asObject()
            .get("query").getOrThrow().asObject()
        @Expect(filteredQuery.get("reason").getOrThrow().asString(), "filter_only")
        @Expect(filteredQuery.get("total").getOrThrow().asInt64(), 3)
        @Expect(filteredQuery.get("returned").getOrThrow().asInt64(), 1)
        let pageItems = querySearchItems(filtered)
        @Expect(pageItems.size(), 1)
        @Expect(pageItems[0].asObject().get("match").getOrThrow().asObject()
            .get("score").getOrThrow().asInt64(), 0)
        @Expect(pageItems[0].asObject().get("match").getOrThrow().asObject()
            .get("reason").getOrThrow().asString(), "filter_only")

        let facets = querySearchTagFacets(filtered)
        @Expect(facets.size(), 5)
        let expectedModules = [PUBLIC_TEST_MODULE, PUBLIC_TEST_MODULE,
            PUBLIC_TEST_TAG_MODULE, PUBLIC_TEST_TAG_MODULE, PUBLIC_TEST_TAG_MODULE]
        let expectedTags = ["io", "stream", "io", "peerOnly", "stream"]
        let expectedCounts: Array<Int64> = [1, 2, 1, 1, 1]
        for (index in 0..facets.size()) {
            let facet = facets[index].asObject()
            @Expect(facet.get("id").getOrThrow().asString(), expectedTags[index])
            @Expect(facet.get("title").getOrThrow().asString(), expectedTags[index])
            @Expect(facet.get("count").getOrThrow().asInt64(), expectedCounts[index])
            let scope = facet.get("scope").getOrThrow().asObject()
            @Expect(scope.get("moduleId").getOrThrow().asString(), expectedModules[index])
            for (field in ["snapshotId", "sourceSnapshotId", "moduleId", "documentSet",
                "dependencyInstance", "dependencyInstanceState"]) {
                @Expect(scope.get(field).isSome(), true)
            }
        }
        let bounded = queryResult(query,
            "{\"operation\":\"search\",\"profile\":\"bounded-static\"," +
            "\"tags\":[\"stream\"],\"limit\":1}")
        @Expect(bounded.get("status").getOrThrow().asString(), "ok")
        let boundedQuery = bounded.get("completeness").getOrThrow().asObject()
            .get("query").getOrThrow().asObject()
        @Expect(boundedQuery.get("total").getOrThrow().asInt64(), 3)
        @Expect(boundedQuery.get("reason").getOrThrow().asString(), "filter_only")
        @Expect(querySearchTagFacets(bounded).size(), 5)


        let combined = queryResult(query,
            "{\"operation\":\"search\",\"tags\":[\"stream\",\"io\"],\"limit\":1}")
        @Expect(combined.get("status").getOrThrow().asString(), "ok")
        let combinedQuery = combined.get("completeness").getOrThrow().asObject()
            .get("query").getOrThrow().asObject()
        @Expect(combinedQuery.get("total").getOrThrow().asInt64(), 2)
        @Expect(querySearchItems(combined).size(), 1)
        let combinedFacets = querySearchTagFacets(combined)
        @Expect(combinedFacets.size(), 5)
        for (index in 0..combinedFacets.size()) {
            @Expect(combinedFacets[index].asObject().get("count").getOrThrow().asInt64(), 1)
        }

        let zero = queryResult(query,
            "{\"operation\":\"search\",\"tags\":[\"stream\"],\"limit\":0}")
        @Expect(zero.get("status").getOrThrow().asString(), "ok")
        let zeroQuery = zero.get("completeness").getOrThrow().asObject()
            .get("query").getOrThrow().asObject()
        @Expect(zeroQuery.get("reason").getOrThrow().asString(), "zero_limit_requested")
        @Expect(zeroQuery.get("total").getOrThrow().asInt64(), 3)
        @Expect(querySearchItems(zero).size(), 0)
        @Expect(querySearchTagFacets(zero).size(), 5)
        let disjointModuleTags = queryResult(query,
            "{\"operation\":\"search\",\"tags\":[\"mainOnly\",\"peerOnly\"]}")
        @Expect(disjointModuleTags.get("status").getOrThrow().asString(), "not_found")
        @Expect(disjointModuleTags.get("completeness").getOrThrow().asObject()
            .get("query").getOrThrow().asObject().get("total").getOrThrow().asInt64(), 0)
        @Expect(querySearchTagFacets(disjointModuleTags).size(), 0)

        let preciseLabel = queryResult(query,
            "{\"operation\":\"search\",\"query\":\"peerOnly\"}")
        @Expect(preciseLabel.get("status").getOrThrow().asString(), "ok")
        let preciseLabelItems = querySearchItems(preciseLabel)
        @Expect(preciseLabelItems.size(), 1)
        let preciseLabelItem = preciseLabelItems[0].asObject()
        @Expect(preciseLabelItem.get("identity").getOrThrow().asObject()
            .get("symbolId").getOrThrow().asString(), streamPeerId())
        @Expect(preciseLabelItem.get("match").getOrThrow().asObject()
            .get("reason").getOrThrow().asString(), "documentation_text")

        let discoveryLabel = queryResult(query,
            "{\"operation\":\"search\",\"query\":\"peerOnly\",\"mode\":\"discovery\"}")
        @Expect(discoveryLabel.get("status").getOrThrow().asString(), "ok")
        let discoveryLabelItems = querySearchItems(discoveryLabel)
        @Expect(discoveryLabelItems.size(), 1)
        let discoveryLabelItem = discoveryLabelItems[0].asObject()
        @Expect(discoveryLabelItem.get("identity").getOrThrow().asObject()
            .get("symbolId").getOrThrow().asString(), streamPeerId())
        @Expect(discoveryLabelItem.get("match").getOrThrow().asObject()
            .get("reason").getOrThrow().asString(), "declaration_text")

        let wrongCase = queryResult(query,
            "{\"operation\":\"search\",\"tags\":[\"Stream\"]}")
        @Expect(wrongCase.get("status").getOrThrow().asString(), "not_found")
        let prefixOnly = queryResult(query,
            "{\"operation\":\"search\",\"tags\":[\"streaming\"]}")
        @Expect(prefixOnly.get("status").getOrThrow().asString(), "not_found")

    }

    @TestCase
    func tagFiltersExcludeConceptsWithoutChangingTextEvidenceAndBindNormalizedCursors(): Unit {
        let query = session()
        let plain = queryResult(query,
            "{\"operation\":\"search\",\"query\":\"Budgeted\",\"mode\":\"discovery\"}")
        let tagged = queryResult(query,
            "{\"operation\":\"search\",\"query\":\"Budgeted\",\"mode\":\"discovery\"," +
            "\"tags\":[\"stream\"]}")
        @Expect(tagged.get("status").getOrThrow().asString(), "ok")
        let plainItems = querySearchItems(plain)
        let taggedItems = querySearchItems(tagged)
        var plainAdd: ?JsonObject = None
        var taggedAdd: ?JsonObject = None
        var plainHasGuide = false
        for (index in 0..plainItems.size()) {
            let item = plainItems[index].asObject()
            let identity = item.get("identity").getOrThrow().asObject()
            if (item.get("kind").getOrThrow().asString() == "concept" &&
                identity.get("pageId").getOrThrow().asString() == "query-guide") {
                plainHasGuide = true
            }
            if (item.get("kind").getOrThrow().asString() == "symbol" &&
                identity.get("symbolId").getOrThrow().asString() == addIntId()) {
                plainAdd = Some(item)
            }
        }
        @Expect(plainHasGuide, true)
        for (index in 0..taggedItems.size()) {
            let item = taggedItems[index].asObject()
            @Expect(item.get("kind").getOrThrow().asString(), "symbol")
            if (item.get("identity").getOrThrow().asObject()
                .get("symbolId").getOrThrow().asString() == addIntId()) {
                taggedAdd = Some(item)
            }
        }
        let plainMatch = plainAdd.getOrThrow().get("match").getOrThrow().asObject()
        let taggedMatch = taggedAdd.getOrThrow().get("match").getOrThrow().asObject()
        @Expect(taggedMatch.get("score").getOrThrow().asInt64(),
            plainMatch.get("score").getOrThrow().asInt64())
        @Expect(taggedMatch.get("reason").getOrThrow().asString(),
            plainMatch.get("reason").getOrThrow().asString())

        let first = queryResult(query,
            "{\"operation\":\"search\",\"tags\":[\"stream\",\"io\",\"stream\"],\"limit\":1}")
        let firstQuery = first.get("completeness").getOrThrow().asObject()
            .get("query").getOrThrow().asObject()
        let cursor = firstQuery.get("next").getOrThrow().asString()
        let firstIdentity = querySearchItems(first)[0].asObject()
            .get("identity").getOrThrow().asObject().get("symbolId").getOrThrow().asString()
        let second = queryResult(query, "{\"operation\":\"search\"," +
            "\"tags\":[\"io\",\"stream\"],\"limit\":1,\"cursor\":\"${cursor}\"}")
        @Expect(second.get("status").getOrThrow().asString(), "ok")
        let secondQuery = second.get("completeness").getOrThrow().asObject()
            .get("query").getOrThrow().asObject()
        @Expect(secondQuery.get("offset").getOrThrow().asInt64(), 1)
        let secondIdentity = querySearchItems(second)[0].asObject()
            .get("identity").getOrThrow().asObject().get("symbolId").getOrThrow().asString()
        @Expect(secondIdentity != firstIdentity, true)
        let changedTags = queryResult(query, "{\"operation\":\"search\"," +
            "\"tags\":[\"stream\"],\"limit\":1,\"cursor\":\"${cursor}\"}")
        @Expect(changedTags.get("status").getOrThrow().asString(), "stale_cursor")
        @Expect(changedTags.get("error").getOrThrow().asObject()
            .get("code").getOrThrow().asString(), "cursor_binding")
    }

    @TestCase
    func tagRequestsValidateRawValuesAndRemainSearchOnly(): Unit {
        let query = session()
        let empty = queryResult(query, "{\"operation\":\"search\",\"tags\":[]}")
        @Expect(empty.get("status").getOrThrow().asString(), "invalid_request")
        @Expect(empty.get("error").getOrThrow().asObject()
            .get("code").getOrThrow().asString(), "request_schema")

        let malformed = queryResult(query,
            "{\"operation\":\"search\",\"tags\":[\"bad tag\"]}")
        @Expect(malformed.get("status").getOrThrow().asString(), "invalid_request")
        @Expect(malformed.get("error").getOrThrow().asObject()
            .get("code").getOrThrow().asString(), "request_schema")

        let oversizedTags = JsonNode.array()
        for (_ in 0..65) { oversizedTags.add(JsonNode.string("stream")) }
        let oversizedRequest = JsonNode.object()
        oversizedRequest.put("operation", JsonNode.string("search"))
        oversizedRequest.put("tags", oversizedTags)
        let oversized = queryResult(query, oversizedRequest.toJson())
        @Expect(oversized.get("status").getOrThrow().asString(), "invalid_request")
        @Expect(oversized.get("error").getOrThrow().asObject()
            .get("code").getOrThrow().asString(), "request_schema")

        let notSearch = queryResult(query,
            "{\"operation\":\"get_symbol\",\"symbolId\":\"${addIntId()}\"," +
            "\"tags\":[\"stream\"]}")
        @Expect(notSearch.get("status").getOrThrow().asString(), "invalid_request")
        @Expect(notSearch.get("error").getOrThrow().asObject()
            .get("code").getOrThrow().asString(), "field_not_applicable")
        @Expect(querySearchTagFacets(notSearch).size(), 0)
    }

    @TestCase
    func tagFacetsKeepSnapshotAndModuleNamespacesAtZeroLimit(): Unit {
        let first = queryDocumentation()
        let second = queryDocumentation(projectName: "query-fixture-second")
        let firstSnapshot = api_render.documentationSnapshotId(first)
        let secondSnapshot = api_render.documentationSnapshotId(second)
        let lowSnapshot = if (firstSnapshot < secondSnapshot) { firstSnapshot } else { secondSnapshot }
        let highSnapshot = if (firstSnapshot < secondSnapshot) { secondSnapshot } else { firstSnapshot }
        let query = DocumentationQuerySession([first, second])
        let result = queryResult(query,
            "{\"operation\":\"search\",\"tags\":[\"stream\"],\"limit\":0}")
        let completeness = result.get("completeness").getOrThrow().asObject()
            .get("query").getOrThrow().asObject()
        @Expect(completeness.get("total").getOrThrow().asInt64(), 6)
        @Expect(completeness.get("returned").getOrThrow().asInt64(), 0)
        @Expect(completeness.get("reason").getOrThrow().asString(), "zero_limit_requested")
        let facets = querySearchTagFacets(result)
        @Expect(facets.size(), 10)
        let expectedModules = [PUBLIC_TEST_MODULE, PUBLIC_TEST_MODULE,
            PUBLIC_TEST_TAG_MODULE, PUBLIC_TEST_TAG_MODULE, PUBLIC_TEST_TAG_MODULE]
        let expectedTags = ["io", "stream", "io", "peerOnly", "stream"]
        let expectedCounts: Array<Int64> = [1, 2, 1, 1, 1]
        for (index in 0..facets.size()) {
            let facet = facets[index].asObject()
            let scope = facet.get("scope").getOrThrow().asObject()
            @Expect(scope.get("snapshotId").getOrThrow().asString(),
                if (index < 5) { lowSnapshot } else { highSnapshot })
            let withinSnapshot = index % 5
            @Expect(scope.get("moduleId").getOrThrow().asString(), expectedModules[withinSnapshot])
            @Expect(facet.get("id").getOrThrow().asString(), expectedTags[withinSnapshot])
            @Expect(facet.get("count").getOrThrow().asInt64(), expectedCounts[withinSnapshot])
        }
    }

    @TestCase
    func taggedAbsencePreservesIncompleteCollectionReason(): Unit {
        let incomplete = DocumentationQuerySession([
            queryDocumentation(apiCollectionState: Some("partial"))
        ])
        let result = queryResult(incomplete,
            "{\"operation\":\"search\",\"tags\":[\"absentTag\"]}")
        @Expect(result.get("status").getOrThrow().asString(), "source_incomplete")
        let query = result.get("completeness").getOrThrow().asObject()
            .get("query").getOrThrow().asObject()
        @Expect(query.get("reason").getOrThrow().asString(),
            "no_match_with_incomplete_api_collection")
        @Expect(querySearchTagFacets(result).size(), 0)
    }

    @TestCase
    func searchNeverWidensTheAudienceAndSeparatesAbsenceFromIncompleteness(): Unit {
        let query = session()
        let hidden = queryResult(query, "{\"operation\":\"search\",\"name\":\"secret\"}")
        @Expect(hidden.get("status").getOrThrow().asString(), "not_found")
        @Expect(hidden.get("completeness").getOrThrow().asObject().get("query").getOrThrow()
            .asObject().get("complete").getOrThrow().asBool(), true)
        // A private declaration is not searchable even by its exact SymbolId.
        let direct = queryResult(query,
            "{\"operation\":\"search\",\"symbolId\":\"${PUBLIC_TEST_SYMBOL_PREFIX}function:secret#g0()\"}")
        @Expect(direct.get("status").getOrThrow().asString(), "not_found")
    }

    @TestCase
    func capturedEmptyModulesAndPackageFiltersPreserveNativeAbsenceSemantics(): Unit {
        let query = session()
        for (mode in ["precise", "discovery"]) {
            let positive = queryResult(query, "{\"operation\":\"search\",\"mode\":\"${mode}\"," +
                "\"moduleId\":\"${PUBLIC_TEST_MODULE}\",\"packageName\":\"fixture\"," +
                "\"symbolId\":\"${catalogId()}\"}")
            @Expect(positive.get("status").getOrThrow().asString(), "ok")
            @Expect(querySearchItems(positive).size(), 1)
            for (packageName in ["privateonly", "missing", "peer"]) {
                let absent = queryResult(query, "{\"operation\":\"search\",\"mode\":\"${mode}\"," +
                    "\"moduleId\":\"${PUBLIC_TEST_MODULE}\",\"packageName\":\"${packageName}\"," +
                    "\"query\":\"secret\"}")
                @Expect(absent.get("status").getOrThrow().asString(), "not_found")
                @Expect(querySearchItems(absent).size(), 0)
                @Expect(absent.get("completeness").getOrThrow().asObject()
                    .get("query").getOrThrow().asObject().get("reason").getOrThrow().asString(),
                    "no_match_in_scope")
            }
            let empty = queryResult(query,
                "{\"operation\":\"search\",\"mode\":\"${mode}\"," +
                "\"moduleId\":\"${PUBLIC_TEST_EMPTY_MODULE}\",\"query\":\"secret\"}")
            @Expect(empty.get("status").getOrThrow().asString(), "not_found")
            @Expect(querySearchItems(empty).size(), 0)
        }
        let incomplete = DocumentationQuerySession([
            queryDocumentation(apiCollectionState: Some("partial"))
        ])
        let absence = queryResult(incomplete,
            "{\"operation\":\"search\",\"moduleId\":\"${PUBLIC_TEST_EMPTY_MODULE}\"}")
        @Expect(absence.get("status").getOrThrow().asString(), "source_incomplete")
        @Expect(querySearchItems(absence).size(), 0)
    }

    @TestCase
    func languageFallbackStillNarrowsAnAllAudienceSnapshot(): Unit {
        let encoded = JsonNode.parse(api_render.encodeDocIr(queryDocumentation())).asObject()
        encoded.get("configuration").getOrThrow().asObject().put("audience", JsonNode.string("all"))
        let query = DocumentationQuerySession(api_render.decodeDocIr(encoded.toJson()))
        let malformed = queryResult(query, "{\"operation\":\"search\",\"name\":\"secret\"," +
            "\"language\":\"zh_TW\",\"languageFallback\":true,\"audience\":\"external\"}")
        @Expect(malformed.get("status").getOrThrow().asString(), "invalid_request")
        let hidden = queryResult(query, "{\"operation\":\"search\",\"name\":\"secret\"," +
            "\"language\":\"fr\",\"languageFallback\":true,\"audience\":\"external\"}")
        @Expect(hidden.get("status").getOrThrow().asString(), "not_found")
        @Expect(hidden.get("result").getOrThrow().asObject().get("items").getOrThrow()
            .asArray().size(), 0)
        let scopes = hidden.get("scope").getOrThrow().asObject().get("snapshots").getOrThrow().asArray()
        @Expect(scopes[0].asObject().get("audience").getOrThrow().asString(), "external")
        @Expect(scopes[0].asObject().get("language").getOrThrow().asString(), "en")
    }

    @TestCase
    func diagnosticChaptersMatchFrozenAgentRowsAfterAudienceFiltering(): Unit {
        let doc = queryDocumentation()
        let hidden = chainSymbolId("function", "secret", "")
        let located = api_model.Diagnostic("warning", "CJDOC9002", "second",
            source: Some(testRange(41)), symbolId: Some(addIntId()))
        doc.appendDiagnostic(api_model.Diagnostic("warning", "CJDOC9003", "hidden", symbolId: Some(hidden)))
        doc.appendDiagnostic(api_model.Diagnostic("warning", "CJDOC9004", "file only", source: Some(testRange(7))))
        doc.appendDiagnostic(located)
        doc.appendDiagnostic(api_model.Diagnostic("warning", "CJDOC9005", "other", symbolId: Some(addStringId())))
        doc.appendDiagnostic(api_model.Diagnostic("warning", "CJDOC9006", "global"))
        doc.appendDiagnostic(located)
        let snapshot = api_render.DocumentationReadSnapshot(doc)
        let query = DocumentationQuerySession(doc)
        doc.appendDiagnostic(api_model.Diagnostic("warning", "CJDOC9007", "late", symbolId: Some(addIntId())))

        @Expect(snapshot.renderDeclarationJson(hidden).isNone())
        let frozen = snapshot.readDocumentation()
        @Assert(frozen.diagnostics.size, 6)
        @Expect(frozen.diagnostics[1].source.getOrThrow().start.line, 7)
        @Expect(frozen.diagnostics[4].symbolId.isNone())
        for ((id, count) in [(addIntId(), 3), (addStringId(), 1), (catalogId(), 0)]) {
            let agent = JsonNode.parse(snapshot.renderDeclarationJson(id).getOrThrow()).asObject()
                .get("diagnostics").getOrThrow().asArray()
            let reply = queryResult(query, "{\"operation\":\"get_symbol\",\"symbolId\":\"${id}\"," +
                "\"sections\":[\"diagnostics\"]}")
            let section = querySearchItems(reply)[0].asObject().get("sections").getOrThrow().asArray()[0].asObject()
            @Expect(section.get("state").getOrThrow().asString(), if (count == 0) { "missing" } else { "available" })
            @Assert(agent.size(), count)
            @Expect(section.get("value").getOrThrow().toJson(), agent.toJson())
            if (id == addIntId()) {
                @Expect(agent[0].asObject().get("code").getOrThrow().asString(), "CJDOC9001")
                @Expect(agent[1].asObject().get("source").getOrThrow().asObject()
                    .get("start").getOrThrow().asObject().get("line").getOrThrow().toJson(), "41")
                @Expect(agent[2].toJson(), agent[1].toJson())
            }
            if (id == addStringId()) {
                @Expect(agent[0].asObject().get("message").getOrThrow().asString(), "other")
            }
        }
    }

    @TestCase
    func getSymbolKeepsMandatoryChaptersAndReportsOmisionsSeparately(): Unit {
        let query = session()
        let result = queryResult(query,
            "{\"operation\":\"get_symbol\",\"symbolId\":\"${addIntId()}\",\"preset\":\"call\"}")
        @Expect(result.get("status").getOrThrow().asString(), "ok")
        let item = result.get("result").getOrThrow().asObject().get("items").getOrThrow()
            .asArray()[0].asObject()
        let sections = item.get("sections").getOrThrow().asArray()
        let states = HashMap<String, String>()
        let contracts = HashMap<String, String>()
        for (index in 0..sections.size()) {
            let section = sections[index].asObject()
            states[section.get("name").getOrThrow().asString()] =
                section.get("state").getOrThrow().asString()
            if (section.get("name").getOrThrow().asString() == "contracts") {
                let tags = section.get("value").getOrThrow().asArray()
                for (tagIndex in 0..tags.size()) {
                    let tag = tags[tagIndex].asObject()
                    contracts[tag.get("name").getOrThrow().asString()] =
                        tag.get("description").getOrThrow().asString()
                }
            }
        }
        for (name in ["signature", "parameters", "returns", "contracts"]) {
            @Expect(states.contains(name), true)
            @Expect(states.get(name).getOrThrow() != "budget_omitted", true)
        }
        // Intact source signature and named/default parameter survive.
        let text = result.get("text").getOrThrow().asString()
        @Expect(text.contains("public func add(value: Int64, radix!: Int64 = 10): Unit"), true)
        // Every authored call condition is present, including the auxiliary tags.
        for ((name, description) in [
            ("requires", "the catalogue is open"),
            ("guarantees", "the length grows by one"),
            ("invariant", "entries keep insertion order"),
            ("performance", "amortized constant time"),
            ("state", "the catalogue must stay open"),
            ("concurrency", "callers synchronize externally"),
            ("platform", "every supported platform"),
            ("compatibility", "keeps the 0.1.0 calling convention"),
            ("error", "radix other than 10 is rejected")]) {
            @Expect(contracts.get(name).getOrThrow(), description)
        }
        // Unselected chapters are omissions, not missing source facts.
        let content = result.get("completeness").getOrThrow().asObject().get("content")
            .getOrThrow().asObject()
        let omitted = content.get("omittedSections").getOrThrow().asArray()
        var sawNotSelected = false
        for (index in 0..omitted.size()) {
            if (omitted[index].asObject().get("reason").getOrThrow().asString() == "not_selected") {
                sawNotSelected = true
            }
        }
        @Expect(sawNotSelected, true)
    }

    @TestCase
    func budgetAndResourceLimitsNeverTruncateAContract(): Unit {
        let query = session()
        let small = queryResult(query, "{\"operation\":\"get_symbol\",\"symbolId\":\"${addIntId()}\"," +
            "\"preset\":\"call\",\"maxBytes\":1024}")
        @Expect(small.get("status").getOrThrow().asString(), "budget_exceeded")
        let error = small.get("error").getOrThrow().asObject()
        let required = error.get("requiredBytes").getOrThrow().asInt64()
        @Expect(required > 1024, true)
        @Expect(error.get("maximumBytes").getOrThrow().asInt64(), 1024)
        @Expect(small.get("result").getOrThrow().asObject().get("items").getOrThrow()
            .asArray().size(), 0)
        let retry = small.get("completeness").getOrThrow().asObject().get("content")
            .getOrThrow().asObject().get("retry").getOrThrow().asObject()
        @Expect(retry.get("maxBytes").getOrThrow().asInt64() >= required, true)
        // The documented retry budget is accepted and returns intact content.
        let retried = queryResult(query, "{\"operation\":\"get_symbol\",\"symbolId\":\"${addIntId()}\"," +
            "\"preset\":\"call\",\"maxBytes\":${required}}")
        @Expect(retried.get("status").getOrThrow().asString(), "ok")
    }

    @TestCase
    func structuredCallChaptersRetainCapturedTypesDefaultsAndTags(): Unit {
        let result = queryResult(session(), "{\"operation\":\"get_symbol\",\"symbolId\":\"${addIntId()}\"," +
            "\"preset\":\"call\",\"maxBytes\":65536}")
        let item = result.get("result").getOrThrow().asObject().get("items").getOrThrow()
            .asArray()[0].asObject()
        let sections = item.get("sections").getOrThrow().asArray()
        let values = HashMap<String, JsonNode>()
        for (index in 0..sections.size()) {
            let section = sections[index].asObject()
            values[section.get("name").getOrThrow().asString()] = section.get("value").getOrThrow()
        }
        let signature = values["signature"].asObject()
        @Expect(signature.get("headerSpelling").getOrThrow().asString(),
            "public func add(value: Int64, radix!: Int64 = 10): Unit")
        let parameters = values["parameters"].asObject().get("parameters").getOrThrow().asArray()
        let value = parameters[0].asObject()
        @Expect(value.get("name").getOrThrow().asString(), "value")
        @Expect(value.get("type").getOrThrow().asObject().get("spelling").getOrThrow().asString(), "Int64")
        @Expect(value.get("defaultExpression").getOrThrow().isNull, true)
        @Expect(parameters[1].asObject().get("defaultExpression").getOrThrow().asString(), "10")
        let examples = values["examples"].asArray()
        @Expect(examples[0].asObject().get("description").getOrThrow().asString(), TEST_EXAMPLE)
        let contracts = values["contracts"].asArray()
        var guarantees = ""
        for (index in 0..contracts.size()) {
            let tag = contracts[index].asObject()
            if (tag.get("name").getOrThrow().asString() == "guarantees") {
                guarantees = tag.get("description").getOrThrow().asString()
            }
        }
        @Expect(guarantees, "the length grows by one")
    }

    @TestCase
    func headingsInsideExampleOutputCannotSplitABudgetedChapter(): Unit {
        let query = session()
        for (budget in [1024, 2048, 65536]) {
            let result = queryResult(query, "{\"operation\":\"get_symbol\",\"symbolId\":\"${addIntId()}\"," +
                "\"sections\":[\"examples\",\"relations\"],\"maxBytes\":${budget}}")
            let item = result.get("result").getOrThrow().asObject().get("items").getOrThrow()
                .asArray()[0].asObject()
            let sections = item.get("sections").getOrThrow().asArray()
            var foundExample = false
            for (index in 0..sections.size()) {
                let section = sections[index].asObject()
                if (section.get("name").getOrThrow().asString() != "examples") { continue }
                foundExample = true
                if (budget == 65536) {
                    @Expect(section.get("state").getOrThrow().asString(), "available")
                }
                if (section.get("state").getOrThrow().asString() == "available") {
                    @Expect(result.get("text").getOrThrow().asString().contains(
                        "## Relationships\n42 汉\n```"), true)
                } else {
                    @Expect(section.get("state").getOrThrow().asString(), "budget_omitted")
                    @Expect(section.get("value").getOrThrow().isNull, true)
                }
            }
            @Expect(foundExample, true)
        }
    }

    @TestCase
    func longValidRequestsProduceUsableBoundContinuation(): Unit {
        let term = StringBuilder()
        for (_ in 0..600) { term.append(" ") }
        term.append("catalogue")
        for (_ in 0..600) { term.append(" ") }
        let request = JsonNode.object()
        request.put("operation", JsonNode.string("search"))
        request.put("query", JsonNode.string(term.toString()))
        request.put("limit", JsonNode.int64(1))
        let query = session()
        let first = queryResult(query, request.toJson())
        let next = first.get("completeness").getOrThrow().asObject().get("query").getOrThrow()
            .asObject().get("next").getOrThrow().asString()
        @Expect(next.size <= 1024, true)
        request.put("cursor", JsonNode.string(next))
        let second = queryResult(query, request.toJson())
        @Expect(second.get("status").getOrThrow().asString(),
            first.get("status").getOrThrow().asString())
        let firstItem = first.get("result").getOrThrow().asObject().get("items").getOrThrow()
            .asArray()[0].asObject()
        let secondItem = second.get("result").getOrThrow().asObject().get("items").getOrThrow()
            .asArray()[0].asObject()
        @Expect(firstItem.get("identity").getOrThrow().toJson() !=
            secondItem.get("identity").getOrThrow().toJson(), true)
    }

    @TestCase
    func malformedRequestsAndStaleCursorsAreMachineReadable(): Unit {
        let query = session()
        let invalid = queryResult(query, "{\"operation\":\"search\",\"unknownField\":true}")
        @Expect(invalid.get("status").getOrThrow().asString(), "invalid_request")
        @Expect(invalid.get("error").getOrThrow().asObject().get("code").getOrThrow().asString(),
            "unknown_field")
        @Expect(documentationQueryExitCode(invalid.toJson()), 2)
        @Expect(documentationQueryExitCode(
            "{\"schemaVersion\":\"cjdoc.query-result/4\",\"status\":\"ambiguous\"}"), 0)
        let broken = queryResult(query, "{not json")
        @Expect(broken.get("status").getOrThrow().asString(), "invalid_request")
        // Continuation is bound to the exact request and the frozen content.
        let first = queryResult(query, "{\"operation\":\"search\",\"query\":\"catalogue\",\"limit\":1}")
        let items = first.get("result").getOrThrow().asObject().get("items").getOrThrow().asArray()
        @Expect(items.size(), 1)
        let next = first.get("completeness").getOrThrow().asObject().get("query").getOrThrow()
            .asObject().get("next").getOrThrow().asString()
        let second = queryResult(query, "{\"operation\":\"search\",\"query\":\"catalogue\"," +
            "\"limit\":1,\"cursor\":\"${next}\"}")
        @Expect(second.get("status").getOrThrow().asString(),
            first.get("status").getOrThrow().asString())
        let firstKey = items[0].asObject().get("identity").getOrThrow().asObject()
            .get("symbolKey").getOrThrow().asString()
        let secondItems = second.get("result").getOrThrow().asObject().get("items").getOrThrow()
            .asArray()
        @Expect(secondItems.size(), 1)
        let secondKey = secondItems[0].asObject().get("identity").getOrThrow().asObject()
            .get("symbolKey").getOrThrow().asString()
        @Expect(firstKey != secondKey, true)
        // A changed filter invalidates the old continuation explicitly.
        let widened = queryResult(query, "{\"operation\":\"search\",\"query\":\"catalogue\"," +
            "\"limit\":2,\"cursor\":\"${next}\"}")
        @Expect(widened.get("status").getOrThrow().asString(), "stale_cursor")
        // A changed snapshot identity invalidates it as well.
        let otherSnapshot = queryResult(query,
            "{\"operation\":\"search\",\"query\":\"catalogue\",\"limit\":1," +
            "\"snapshotId\":\"cjdoc:snapshot:v1:other\",\"cursor\":\"${next}\"}")
        @Expect(otherSnapshot.get("status").getOrThrow().asString(), "scope_mismatch")
        // Zero is a requested page size, not an absence result.
        let zero = queryResult(query, "{\"operation\":\"search\",\"query\":\"catalogue\",\"limit\":0}")
        @Expect(zero.get("result").getOrThrow().asObject().get("items").getOrThrow()
            .asArray().size(), 0)
        @Expect(zero.get("completeness").getOrThrow().asObject().get("query").getOrThrow()
            .asObject().get("next").getOrThrow().isNull, true)
    }

    @TestCase
    func getSymbolReportsMissingDocumentationWithoutInventingIt(): Unit {
        let query = session()
        let result = queryResult(query,
            "{\"operation\":\"get_symbol\",\"symbolId\":\"${opaqueId()}\",\"preset\":\"summary\"}")
        @Expect(result.get("status").getOrThrow().asString(), "ok")
        let content = result.get("completeness").getOrThrow().asObject().get("content")
            .getOrThrow().asObject()
        let missing = content.get("missingSections").getOrThrow().asArray()
        var sawDescriptionMissing = false
        for (index in 0..missing.size()) {
            if (missing[index].asString() == "description") { sawDescriptionMissing = true }
        }
        @Expect(sawDescriptionMissing, true)
        let text = result.get("text").getOrThrow().asString()
        @Expect(text.contains("## Signature"), true)
        @Expect(text.contains("public func opaque(): Unit"), true)
    }

    @TestCase
    func ambiguousIdentityAcrossScopesIsARegularResult(): Unit {
        let first = queryDocumentation()
        let second = queryDocumentation(projectName: "query-fixture-second")
        // Distinct captured content produces a distinct snapshot identity.
        let query = DocumentationQuerySession([first, second])
        let result = queryResult(query, "{\"operation\":\"get_symbol\",\"symbolId\":\"${addIntId()}\"}")
        @Expect(result.get("status").getOrThrow().asString(), "ambiguous")
        let items = result.get("result").getOrThrow().asObject().get("items").getOrThrow().asArray()
        @Expect(items.size(), 2)
        let snapshots = HashSet<String>()
        for (index in 0..items.size()) {
            let identity = items[index].asObject().get("identity").getOrThrow().asObject()
            let _ = snapshots.add(identity.get("snapshotId").getOrThrow().asString())
        }
        @Expect(snapshots.size, 2)
        // Naming one snapshot resolves it exactly.
        let only = queryResult(query, "{\"operation\":\"get_symbol\",\"symbolId\":\"${addIntId()}\"," +
            "\"snapshotId\":\"${api_render.documentationSnapshotId(first)}\"}")
        @Expect(only.get("status").getOrThrow().asString(), "ok")
        let unknown = queryResult(query, "{\"operation\":\"get_symbol\",\"symbolId\":\"${addIntId()}\"," +
            "\"snapshotId\":\"cjdoc:snapshot:v1:not-loaded\"}")
        @Expect(unknown.get("status").getOrThrow().asString(), "scope_mismatch")
    }

    @TestCase
    func searchPaginatesSnapshotIdentitiesGloballyWithoutMergingCanonicalIds(): Unit {
        let first = queryDocumentation()
        let second = queryDocumentation(projectName: "query-fixture-second")
        let firstSnapshot = api_render.documentationSnapshotId(first)
        let secondSnapshot = api_render.documentationSnapshotId(second)
        let low = if (firstSnapshot < secondSnapshot) { firstSnapshot } else { secondSnapshot }
        let high = if (firstSnapshot < secondSnapshot) { secondSnapshot } else { firstSnapshot }
        let expected = [
            (low, addIntId()), (low, addStringId()),
            (high, addIntId()), (high, addStringId())
        ]
        let query = DocumentationQuerySession([first, second])
        for ((profile, selection) in [
            ("full-ir", "\"mode\":\"discovery\",\"query\":\"add\""),
            ("bounded-static", "\"filters\":[{\"field\":\"name\",\"op\":\"eq\",\"value\":\"add\"}]")
        ]) {
            let request = JsonNode.parse("{\"operation\":\"search\",\"limit\":1," +
                "\"profile\":\"${profile}\",${selection}}").asObject()
            let seen = HashSet<String>()
            for (page in 0..expected.size) {
                let response = queryResult(query, request.toJson())
                @Expect(response.get("status").getOrThrow().asString(), "ok")
                let completeness = response.get("completeness").getOrThrow().asObject()
                    .get("query").getOrThrow().asObject()
                @Expect(completeness.get("offset").getOrThrow().asInt64(), page)
                @Expect(completeness.get("total").getOrThrow().asInt64(), 4)
                @Expect(completeness.get("returned").getOrThrow().asInt64(), 1)
                @Expect(completeness.get("complete").getOrThrow().asBool(), page == 3)
                let coverage = completeness.get("coverage").getOrThrow().asObject()
                @Expect(coverage.get("profile").getOrThrow().asString(), profile)
                @Expect(coverage.get("bodyComplete").getOrThrow().asBool(), profile == "full-ir")
                @Expect(coverage.get("truncatedEntries").getOrThrow().asInt64(),
                    if (profile == "full-ir") { 0 } else { 2 })
                let items = response.get("result").getOrThrow().asObject()
                    .get("items").getOrThrow().asArray()
                @Expect(items.size(), 1)
                let identity = items[0].asObject().get("identity").getOrThrow().asObject()
                let snapshotId = identity.get("snapshotId").getOrThrow().asString()
                let symbolId = identity.get("symbolId").getOrThrow().asString()
                @Expect(snapshotId, expected[page][0])
                @Expect(symbolId, expected[page][1])
                @Expect(seen.add(snapshotId + "\n" + symbolId), true)
                let next = completeness.get("next").getOrThrow()
                if (page < 3) {
                    request.put("cursor", JsonNode.string(next.asString()))
                } else {
                    @Expect(next.kind(), JsonKind.Null)
                }
            }
            @Expect(seen.size, 4)
        }
    }

    @TestCase
    func conceptsCarryPageIdentityOnlyAndRelationsStayBounded(): Unit {
        let query = session()
        let missingPage = queryResult(query,
            "{\"operation\":\"get_symbol\",\"pageId\":\"fixture:page:absent\"}")
        @Expect(missingPage.get("status").getOrThrow().asString(), "not_found")
        let relations = queryResult(query, "{\"operation\":\"get_symbol\",\"symbolId\":\"${addIntId()}\"," +
            "\"sections\":[\"signature\",\"relations\"]," +
            "\"relations\":{\"depth\":1,\"limit\":2,\"direction\":\"both\"}}")
        @Expect(relations.get("status").getOrThrow().asString(), "ok")
        let owned = relations.get("result").getOrThrow().asObject().get("relations").getOrThrow()
            .asArray()
        @Expect(owned.size() <= 2, true)
        if (owned.size() > 0) {
            let edge = owned[0].asObject()
            @Expect(edge.get("kind").getOrThrow().asString(), "owner")
            let target = edge.get("to").getOrThrow().asObject()
            @Expect(target.get("symbolId").getOrThrow().asString(), catalogId())
            @Expect(target.get("pageId").getOrThrow().isNull, true)
        }
        // Depth 0 is an explicit omission with a real retry, not an empty success.
        let noDepth = queryResult(query, "{\"operation\":\"get_symbol\",\"symbolId\":\"${addIntId()}\"," +
            "\"sections\":[\"signature\",\"relations\"],\"relations\":{\"depth\":0}}")
        let omitted = noDepth.get("completeness").getOrThrow().asObject().get("content")
            .getOrThrow().asObject().get("omittedSections").getOrThrow().asArray()
        var sawDepth = false
        for (index in 0..omitted.size()) {
            let value = omitted[index].asObject()
            if (value.get("reason").getOrThrow().asString() == "relation_depth") { sawDepth = true }
            @Expect(value.get("next").getOrThrow().isNull, false)
        }
        @Expect(sawDepth, true)
    }

    @TestCase
    func conceptualPageBudgetRetriesTheIntactCapturedPage(): Unit {
        let query = session()
        let small = queryResult(query, "{\"operation\":\"get_symbol\",\"pageId\":\"query-guide\"," +
            "\"sections\":[\"description\"],\"maxBytes\":1024}")
        @Expect(small.get("status").getOrThrow().asString(), "budget_exceeded")
        let required = small.get("error").getOrThrow().asObject().get("requiredBytes").getOrThrow().asInt64()
        let retried = queryResult(query, "{\"operation\":\"get_symbol\",\"pageId\":\"query-guide\"," +
            "\"sections\":[\"description\"],\"maxBytes\":${required}}")
        @Expect(retried.get("status").getOrThrow().asString(), "ok")
        let item = retried.get("result").getOrThrow().asObject().get("items").getOrThrow().asArray()[0].asObject()
        let identity = item.get("identity").getOrThrow().asObject()
        @Expect(identity.get("symbolId").getOrThrow().isNull, true)
        @Expect(identity.get("pageId").getOrThrow().asString(), "query-guide")
        let page = item.get("sections").getOrThrow().asArray()[0].asObject().get("value").getOrThrow().asObject()
        @Expect(page.get("text").getOrThrow().asString(), queryGuidePage().text)
        @Expect(page.get("markdown").getOrThrow().asObject().get("kind").getOrThrow().asString(), "document")
        let sourceOnly = queryResult(query, "{\"operation\":\"get_symbol\",\"pageId\":\"query-guide\"," +
            "\"sections\":[\"source\"],\"maxBytes\":1024}")
        @Expect(sourceOnly.get("text").getOrThrow().asString().contains("Guide body keeps Unicode"), false)
        let sourceItem = sourceOnly.get("result").getOrThrow().asObject().get("items").getOrThrow().asArray()[0].asObject()
        @Expect(sourceItem.get("source").getOrThrow().asObject().get("url").getOrThrow().isNull, true)
        let invalid = queryResult(query, "{\"operation\":\"get_symbol\",\"pageId\":\"query-guide\"," +
            "\"sections\":[\"parameters\"]}")
        @Expect(invalid.get("status").getOrThrow().asString(), "invalid_request")
    }

    @TestCase
    func exitCodeAcceptsResultsAboveTheGenericJsonBufferDefault(): Unit {
        let payload = String.fromUtf8(Array<Byte>(9 * 1024 * 1024, repeat: b'x'))
        let result = JsonNode.object()
        result.put("schemaVersion", JsonNode.string("cjdoc.query-result/5"))
        result.put("status", JsonNode.string("ok"))
        result.put("text", JsonNode.string(payload))
        @Expect(documentationQueryExitCode(result.toJson()), 0)
    }

    @TestCase
    func sameInputProducesTheSameResultAndReportsItsCatalog(): Unit {
        let query = session()
        let request = "{\"operation\":\"search\",\"name\":\"add\"}"
        let first = query.execute(request)
        let second = query.execute(request)
        @Expect(first, second)
        let result = JsonNode.parse(first).asObject()
        let scope = result.get("scope").getOrThrow().asObject()
        @Expect(scope.get("catalogId").getOrThrow().asString().startsWith("cjdoc:catalog:v1:"), true)
        let snapshots = scope.get("snapshots").getOrThrow().asArray()
        @Expect(snapshots.size(), 1)
        @Expect(snapshots[0].asObject().get("sourceKind").getOrThrow().asString(), "public-model")
        @Expect(result.get("schemaVersion").getOrThrow().asString(), "cjdoc.query-result/5")
    }

    @TestCase
    func searchPreviewBoundsCountUnicodeScalarsInsteadOfUtf8Bytes(): Unit {
        let defaultValue = StringBuilder()
        for (_ in 0..200) { defaultValue.append("汉") }
        for (glyph in ["汉", "😀"]) {
            for (count in [100, 240, 241]) {
                let summary = StringBuilder()
                for (_ in 0..count) { summary.append(glyph) }
                let expected = StringBuilder()
                for (_ in 0..(if (count <= 240) { count } else { 239 })) {
                    expected.append(glyph)
                }
                if (count > 240) { expected.append("…") }
                let documentation = queryPreviewDocumentation(summary.toString(), defaultValue.toString())
                let query = DocumentationQuerySession(documentation)
                let response = queryResult(query,
                    "{\"operation\":\"search\",\"name\":\"preview\",\"profile\":\"bounded-static\"}")
                @Expect(response.get("status").getOrThrow().asString(), "ok")
                let items = querySearchItems(response)
                @Expect(items.size(), 1)
                let item = items[0].asObject()
                @Expect(item.get("summary").getOrThrow().asString(), expected.toString())
                @Expect(item.get("signature").getOrThrow().asString(),
                    documentation.declarations[0].headerSpelling)
            }
        }
    }

    @TestCase
    func touchedShardsQuerySessionLooksUpSymbolByIdAndReportsScope(): Unit {
        let bundle = testRepositoryRoot().join("tests/fixtures/golden-v23/basic").toString()
        let session = DocumentationQuerySession([bundle], verificationScope: "touched_shards")
        let parserId = "cjdoc:v2:cjdoc%3Amodule%3Av1%3Aroot::basic::class:Parser#g1()"
        let ok = queryResult(session,
            "{\"operation\":\"get_symbol\",\"symbolId\":\"${parserId}\",\"preset\":\"summary\"}")
        @Expect(ok.get("status").getOrThrow().asString(), "ok")
        @Expect(ok.get("scope").getOrThrow().asObject().get("verificationScope").getOrThrow().asString(),
            "touched_shards")
        let items = ok.get("result").getOrThrow().asObject().get("items").getOrThrow().asArray()
        @Expect(items.size(), 1)
        let first = ok.get("scope").getOrThrow().asObject().get("snapshots").getOrThrow().asArray()[0].asObject()
        let pinned = first.get("snapshotId").getOrThrow().asString()
        let missing = queryResult(session,
            "{\"operation\":\"get_symbol\",\"snapshotId\":\"${pinned}\",\"symbolId\":\"cjdoc:v2:cjdoc%3Amodule%3Av1%3Aroot::basic::class:Absent#g0()\"}")
        @Expect(missing.get("status").getOrThrow().asString(), "not_found")
        @Expect(missing.get("scope").getOrThrow().asObject().get("verificationScope").getOrThrow().asString(),
            "touched_shards")
        let searchRejected = queryResult(session, "{\"operation\":\"search\",\"name\":\"Parser\"}")
        @Expect(searchRejected.get("status").getOrThrow().asString(), "invalid_request")
        @Expect(searchRejected.get("scope").getOrThrow().asObject().get("verificationScope").getOrThrow().asString(),
            "touched_shards")
        let outgoingDefault = queryResult(session,
            "{\"operation\":\"get_symbol\",\"symbolId\":\"${parserId}\",\"sections\":[\"relations\"],\"relations\":{\"direction\":\"outgoing\",\"depth\":1}}")
        @Expect(outgoingDefault.get("status").getOrThrow().asString(), "ok")
        let qDefault = outgoingDefault.get("completeness").getOrThrow().asObject().get("query").getOrThrow().asObject()
        @Expect(qDefault.get("complete").getOrThrow().asBool(), false)
        @Expect(qDefault.get("reason").getOrThrow().asString(), "touched_shards_omits_member_edges")
        let outgoingInherits = queryResult(session,
            "{\"operation\":\"get_symbol\",\"symbolId\":\"${parserId}\",\"sections\":[\"relations\"],\"relations\":{\"direction\":\"outgoing\",\"depth\":1,\"kinds\":[\"inherits\"]}}")
        @Expect(outgoingInherits.get("status").getOrThrow().asString(), "ok")
        let qInherits = outgoingInherits.get("completeness").getOrThrow().asObject().get("query").getOrThrow().asObject()
        @Expect(qInherits.get("complete").getOrThrow().asBool(), true)
    }

    @TestCase
    func touchedShardsQueryPreservesBundleWideLanguages(): Unit {
        let dir = Directory.createTemp(canonicalize(getTempDirectory()))
        try {
            let modId = "cjdoc:module:v1:touched-lang-probe"
            let cacheId = "cjdoc:v2:cjdoc%3Amodule%3Av1%3Atouched-lang-probe::demo::class:Cache#g0()"
            let commitId = "cjdoc:v2:cjdoc%3Amodule%3Av1%3Atouched-lang-probe::demo::Cache::function:commit#g0()"
            let zhBody = "Never publish a partial captured result."
            let zhMd = MarkdownNode("document", children: [
                MarkdownNode("admonition", MarkdownNodeMetadata.forAdmonition("danger"), children: [
                    MarkdownNode("paragraph", children: [MarkdownNode("text", literal: zhBody)])
                ])
            ])
            let zhTag = api_model.DocTag("danger", "", zhBody, contentLanguage: Some("zh-CN"),
                translationState: "unpaired", descriptionMarkdown: Some(zhMd))
            let zhText = DocumentationText("", "danger", "", Some("zh-CN"), zhBody, zhMd, state: "unpaired")
            let commitComment = api_model.DocComment("", "", "", MarkdownNode("document", children: [
                MarkdownNode("paragraph", children: [MarkdownNode("text", literal: "Apply one update.")])
            ]), tags: [zhTag], localizedTexts: [zhText], localizationScope: "admonitions")
            let cacheSym = api_model.SymbolDoc(cacheId, "class", "Cache", "demo.Cache", "demo", modId, "public",
                SourceRange("src/cache.cj", SourcePosition(1, 1, 0), SourcePosition(1, 20, 19)),
                "public class Cache", api_model.SemanticInfo("partial", "ast"))
            let commitSym = api_model.SymbolDoc(commitId, "function", "commit", "demo.Cache.commit", "demo", modId, "public",
                SourceRange("src/cache.cj", SourcePosition(2, 1, 20), SourcePosition(2, 30, 49)),
                "public func commit(): Unit", api_model.SemanticInfo("partial", "ast"),
                ownerId: Some(cacheId), documentation: Some(commitComment))
            let documentation = api_model.DocumentationSet(GeneratorInfo("cjdoc", "test"), "complete",
                ProjectInfo("touched-lang-probe"), ConfigurationSnapshot(audience: "external", lintProfile: "off"),
                providers: [ProviderInfo("ast", "1.0", modId, "partial",
                    SemanticCapabilities(false, false, false, false, false))],
                modules: [ModuleDoc(modId, "touched-lang-probe", "root", "", packageNames: ["demo"])],
                packages: [PackageDoc("demo", modId, sourceFiles: ["src/cache.cj"], symbolIds: [cacheId, commitId])],
                files: [FileDoc("src/cache.cj", modId, "demo")],
                declarations: [cacheSym, commitSym])
            let outDir = dir.join("out")
            let _ = withOutputPublication(outDir.toString(), true, { publication =>
                appendDocIrBundle(publication.begin(), documentation)
                0
            })
            let bundle = outDir.join("doc-ir").toString()
            let whole = DocumentationQuerySession([bundle])
            let touched = DocumentationQuerySession([bundle], verificationScope: "touched_shards")

            let zhReq = "{\"operation\":\"get_symbol\",\"symbolId\":\"${cacheId}\",\"language\":\"zh-CN\",\"preset\":\"summary\"}"
            @Expect(queryResult(whole, zhReq).get("status").getOrThrow().asString(), "ok")
            let touchedZh = queryResult(touched, zhReq)
            @Expect(touchedZh.get("status").getOrThrow().asString(), "ok")
            @Expect(touchedZh.get("scope").getOrThrow().asObject().get("verificationScope").getOrThrow().asString(),
                "touched_shards")

            let frReq = "{\"operation\":\"get_symbol\",\"symbolId\":\"${cacheId}\",\"language\":\"fr\",\"preset\":\"summary\"}"
            @Expect(queryResult(whole, frReq).get("status").getOrThrow().asString(), "scope_mismatch")
            @Expect(queryResult(touched, frReq).get("status").getOrThrow().asString(), "scope_mismatch")
        } finally {
            let _ = removeIfExists(dir, recursive: true)
        }
    }

    @TestCase
    func touchedShardsQueryPreservesOverloadRoutes(): Unit {
        let bundle = testRepositoryRoot().join("tests/fixtures/golden-v23/functions").toString()
        let whole = DocumentationQuerySession([bundle])
        let touched = DocumentationQuerySession([bundle], verificationScope: "touched_shards")
        let parseStringId = "cjdoc:v2:cjdoc%3Amodule%3Av1%3Aroot::functions_fixture::function:parse#g0(String)"
        let req = "{\"operation\":\"get_symbol\",\"symbolId\":\"${parseStringId}\",\"preset\":\"summary\"}"

        let wholeReply = queryResult(whole, req)
        let touchedReply = queryResult(touched, req)
        @Expect(wholeReply.get("status").getOrThrow().asString(), "ok")
        @Expect(touchedReply.get("status").getOrThrow().asString(), "ok")

        let wholeReps = querySearchItems(wholeReply)[0].asObject().get("representations").getOrThrow().toJson()
        let touchedReps = querySearchItems(touchedReply)[0].asObject().get("representations").getOrThrow().toJson()
        @Expect(touchedReps, wholeReps)
        @Expect(!touchedReps.contains("\"functions_fixture/parse/index.html\""))
    }
}
