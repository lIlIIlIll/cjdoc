protected package cjdoc.render.html

import cjdoc.render.publication.indexSymbols
import cjdoc.render.reading.genericTypeDisplaySpelling
import cjdoc.render.routes.pageRootPrefix
import cjdoc.model.*
import std.collection.*
import std.unittest.*
import std.unittest.testmacro.*

private let EXTENSION_PAGE_TARGET_ID =
    "cjdoc:v2:cjdoc%3Amodule%3Av1%3Aextension-page::fixture::class:Entry#g1()"
private let EXTENSION_PAGE_STRING_EXTENSION_ID =
    "cjdoc:v2:cjdoc%3Amodule%3Av1%3Aextension-page::fixture::extend:Entry<String>#g0()"
private let EXTENSION_PAGE_INT64_EXTENSION_ID =
    "cjdoc:v2:cjdoc%3Amodule%3Av1%3Aextension-page::fixture::extend:Entry<Int64>#g0()"
private let EXTENSION_PAGE_BOOL_EXTENSION_ID =
    "cjdoc:v2:cjdoc%3Amodule%3Av1%3Aextension-page::fixture::extend:Entry<Bool>#g0()"
private let EXTENSION_PAGE_BYTE_LENGTH_ID =
    "cjdoc:v2:cjdoc%3Amodule%3Av1%3Aextension-page::fixture::Entry<String>::function:byteLength#g0()"
private let EXTENSION_PAGE_OTHER_ONLY_ID =
    "cjdoc:v2:cjdoc%3Amodule%3Av1%3Aextension-page::fixture::Entry<Int64>::function:otherOnly#g0()"
private let EXTENSION_PAGE_HIDDEN_ID =
    "cjdoc:v2:cjdoc%3Amodule%3Av1%3Aextension-page::fixture::Entry<Bool>::function:hidden#g0()"

private func extensionPageSource(line: Int64): SourceRange {
    SourceRange("src/entry.cj", SourcePosition(line, 1, line * 16),
        SourcePosition(line, 40, line * 16 + 39))
}

