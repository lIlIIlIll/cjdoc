package cjdoc

import cjdoc.render as api_render
import std.env.*
import std.fs.*
import std.unittest.*
import std.unittest.testmacro.*

@Test
class ReadingNavigationTest {
    @TestCase
    func importedContractsSeparateImplementorsSubtypesAndGenericExtensions(): Unit {
        let root = Directory.createTemp(getTempDirectory())
        try {
            Directory.create(root.join("src"))
            Directory.create(root.join("contracts/src"), recursive: true)
            File.writeTo(root.join("cjpm.toml"), """
                [package]
                name = "clients"
                version = "0.1.0"
                output-type = "static"
                [dependencies]
                contracts = { path = "contracts" }
                """.toArray())
            File.writeTo(root.join("contracts/cjpm.toml"), """
                [package]
                name = "contracts"
                version = "0.1.0"
                output-type = "static"
                """.toArray())
            File.writeTo(root.join("contracts/src/api.cj"), """
                package contracts
                public interface Readable { func read(): Int64 }
                public open class Base {}
                public class Box<T> {}
                """.toArray())
            File.writeTo(root.join("src/api.cj"), """
                package clients
                import contracts.Readable as Input
                import contracts.{Base, Box}
                public interface Buffered <: Input {}
                public class Stream <: Base & Input {
                    public func read(): Int64 { 1 }
                }
                public interface Counted { func count(): Int64 }
                extend<T> Box<T> <: Counted {
                    public func count(): Int64 { 2 }
                }
                """.toArray())
            let captured = DocumentationEngine().generate(GenerationRequest(root.toString(),
                lintProfile: "off", includePathDependencies: true, astPreflightExecutable: PUBLIC_TEST_AST_PREFLIGHT))
            let doc = api_render.decodeDocIr(api_render.encodeDocIr(captured))
            let contract = declarationNamed(doc, "Readable")
            let stream = declarationNamed(doc, "Stream")
            @Expect(stream.moduleId != contract.moduleId)
            @Assert(contract.symbolRelationships.size, 2)
            @Expect(contract.symbolRelationships[0].kind, "implementedBy")
            @Expect(contract.symbolRelationships[0].targetSymbolId, Some(stream.id))
            @Expect(contract.symbolRelationships[1].kind, "subType")
            @Expect(contract.symbolRelationships[1].targetSymbolId, Some(declarationNamed(doc, "Buffered").id))
            let base = declarationNamed(doc, "Base")
            @Assert(base.symbolRelationships.size, 1)
            @Expect(base.symbolRelationships[0].kind, "subType")
            @Expect(base.symbolRelationships[0].targetSymbolId, Some(stream.id))
            let box = declarationNamed(doc, "Box")
            let counted = declarationNamed(doc, "Counted")
            @Assert(box.symbolRelationships.size, 1)
            @Assert(counted.symbolRelationships.size, 1)
            @Expect(box.symbolRelationships[0].kind, "extendedBy")
            @Expect(counted.symbolRelationships[0].kind, "implementedBy")
            @Expect(counted.symbolRelationships[0].targetSymbolId, box.symbolRelationships[0].targetSymbolId)
            for (locale in ["en", "zh-CN"]) {
                let snapshot = api_render.DocumentationReadSnapshot(doc, locale: Some(locale))
                let artifacts = api_render.renderDocumentationFormatsWithOptions(doc, ["html", "markdown"],
                    locale: locale)
                let html = artifactContent(artifacts, "html/" + snapshot.symbolHtmlPath(box.id).getOrThrow())
                let title = if (locale == "en") { "Extensions" } else { "扩展" }
                let status = if (locale == "en") { "Module: clients · resolved" } else { "模块：clients · 已解析" }
                @Expect(html.contains("${title} · 1"))
                @Expect(html.contains("clients.Box&lt;T&gt;"))
                @Expect(html.contains(status))
                var found = false
                for (artifact in artifacts where artifact.path.startsWith("markdown/symbols/") &&
                    artifact.content.contains("# `contracts.Box`\n")) {
                    found = true
                    @Expect(artifact.content.contains("## ${title}\n"))
                    @Expect(artifact.content.contains("[`clients.Box<T>`]("))
                    @Expect(artifact.content.contains(status))
                }
                @Expect(found)
                let agent = snapshot.renderDeclarationMarkdown(counted.id, sections: ["relations"]).getOrThrow()
                @Expect(agent.contains("[`extend clients.Box<T>`]("))
                @Expect(agent.contains(status))
            }
        } finally {
            let _ = removeIfExists(root, recursive: true)
        }
    }

    @TestCase
    func bareUrlEndsBeforeChineseProseButExplicitUnicodeUrlsRemain(): Unit {
        let bare = api_render.renderStandaloneMarkdownHtml(parseStandaloneMarkdown(
            "打开 http://localhost:8000。然后阅读文档。"))
        @Expect(bare.contains("href=\"http://localhost:8000\""))
        @Expect(bare.contains("</a>。然后阅读文档。"))
        let explicit = api_render.renderStandaloneMarkdownHtml(parseStandaloneMarkdown(
            "[原文](https://example.test/路径，原样) <https://example.test/路径，原样>"))
        @Expect(explicit.contains("href=\"https://example.test/路径，原样\""))
        @Expect(!explicit.contains("href=\"https://example.test/路径\""))
    }

    @TestCase
    func guidePreviewLinkPreservesItsAddressAndFollowingProse(): Unit {
        let html = api_render.renderStandaloneMarkdownHtml(parseStandaloneMarkdown(
            "访问 [本地预览 / Local preview](http://127.0.0.1:8080)。修改注释或指南后，serve 会重新生成。"))
        @Expect(html.contains("href=\"http://127.0.0.1:8080\""))
        @Expect(html.contains("本地预览 / Local preview</a>。修改注释或指南后，serve 会重新生成。"))
        @Expect(!html.contains("8080](http"))
    }
}
