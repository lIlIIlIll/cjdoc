package cjdoc.render

import cjdoc.render.foundation.RenderArtifact
import cjdoc.render.html.RenderProjection
import cjdoc.render.agent.DocumentationReadSnapshot
import cjdoc.render.routes.pageRootPrefix
import cjdoc.render.codec.{decodeDocIr, encodeDocIr, jsonArrayValues}
import cjdoc.model.*
import std.collection.*
import std.unittest.*
import std.unittest.testmacro.*
import yjson.*

// Primary reader pages; machine representations are checked separately.
private func suite5ReaderText(artifacts: Array<RenderArtifact>): String {
    let out = StringBuilder()
    for (artifact in artifacts) {
        if (artifact.isBinary || artifact.path.startsWith("html/agent/") ||
            (!artifact.path.endsWith(".html") && !artifact.path.endsWith(".md"))) { continue }
        out.append(artifact.content)
    }
    out.toString()
}

private let CODEC_RENDERER_MODULE = "cjdoc:module:v1:renderer-fixture"
private let CODEC_TYPE_LINK_PREFIX = "cjdoc:v2:cjdoc%3Amodule%3Av1%3Atype-links::fixture::"
private let CODEC_ACCEPT_ID = CODEC_TYPE_LINK_PREFIX + "function:accept#g0()"
private let CODEC_COMPUTE_ID = "cjdoc:v2:cjdoc%3Amodule%3Av1%3Acanonical-types::fixture::function:compute#g0()"

private func codecFixtureProviders(moduleId: String): Array<ProviderInfo> {
    [
        ProviderInfo("ast", "test", moduleId, "partial",
            SemanticCapabilities(true, true, true, false, false)),
        ProviderInfo("types", "test", moduleId, "resolved",
            SemanticCapabilities(false, false, false, true, false))
    ]
}

private func codecRenderedText(artifacts: Array<RenderArtifact>): String {
    suite5ReaderText(artifacts)
}

private func codecRendererFixture(provenance!: SourceProvenance =
    SourceProvenance.unavailable("no_registration")): DocumentationSet {
    let source = SourceRange("src/api.cj", SourcePosition(1, 1, 0), SourcePosition(1, 2, 1))
    let symbolId = "cjdoc:v2:cjdoc%3Amodule%3Av1%3Arenderer-fixture::fixture::function:topic#g0()"
    let heading = MarkdownNode("heading", MarkdownNodeMetadata.forHeading(1),
        children: [MarkdownNode("text", literal: "Topic")])
    let firstItem = MarkdownNode("list_item", MarkdownNodeMetadata.forListItem("checked"),
        children: [MarkdownNode("paragraph", children: [MarkdownNode("text", literal: "First")])])
    let secondItem = MarkdownNode("list_item", MarkdownNodeMetadata.forListItem("notTask"),
        children: [MarkdownNode("paragraph", children: [MarkdownNode("text", literal: "Second")])])
    let list = MarkdownNode("list", MarkdownNodeMetadata.forList("ordered", 3, "parenthesis", false),
        children: [firstItem, secondItem])
    let table = MarkdownNode("table", MarkdownNodeMetadata.forTable(["center", "none"]),
        children: [
            MarkdownNode("table_row", MarkdownNodeMetadata.forTableRow(true), children: [
                MarkdownNode("table_cell", MarkdownNodeMetadata.forTableCell("center"),
                    children: [MarkdownNode("text", literal: "Left")]),
                MarkdownNode("table_cell", MarkdownNodeMetadata.forTableCell("none"),
                    children: [MarkdownNode("text", literal: "Right")])
            ]),
            MarkdownNode("table_row", MarkdownNodeMetadata.forTableRow(false), children: [
                MarkdownNode("table_cell", MarkdownNodeMetadata.forTableCell("center"),
                    children: [MarkdownNode("text", literal: "one")]),
                MarkdownNode("table_cell", MarkdownNodeMetadata.forTableCell("none"),
                    children: [MarkdownNode("text", literal: "two")])
            ])
        ])
    let code = MarkdownNode("code_block", MarkdownNodeMetadata.forCodeBlock("fenced", Some("~"),
        4, "cangjie {.numberLines}", "cangjie", "{.numberLines}"), literal: "println(1)")
    let markdown = MarkdownNode("document", children: [heading, list, table, code])
    let symbol = SymbolDoc(symbolId, "function", "topic", "fixture.topic", "fixture",
        CODEC_RENDERER_MODULE, "public", source, "public func topic(): Unit",
        SemanticInfo("partial", "ast"),
        returnType: Some(TypeRef("primitive", "Unit", SemanticType("resolved",
            canonical: Some("std.core.Unit"), provider: Some("types")))),
        documentation: Some(DocComment("raw", "summary", "", markdown)))
    DocumentationSet(GeneratorInfo("cjdoc", "test"), "complete", ProjectInfo("renderer-fixture"),
        ConfigurationSnapshot(lintProfile: "off"),
        providers: codecFixtureProviders(CODEC_RENDERER_MODULE),
        modules: [ModuleDoc(CODEC_RENDERER_MODULE, "renderer-fixture", "root", "",
            packageNames: ["fixture"])],
        packages: [PackageDoc("fixture", CODEC_RENDERER_MODULE, sourceFiles: ["src/api.cj"],
            symbolIds: [symbolId])],
        files: [FileDoc("src/api.cj", CODEC_RENDERER_MODULE, "fixture", provenance: provenance)],
        declarations: [symbol])
}