private func extensionPageFixture(): DocumentationSet {
    let moduleId = "cjdoc:module:v1:extension-page"
    let target = SymbolDoc(EXTENSION_PAGE_TARGET_ID, "class", "Entry", "fixture.Entry", "fixture",
        moduleId, "public", extensionPageSource(1), "public class Entry<T>",
        SemanticInfo("partial", "ast"), symbolRelationships: [
            SymbolRelationship("extendedBy", "Entry < String >", "resolved",
                targetSymbolId: Some(EXTENSION_PAGE_STRING_EXTENSION_ID))
        ])
    let text = SymbolDoc(EXTENSION_PAGE_STRING_EXTENSION_ID, "extend", "Entry < String >",
        "fixture.Entry < String >", "fixture", moduleId, "public",
        extensionPageSource(5), "extend Entry<String>", SemanticInfo("partial", "ast"),
        typeRelationships: [
            TypeRelationship("extensionTarget", TypeRef("source",
                "Entry < String >", SemanticType("partial")))
        ], symbolRelationships: [
            SymbolRelationship("extensionTarget", "Entry < String >", "resolved",
                targetSymbolId: Some(EXTENSION_PAGE_TARGET_ID))
        ])
    let other = SymbolDoc(EXTENSION_PAGE_INT64_EXTENSION_ID, "extend", "Entry < Int64 >",
        "fixture.Entry < Int64 >", "fixture", moduleId, "public",
        extensionPageSource(8), "extend Entry<Int64>", SemanticInfo("partial", "ast"),
        symbolRelationships: [
            SymbolRelationship("extensionTarget", "Entry < Int64 >", "resolved",
                targetSymbolId: Some(EXTENSION_PAGE_TARGET_ID))
        ])
    let empty = SymbolDoc(EXTENSION_PAGE_BOOL_EXTENSION_ID, "extend", "Entry < Bool >",
        "fixture.Entry < Bool >", "fixture", moduleId, "public",
        extensionPageSource(11), "extend Entry<Bool>", SemanticInfo("partial", "ast"))
    let byteLength = SymbolDoc(EXTENSION_PAGE_BYTE_LENGTH_ID, "function", "byteLength",
        "fixture.Entry < String >.byteLength", "fixture", moduleId,
        "public", extensionPageSource(6), "public func byteLength(): Int64",
        SemanticInfo("partial", "ast"), ownerId: Some(EXTENSION_PAGE_STRING_EXTENSION_ID),
        returnType: Some(TypeRef("primitive", "Int64", SemanticType("unavailable"))),
        documentation: Some(DocComment("raw", "", "", MarkdownNode("document"),
            tags: [DocTag("return", "", "UTF-8 byte count")])))
    let otherOnly = SymbolDoc(EXTENSION_PAGE_OTHER_ONLY_ID, "function", "otherOnly",
        "fixture.Entry < Int64 >.otherOnly", "fixture", moduleId,
        "public", extensionPageSource(9), "public func otherOnly(): Unit",
        SemanticInfo("partial", "ast"), ownerId: Some(EXTENSION_PAGE_INT64_EXTENSION_ID))
    let hidden = SymbolDoc(EXTENSION_PAGE_HIDDEN_ID, "function", "hidden",
        "fixture.Entry < Bool >.hidden", "fixture", moduleId,
        "private", extensionPageSource(12), "private func hidden(): Unit",
        SemanticInfo("partial", "ast"), ownerId: Some(EXTENSION_PAGE_BOOL_EXTENSION_ID))
    DocumentationSet(GeneratorInfo("cjdoc", "test"), "complete",
        ProjectInfo("extension-page"), ConfigurationSnapshot(audience: "external",
            lintProfile: "off"),
        modules: [ModuleDoc(moduleId, "extension-page", "root", "",
            packageNames: ["fixture"])],
        packages: [PackageDoc("fixture", moduleId,
            sourceFiles: ["src/entry.cj"],
            symbolIds: [EXTENSION_PAGE_TARGET_ID, EXTENSION_PAGE_STRING_EXTENSION_ID,
                EXTENSION_PAGE_INT64_EXTENSION_ID, EXTENSION_PAGE_BOOL_EXTENSION_ID,
                EXTENSION_PAGE_BYTE_LENGTH_ID, EXTENSION_PAGE_OTHER_ONLY_ID,
                EXTENSION_PAGE_HIDDEN_ID])],
        files: [FileDoc("src/entry.cj", moduleId, "fixture")],
        // The String and Int64 extensions are deliberately out of source order:
        // pages are selected by ID, so a reordered fixture must still reach the
        // same declarations.
        declarations: [target, other, text, empty, byteLength, otherOnly, hidden])
}

private func renderedExtensionPage(documentation: DocumentationSet, symbol: SymbolDoc,
    locale: String): String {
    let projection = RenderProjection(documentation, buildApiRoutes: true)
    renderSymbolPage(documentation, projection, indexSymbols(documentation), symbol,
        HashMap<String, String>(), HtmlTypeLinkIndex(documentation, projection), locale: locale)
}

@Test
class HtmlExtensionPageTest {
    @TestCase
    func extensionPageContainsExactlyItsVisibleMembersAndCompleteContracts(): Unit {
        let documentation = extensionPageFixture()
        let extension = htmlTestDeclaration(documentation, EXTENSION_PAGE_STRING_EXTENSION_ID)
        let target = htmlTestDeclaration(documentation, EXTENSION_PAGE_TARGET_ID)
        let member = htmlTestDeclaration(documentation, EXTENSION_PAGE_BYTE_LENGTH_ID)
        @Expect(member.ownerId.getOrThrow(), extension.id)
        let projection = RenderProjection(documentation, buildApiRoutes: true)
        // Every link is relative to the real depth of the page that carries it.
        let memberHref = pageRootPrefix(projection.symbolFileHref(extension.id)) +
            projection.symbolFileHref(member.id)
        let extensionCopy = pageRootPrefix(projection.symbolFileHref(extension.id)) +
            projection.symbolFileHref(extension.id)
        let targetHref = pageRootPrefix(projection.symbolFileHref(extension.id)) +
            projection.symbolFileHref(target.id)
        for (locale in ["en", "zh-CN"]) {
            let html = renderedExtensionPage(documentation, extension, locale)
            @Expect(html.contains("data-cjdoc-member-browser"), true)
            @Expect(html.split("data-member-name=\"byteLength\"").size, 2)
            @Expect(uncoloredCode(html).contains("public func byteLength(): Int64"), true)
            @Expect(html.contains("UTF-8 byte count"), true)
            @Expect(html.contains("data-member-name=\"otherOnly\""), false)
            @Expect(html.contains("data-member-name=\"hidden\""), false)
            @Expect(html.contains("data-member-name=\"value\""), false)
            @Expect(html.contains("href=\"" + memberHref + "\""), true)
            @Expect(html.contains("data-cjdoc-copy-link=\"" + extensionCopy + "\""), true)
            @Expect(html.contains("href=\"" + targetHref + "\""), true)
            @Expect(html.contains("Entry &lt; String &gt;"), false)
            @Expect(html.contains("Entry&lt;String&gt;"), true)
            @Expect(html.contains("cj-type-link cj-relations__target"), true)
        }
    }

