package cjdoc.render

import cjdoc.render.foundation.RenderArtifact
import cjdoc.render.publication.projectDocumentationLanguage
import cjdoc.render.routes.pageRootPrefix
import cjdoc.render.codec.{decodeDocIr, encodeDocIr}
import cjdoc.model.*
import std.unittest.*
import std.unittest.testmacro.*

private let SUBJECT_REFERENCE_MODULE = "cjdoc:module:v1:subject-reference"
private let SUBJECT_REFERENCE_ID = "cjdoc:v2:cjdoc%3Amodule%3Av1%3Asubject-reference::fixture::function:api#g0()"
private let SUBJECT_REFERENCE_FIELD = SUBJECT_REFERENCE_ID + ":doc:see:" + SUBJECT_REFERENCE_ID
// Public anchor of the frozen subject-only reference, not a hash computed by
// the implementation under test.
private let SUBJECT_REFERENCE_ANCHOR =
    "doc-field-cf4638b416bb977a37c0db9f00865f7cd3fc680a95e0a318f04ed128e4badbbd"

private func subjectReferenceDocumentation(language: ?String, defaultLanguage: ?String,
    localized!: Bool = true): DocumentationSet {
    let tree = MarkdownNode("document")
    let text = DocumentationText(SUBJECT_REFERENCE_FIELD, "see", "fixture.api", language,
        "", tree, state: "empty", referenceState: "resolved", targetSymbolId: Some(SUBJECT_REFERENCE_ID))
    let comment = DocComment("@see fixture.api", "", "", tree,
        defaultLanguage: defaultLanguage, localizedTexts: if (localized) { [text] } else { [] },
        tags: if (localized) { [] } else { [DocTag("see", "fixture.api", "", referenceState: "resolved",
            targetSymbolId: Some(SUBJECT_REFERENCE_ID))] })
    let source = SourceRange("src/api.cj", SourcePosition(1, 1, 0), SourcePosition(1, 24, 23))
    let symbol = SymbolDoc(SUBJECT_REFERENCE_ID, "function", "api", "fixture.api", "fixture",
        SUBJECT_REFERENCE_MODULE, "public", source, "public func api(): Unit", SemanticInfo("partial", "ast"),
        documentation: Some(comment))
    let documentation = DocumentationSet(GeneratorInfo("cjdoc", "test"), "complete", ProjectInfo("subject-reference"),
        ConfigurationSnapshot(lintProfile: "off"), providers: [ProviderInfo("ast", "builtin",
            SUBJECT_REFERENCE_MODULE, "partial", SemanticCapabilities(false, false, false, false, false))],
        modules: [ModuleDoc(SUBJECT_REFERENCE_MODULE, "subject-reference", "root", "", packageNames: ["fixture"])],
        packages: [PackageDoc("fixture", SUBJECT_REFERENCE_MODULE, sourceFiles: ["src/api.cj"], symbolIds: [SUBJECT_REFERENCE_ID])],
        files: [FileDoc("src/api.cj", SUBJECT_REFERENCE_MODULE, "fixture")], declarations: [symbol])
    decodeDocIr(encodeDocIr(documentation))
}

private func subjectReferenceHtmlPage(artifacts: Array<RenderArtifact>): RenderArtifact {
    for (artifact in artifacts where artifact.path.startsWith("html/") &&
        artifact.path.endsWith("/index.html") &&
        artifact.content.contains("cj-see-also__title\">See also</h2>")) { return artifact }
    throw IllegalArgumentException("missing subject-only HTML reference")
}

private func subjectReferenceMarkdown(artifacts: Array<RenderArtifact>): String {
    for (artifact in artifacts where artifact.path.startsWith("markdown/") &&
        artifact.content.contains("#### See also")) { return artifact.content }
    throw IllegalArgumentException("missing subject-only Markdown reference")
}

private func verifySubjectReferenceProvenance(documentation: DocumentationSet, state: String,
    provenance: String): Unit {
    let authorIr = encodeDocIr(documentation)
    let selected = projectDocumentationLanguage(documentation, "en")
    let selectedIr = encodeDocIr(selected)
    var selectedReference = false
    let subject = renderTestDeclaration(selected, SUBJECT_REFERENCE_ID)
    for (tag in subject.documentation.getOrThrow().tags where tag.name == "see") {
        @Expect(tag.description.isEmpty())
        @Expect(tag.translationState, state)
        @Expect(tag.referenceState, "resolved")
        @Expect(tag.targetSymbolId, Some(SUBJECT_REFERENCE_ID))
        selectedReference = true
    }
    @Expect(selectedReference)
    let site = renderDocumentationFormatsWithOptions(selected, ["html", "markdown"], locale: "en")
    for (values in [site, HtmlDocumentationRenderer().render(selected)]) {
        let page = subjectReferenceHtmlPage(values)
        let pagePath = page.path.removePrefix("html/")
        let row = page.content.split("cj-see-also__title\">See also</h2>", 2)[1].split("</ul>", 2)[0]
        @Expect(row.contains("href=\"" + pageRootPrefix(pagePath) + pagePath + "\""))
        @Expect(row.contains("<code>fixture.api</code>"))
        if (!state.isEmpty()) {
            @Expect(row.contains("data-translation-state=\"" + state + "\""))
            if (state == "unknown") {
                @Expect(row.contains("class=\"cj-content-language\" data-translation-state=\"unknown\" hidden></span>"))
                @Expect(!row.contains(provenance))
            } else {
                @Expect(row.contains(provenance))
            }
            @Expect(row.contains("id=\"" + SUBJECT_REFERENCE_ANCHOR + "\""))
        } else {
            @Expect(!row.contains("content-language"))
            @Expect(!row.contains("doc-field-"))
        }
    }
    for (values in [site, MarkdownDocumentationRenderer().render(selected)]) {
        let section = subjectReferenceMarkdown(values).split("#### See also", 2)[1]
        @Expect(section.contains("- `fixture.api`"))
        if (!state.isEmpty()) { @Expect(section.contains(provenance.replace("-", "\\-"))) }
        else { @Expect(!section.contains(" — ")) }
    }
    @Expect(encodeDocIr(selected), selectedIr)
    @Expect(encodeDocIr(documentation), authorIr)
}

@Test
class SubjectOnlyReferenceProvenanceTest {
    @TestCase
    func subjectOnlyDefaultReferenceKeepsFallbackProvenanceAndResolvedLink(): Unit {
        verifySubjectReferenceProvenance(subjectReferenceDocumentation(Some("zh-CN"), Some("zh-CN")),
            "empty-fallback", "Empty translation; original text: zh-CN")
    }

    @TestCase
    func subjectOnlyExactAndUnknownReferencesKeepTheirOwnProvenance(): Unit {
        verifySubjectReferenceProvenance(subjectReferenceDocumentation(Some("en"), Some("zh-CN")),
            "empty", "Translation is empty")
        verifySubjectReferenceProvenance(subjectReferenceDocumentation(None, None), "unknown", "unknown language")
    }

    @TestCase
    func unlocalizedSubjectOnlyReferenceKeepsExistingOutputWithoutInventedProvenance(): Unit {
        verifySubjectReferenceProvenance(subjectReferenceDocumentation(None, None, localized: false), "", "")
    }
}