private func codecTypeLinkDeclaration(id: String, kind: String, name: String,
    canonical: String): SymbolDoc {
    let moduleId = "cjdoc:module:v1:type-links"
    SymbolDoc(id, kind, name, canonical, "fixture", moduleId, "public",
        SourceRange("src/api.cj", SourcePosition(1, 1, 0), SourcePosition(1, 2, 1)),
        "public ${kind} ${name}", SemanticInfo("partial", "ast"))
}

private func codecTypeLinkDocument(returnType: TypeRef,
    parameters!: Array<ParameterDoc> = [], declarations!: Array<SymbolDoc> = []): DocumentationSet {
    let moduleId = "cjdoc:module:v1:type-links"
    let source = SourceRange("src/api.cj", SourcePosition(1, 1, 0), SourcePosition(1, 2, 1))
    let functionId = CODEC_ACCEPT_ID
    let function = SymbolDoc(functionId, "function", "accept", "fixture.accept", "fixture",
        moduleId, "public", source, "public func accept", SemanticInfo("partial", "ast"),
        parameters: parameters, returnType: Some(returnType))
    let symbols = ArrayList<SymbolDoc>()
    let ids = ArrayList<String>()
    for (declaration in declarations) {
        symbols.add(declaration)
        ids.add(declaration.id)
    }
    symbols.add(function)
    ids.add(functionId)
    DocumentationSet(GeneratorInfo("cjdoc", "test"), "complete", ProjectInfo("type-links"),
        ConfigurationSnapshot(lintProfile: "off"),
        providers: codecFixtureProviders(moduleId),
        modules: [ModuleDoc(moduleId, "type-links", "root", "", packageNames: ["fixture"])],
        packages: [PackageDoc("fixture", moduleId, sourceFiles: ["src/api.cj"],
            symbolIds: ids.toArray())],
        files: [FileDoc("src/api.cj", moduleId, "fixture")], declarations: symbols.toArray())
}