    @TestCase
    func extensionPageAndMemberBreadcrumbsIdentifyTheExtension(): Unit {
        let documentation = extensionPageFixture()
        let projection = RenderProjection(documentation, buildApiRoutes: true)
        let index = indexSymbols(documentation)
        let links = HtmlTypeLinkIndex(documentation, projection)
        let extension = htmlTestDeclaration(documentation, EXTENSION_PAGE_STRING_EXTENSION_ID)
        let member = htmlTestDeclaration(documentation, EXTENSION_PAGE_BYTE_LENGTH_ID)
        // A stable signature page lives under the type; its breadcrumb still links
        // back to the declaring extension rather than a type-owned member group.
        @Expect(projection.symbolFileHref(extension.id), "fixture/Entry/extensions/index.html")
        @Expect(projection.symbolFileHref(member.id).startsWith("fixture/Entry/byteLength-case-4/signature-"), true)
        let ownerCrumb = "<li class=\"cj-breadcrumbs__item\"><a " +
            "href=\"../../../../fixture/Entry/extensions/index.html\"><code>"
        for (locale in ["en", "zh-CN"]) {
            let title = if (locale == "zh-CN") {
                "扩展 Entry&lt;String&gt;"
            } else { "Extension Entry&lt;String&gt;" }
            let extHtml = renderSymbolPage(documentation, projection, index, extension,
                HashMap<String, String>(), links, locale: locale)
            let memberHtml = renderSymbolPage(documentation, projection, index, member,
                HashMap<String, String>(), links, locale: locale)
            @Expect(extHtml.contains("<h1 class=\"cj-page-header__title\""), true)
            @Expect(extHtml.contains("<code>" + title + "</code></h1>"), true)
            @Expect(extHtml.contains("<li class=\"cj-breadcrumbs__item\" aria-current=\"page\">" +
                "<code>" + title + "</code>"), true)
            @Expect(memberHtml.contains(ownerCrumb + title + "</code></a></li>"), true)
        }
    }

    @TestCase
    func emptyExtensionAndHiddenMemberDoNotLeak(): Unit {
        let documentation = extensionPageFixture()
        let empty = htmlTestDeclaration(documentation, EXTENSION_PAGE_BOOL_EXTENSION_ID)
        let html = renderedExtensionPage(documentation, empty, "en")
        @Expect(html.contains("data-member-name=\"hidden\""), false)
        @Expect(html.contains("No visible members"), true)
        @Expect(html.contains("data-cjdoc-member-browser"), false)
    }

    @TestCase
    func genericDisplayIsOnlyPresentationAndPreservesConstraints(): Unit {
        let documentation = extensionPageFixture()
        let original = htmlTestDeclaration(documentation, EXTENSION_PAGE_STRING_EXTENSION_ID)
        @Expect(original.name, "Entry < String >")
        @Expect(original.headerSpelling, "extend Entry<String>")
        @Expect(genericTypeDisplaySpelling("Entry < Map < String, Array < Int64 > > >"),
            "Entry<Map<String, Array<Int64>>>")
        @Expect(genericTypeDisplaySpelling("Entry < T > where T <: Comparable<T>"),
            "Entry < T > where T <: Comparable<T>")
        // Author text reaches HTML only through the writer's escaping.
        let writer = HtmlWriter()
        writer.text("<script>")
        @Expect(writer.toString(), "&lt;script&gt;")
    }
}