private func codecTypeDocument(returnType: TypeRef, canonicalTypes!: Bool,
    documentation!: ?DocComment = None): DocumentationSet {
    let moduleName = if (canonicalTypes) { "canonical-types" }
        else { "source-types" }
    let moduleId = "cjdoc:module:v1:${moduleName}"
    let symbolId = "cjdoc:v2:cjdoc%3Amodule%3Av1%3A${moduleName}::fixture::function:compute#g0()"
    let source = SourceRange("src/api.cj", SourcePosition(1, 1, 0), SourcePosition(1, 2, 1))
    let symbol = SymbolDoc(symbolId, "function", "compute", "fixture.compute", "fixture",
        moduleId, "public", source, "public func compute", SemanticInfo("partial", "ast"),
        returnType: Some(returnType), documentation: documentation)
    DocumentationSet(GeneratorInfo("cjdoc", "test"), "complete", ProjectInfo("type-document"),
        ConfigurationSnapshot(lintProfile: "off"),
        providers: codecFixtureProviders(moduleId),
        modules: [ModuleDoc(moduleId, moduleName, "root", "", packageNames: ["fixture"])],
        packages: [PackageDoc("fixture", moduleId, sourceFiles: ["src/api.cj"],
            symbolIds: [symbolId])],
        files: [FileDoc("src/api.cj", moduleId, "fixture")],
        declarations: [symbol])
}


@Test
class ModelCodecCurrentSuite5 {
    @TestCase
    func provenanceIsRequiredAndReplaysOnlyItsCapturedEvidence(): Unit {
        let digest = "sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
        let revision = "0123456789012345678901234567890123456789"
        let provenance = SourceProvenance("verified", "receipt_matched",
            repository: Some(RepositoryInfo("https://github.com/example/library", revision)),
            repositoryPath: Some("src/中文 path#?.cj"), sourceDigest: Some(digest),
            normalizedDigest: Some(digest), evidenceIdentity: Some(digest),
            evidenceKind: "caller_pinned_receipt")
        let encoded = encodeDocIr(codecRendererFixture(provenance: provenance))
        let replay = decodeDocIr(encoded)
        @Expect(replay.files[0].provenance.state, "verified")
        @Expect(replay.files[0].provenance.repositoryPath, Some("src/中文 path#?.cj"))
        @Expect(replay.files[0].provenance.evidenceIdentity, Some(digest))
        @Expect(replay.files[0].provenance.repository.getOrThrow().provider, "github")
        let invalid = JsonNode.parse(encoded).asObject()
        let repository = invalid["files"].asArray()[0].asObject()["provenance"].asObject()["repository"].asObject()
        let _ = repository.remove("provider")
        @ExpectThrows[IllegalArgumentException](decodeDocIr(invalid.toJson()))
        repository.put("provider", JsonNode.string("gitlab"))
        @ExpectThrows[IllegalArgumentException](decodeDocIr(invalid.toJson()))
        repository.put("url", JsonNode.string("https://git.example.test/group/../library"))
        @ExpectThrows[IllegalArgumentException](decodeDocIr(invalid.toJson()))
        repository.put("url", JsonNode.string("https://git.example.test/team/group/library"))
        let custom = decodeDocIr(invalid.toJson()).files[0].provenance
        @Expect(custom.repository.getOrThrow().provider, "gitlab")
        @Expect(custom.evidenceIdentity, Some(digest))
        let missing = JsonNode.parse(encoded).asObject()
        for (file in jsonArrayValues(missing.get("files").getOrThrow().asArray())) {
            let _ = file.asObject().remove("provenance")
        }
        @ExpectThrows[IllegalArgumentException](decodeDocIr(missing.toJson()))
        @Expect(encodeDocIr(replay), encoded)
        @ExpectThrows[IllegalArgumentException](decodeDocIr(encoded.replace(
            "\"evidenceIdentity\": \"" + digest + "\"", "\"evidenceIdentity\": null")))
        @ExpectThrows[IllegalArgumentException](decodeDocIr(encoded.replace(
            "\"state\": \"verified\"", "\"state\": \"declared\"")))
        @ExpectThrows[IllegalArgumentException](decodeDocIr(encoded.replace(
            "\"sourcePrefix\": \"\"", "\"sourcePrefix\": \"\", \"repositoryPath\": null")))
    }

    @TestCase
    func capturedAdmonitionIdentityAndScopeSurviveCurrentOnlyReplay(): Unit {
        let source = SourceRange("src/api.cj", SourcePosition(1, 1, 0), SourcePosition(1, 2, 1))
        let body = MarkdownNode("document", children: [
            MarkdownNode("admonition", MarkdownNodeMetadata.forAdmonition("warning"), children: [
                MarkdownNode("paragraph", children: [MarkdownNode("text", literal: "Keep the resource alive.")])
            ])
        ])
        let id = CODEC_COMPUTE_ID
        let fieldId = id + ":doc:warning:author-lifetime"
        let comment = DocComment("raw", "Original summary", "", MarkdownNode("document"),
            localizationScope: "admonitions", tags: [
                DocTag("warning", "", "Keep the resource alive.", entryId: Some("lifetime"), source: Some(source),
                    descriptionMarkdown: Some(body), fieldId: fieldId, translationState: "unknown")
            ], localizedTexts: [
                DocumentationText(fieldId, "warning", "", None, "Keep the resource alive.", body,
                    entryId: Some("lifetime"), source: Some(source))
            ])
        let documentation = codecTypeDocument(
            TypeRef("primitive", "Unit", SemanticType("resolved", canonical: Some("std.core.Unit"),
                provider: Some("types"))), canonicalTypes: true, documentation: Some(comment))
        let encoded = encodeDocIr(documentation)
        let replay = decodeDocIr(encoded)
        let captured = renderTestDeclaration(replay, id).documentation.getOrThrow()
        @Expect(captured.localizationScope, "admonitions")
        @Expect(captured.summary, "Original summary")
        @Expect(captured.tags[0].entryId, Some("lifetime"))
        @Expect(captured.tags[0].source.getOrThrow().end.byteOffset, 1)
        @Expect(captured.localizedTexts[0].markdown.children[0].metadata.getOrThrow().admonitionLevel, Some("warning"))
        @Expect(encodeDocIr(replay), encoded)
        @ExpectThrows[IllegalArgumentException](decodeDocIr(encoded.replace("cjdoc.doc-ir/22", "cjdoc.doc-ir/17")))
        @ExpectThrows[IllegalArgumentException](decodeDocIr(encoded.replace("\"level\": \"warning\"", "\"level\": \"unknown\"")))
        @ExpectThrows[IllegalArgumentException](decodeDocIr(encoded.replace("\"level\": \"warning\"", "\"level\": \"warning\", \"title\": \"Injected\"")))
    }

    @TestCase
    func replayRejectsEmptyInlineAndNestedAdmonitionBlocks(): Unit {
        let paragraph = MarkdownNode("paragraph", children: [MarkdownNode("text", literal: "risk")])
        let valid = MarkdownNode("admonition", MarkdownNodeMetadata.forAdmonition("danger"), children: [paragraph])
        for (invalid in [
            MarkdownNode("admonition", MarkdownNodeMetadata.forAdmonition("danger")),
            MarkdownNode("admonition", MarkdownNodeMetadata.forAdmonition("danger"),
                children: [MarkdownNode("text", literal: "inline")]),
            MarkdownNode("admonition", MarkdownNodeMetadata.forAdmonition("danger"), children: [valid]),
            MarkdownNode("block_quote", children: [valid])
        ]) {
            let comment = DocComment("raw", "", "", MarkdownNode("document", children: [invalid]))
            let documentation = codecTypeDocument(
                TypeRef("primitive", "Unit", SemanticType("resolved", canonical: Some("std.core.Unit"),
                    provider: Some("types"))), canonicalTypes: true, documentation: Some(comment))
            @ExpectThrows[IllegalArgumentException](encodeDocIr(documentation))
        }
    }

    @TestCase
    func renderersPreserveClosedMarkdownMetadata(): Unit {
        let documentation = codecRendererFixture()
        let markdown = codecRenderedText(MarkdownDocumentationRenderer().render(documentation))
        let html = suite5ReaderText(HtmlDocumentationRenderer().render(documentation))
        @Expect(markdown.contains("#### Topic"))
        @Expect(markdown.contains("3) [x] First\n\n4) Second"))
        @Expect(markdown.contains("| :---: |"))
        @Expect(markdown.contains("~~~~cangjie {.numberLines}"))
        @Expect(html.contains("--doc-topic"))
        @Expect(html.contains("<ol start=\"3\">"))
        @Expect(html.contains("type=\"checkbox\" disabled checked"))
        @Expect(html.contains("<div class=\"cj-table-wrap\"><table class=\"cj-table\">"), true)
        @Expect(html.contains("<th class=\"cj-align-center\">"))
        @Expect(html.contains("data-language=\"cangjie\""))
        @Expect(html.contains("data-cjdoc-attributes=\"{.numberLines}\""))
    }

    @TestCase
    func authoredUnitReturnContractsSurviveAllReaderRepresentations(): Unit {
        let completion = "Publishes updates before returning"
        let ownership = "Preserves ownership of caller resources"
        let comment = DocComment("", "Completes the operation", "", MarkdownNode("document"),
            tags: [DocTag("return", "", completion), DocTag("returns", "", ownership)])
        let documentation = codecTypeDocument(
            TypeRef("primitive", "Unit", SemanticType("resolved", canonical: Some("std.core.Unit"),
                provider: Some("types"))), canonicalTypes: true, documentation: Some(comment))
        let html = suite5ReaderText(HtmlDocumentationRenderer().render(documentation))
        let markdown = codecRenderedText(MarkdownDocumentationRenderer().render(documentation))
        let snapshot = DocumentationReadSnapshot(documentation)
        let declaration = snapshot.renderDeclarationMarkdown(CODEC_COMPUTE_ID).getOrThrow()
        let structured = snapshot.renderDeclarationJson(CODEC_COMPUTE_ID).getOrThrow()
        for (contract in [completion, ownership]) {
            @Expect(html.contains(contract), true)
            @Expect(markdown.contains(contract), true)
            @Expect(declaration.contains(contract), true)
            @Expect(structured.contains(contract), true)
        }
    }

    @TestCase
    func unitReturnDocumentationIsNotAnHtmlExecutionSurface(): Unit {
        let comment = DocComment("", "Completes the operation", "", MarkdownNode("document"),
            tags: [DocTag("return", "", "Caller retains resources " +
                "<script>globalThis.cjdocReturnContractInjected = true</script>")])
        let documentation = codecTypeDocument(
            TypeRef("primitive", "Unit", SemanticType("resolved", canonical: Some("std.core.Unit"),
                provider: Some("types"))), canonicalTypes: true, documentation: Some(comment))
        let html = suite5ReaderText(HtmlDocumentationRenderer().render(documentation))
        @Expect(html.contains("Caller retains resources"), true)
        @Expect(html.contains("<script>globalThis.cjdocReturnContractInjected"), false)
    }

    @TestCase
    func rendererLinksResolvedTypesThroughSymbolIdsAndSplitsGenerics(): Unit {
        let intType = TypeRef("primitive", "Int64", SemanticType("resolved",
            canonical: Some("type-links.fixture.Int64"), provider: Some("types")))
        let stringType = TypeRef("primitive", "String", SemanticType("resolved",
            canonical: Some("type-links.fixture.String"), provider: Some("types")))
        let arrayType = TypeRef("generic", "Array<String>", SemanticType("resolved",
            canonical: Some("type-links.fixture.Array"), provider: Some("types")),
            arguments: [stringType])
        let arrayId = CODEC_TYPE_LINK_PREFIX + "struct:Array#g0()"
        let stringId = CODEC_TYPE_LINK_PREFIX + "struct:String#g0()"
        let intId = CODEC_TYPE_LINK_PREFIX + "struct:Int64#g0()"
        let declarations = [
            codecTypeLinkDeclaration(intId, "struct", "Int64", "fixture.Int64"),
            codecTypeLinkDeclaration(arrayId, "struct", "Array", "fixture.Array"),
            codecTypeLinkDeclaration(stringId, "struct", "String", "fixture.String")
        ]
        let documentation = codecTypeLinkDocument(intType,
            parameters: [ParameterDoc("left", intType), ParameterDoc("right", arrayType)],
            declarations: declarations)
        let artifacts = HtmlDocumentationRenderer().render(documentation)
        let html = codecRenderedText(artifacts)
        let projection = RenderProjection(documentation, buildApiRoutes: true)
        let functionPath = projection.symbolFileHref(CODEC_ACCEPT_ID)
        let int64Path = projection.symbolFileHref(intId)
        let arrayPath = projection.symbolFileHref(arrayId)
        let stringPath = projection.symbolFileHref(stringId)
        // Links are relative to the function body's real directory depth.
        let prefix = pageRootPrefix(functionPath)
        @Expect(html.contains("<dt class=\"cj-params__term\"><code class=\"cj-params__declaration\">" +
            "<span class=\"cj-params__name\">left</span>"), true)
        @Expect(html.contains("<dt class=\"cj-params__term\"><code class=\"cj-params__declaration\">" +
            "<span class=\"cj-params__name\">right</span>"), true)
        @Expect(html.contains("<a class=\"cj-type-link\" href=\"" + prefix + int64Path + "\">Int64</a>"))
        @Expect(html.contains("<a class=\"cj-type-link\" href=\"" + prefix + arrayPath +
            "\">Array</a>&lt;<a class=\"cj-type-link\" href=\"" + prefix + stringPath + "\">String</a>&gt;"))
        @Expect(html.contains("<span class=\"cj-returns__type\"><code><a class=\"cj-type-link\""))
        @Expect(!html.contains(">left</a>"))
    }

    @TestCase
    func rendererKeepsUnavailableAndAmbiguousTypesAsCode(): Unit {
        let externalType = TypeRef("semantic", "ExternalType", SemanticType("resolved",
            canonical: Some("external.DependencyType"), provider: Some("types")))
        let unavailableType = TypeRef("source", "UnknownType", SemanticType("unavailable"))
        let ambiguousType = TypeRef("source", "MaybeType", SemanticType("ambiguous",
            provider: Some("types")))
        let documentation = codecTypeLinkDocument(externalType,
            parameters: [ParameterDoc("unknown", unavailableType), ParameterDoc("maybe", ambiguousType)])
        let html = codecRenderedText(HtmlDocumentationRenderer().render(documentation))
        // Unavailable and ambiguous types stay plain code inside the parameter
        // type slot; only the resolved-but-unlinked case keeps a reason title.
        @Expect(html.contains("<span class=\"cj-params__type\"><code " +
            "title=\"Documentation link unavailable\">UnknownType</code></span>"), true)
        @Expect(html.contains("<span class=\"cj-params__type\"><code>MaybeType</code></span>"), true)
        @Expect(html.contains("<span class=\"cj-returns__type\"><code " +
            "title=\"Documentation link unavailable\">ExternalType</code></span>"), true)
        @Expect(!html.contains(">UnknownType</a>"))
        @Expect(!html.contains(">MaybeType</a>"))
        @Expect(!html.contains(">ExternalType</a>"))
    }

    @TestCase
    func rendererKeepsReturnTypeAndDescriptionOnOneRow(): Unit {
        let markdown = MarkdownNode("document", children: [MarkdownNode("paragraph",
            children: [MarkdownNode("text", literal: "Overview")])])
        let documentation = Some(DocComment("raw", "summary", "", markdown,
            tags: [DocTag("return", "", "The computed result.")]))
        let returnType = TypeRef("primitive", "Int64", SemanticType("resolved",
            canonical: Some("std.core.Int64"), provider: Some("types")))
        let html = codecRenderedText(HtmlDocumentationRenderer().render(codecTypeDocument(
            returnType, canonicalTypes: true, documentation: documentation)))
        @Expect(html.contains("Returns"))
        // The type and its description stay on one row of the returns block.
        @Expect(html.contains("<div class=\"cj-returns\"><span class=\"cj-returns__type\">" +
            "<code title=\"Documentation link unavailable\">Int64</code></span>" +
            "<div class=\"cj-returns__description\"><p>The computed result.</p>"))
    }
}
