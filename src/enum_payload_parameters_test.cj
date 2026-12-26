package cjdoc

import cjdoc.model as api_model
import cjdoc.render as api_render
import std.collection.*
import std.env.*
import std.fs.*
import std.unittest.*
import std.unittest.testmacro.*
import oros.json.*

// A positional enum payload has no source identifier. Doc IR therefore stores a
// synthetic `_<index>` placeholder, but every reading surface must publish
// `#<index>` and an author `@param #0` must select the same payload without
// inventing an identifier that source never declared.
private let ENUM_PAYLOAD_SOURCE = """
package enum_payload_fixture

/** A shape with zero, one and two payload parameters. */
public enum Shape<T> {
    /** No payload. */
    | Origin
    /** One payload. */
    | Circle(T)
    /**
     * Two payloads.
     * @param #0 width of the rectangle
     * @param #1 height of the rectangle
     */
    | Rect(Float64, Float64)
}

/** A leading-underscore parameter name is an author name, not a position. */
public func named(_0: Int64): Int64 { _0 }
"""

private func enumPayloadProject(source!: String = ENUM_PAYLOAD_SOURCE): Path {
    let root = Directory.createTemp(getTempDirectory())
    Directory.create(root.join("src"))
    File.writeTo(root.join("cjpm.toml"),
        "[package]\nname = \"enum_payload_fixture\"\nversion = \"0.1.0\"\noutput-type = \"static\"\n".toArray())
    File.writeTo(root.join("src/api.cj"), source.toArray())
    root
}

// Localized payload prose addresses the ordinal (`#0`), while the signature
// keeps the collector's `_<index>` placeholder. The projection must join the
// two without letting the ordinal rule reach a named parameter.
private let ENUM_PAYLOAD_LOCALIZED_SOURCE = """
package enum_payload_localized_fixture

/** 本地化形状。 */
public enum Shape {
    /** 无载荷。 */
    | Origin
    /**
     * 矩形。
     * @param #0 宽
     * @param #1 高
     * @param[lang=en] #0 width in English
     * @param[lang=en] _1 height in English
     */
    | Rect(Float64, Float64)
}

/**
 * 作者命名参数。
 * @param _0 作者写下的名字
 * @param[lang=en] _0 the author name
 */
public func named(_0: Int64): Int64 { _0 }

/**
 * 有害选择器。
 * @param[lang=en] #0 this selector names no parameter
 */
public func misplaced(value: Int64): Int64 { value }

/**
 * 普通函数的位置选择器无效。
 * @param #0 不应绑定
 * @param[lang=en] #0 not an author name
 */
public func misplacedOrdinal(_0: Int64): Int64 { _0 }
"""

private func enumPayloadLocalizedProject(): Path {
    let root = Directory.createTemp(getTempDirectory())
    Directory.create(root.join("src"))
    File.writeTo(root.join("cjpm.toml"),
        "[package]\nname = \"enum_payload_localized_fixture\"\nversion = \"0.1.0\"\noutput-type = \"static\"\n".toArray())
    File.writeTo(root.join("cjdoc.toml"),
        "[i18n]\ndefault-language = \"zh-CN\"\nlanguages = [\"zh-CN\", \"en\"]\n".toArray())
    File.writeTo(root.join("src/api.cj"), ENUM_PAYLOAD_LOCALIZED_SOURCE.toArray())
    root
}

private func enumPayloadGenerate(root: Path, lintProfile: String): api_model.DocumentationSet {
    DocumentationEngine().generate(GenerationRequest(root.toString(), lintProfile: lintProfile,
        astPreflightExecutable: PUBLIC_TEST_AST_PREFLIGHT))
}

private func enumCaseDeclaration(documentation: api_model.DocumentationSet,
    name: String): api_model.SymbolDoc {
    for (declaration in documentation.declarations) {
        if (declaration.kind == "enumCase" && declaration.name == name) { return declaration }
    }
    throw IllegalArgumentException("missing enum case " + name)
}

private func enumPayloadHtml(documentation: api_model.DocumentationSet,
    locale!: String = "en"): HashMap<String, String> {
    let pages = HashMap<String, String>()
    for (artifact in api_render.renderDocumentationFormatsWithOptions(documentation, ["html"],
        locale: locale)) {
        if (artifact.path.endsWith("/search-index.json")) { pages["search-index"] = artifact.content }
        for (name in ["Origin", "Circle", "Rect"]) {
            if (artifact.path.endsWith("/${name}/index.html")) { pages[name] = artifact.content }
        }
    }
    pages
}

private func enumPayloadMarkdown(documentation: api_model.DocumentationSet,
    member: api_model.SymbolDoc, locale!: String = "en"): String {
    let heading = "### `${member.qualifiedName}`\n"
    for (artifact in api_render.renderDocumentationFormatsWithOptions(documentation, ["markdown"],
        locale: locale)) {
        if (artifact.content.contains(heading)) { return artifact.content }
    }
    throw IllegalArgumentException("missing enum Markdown page for " + member.qualifiedName)
}

private func enumPayloadMarkdownMember(page: String, member: api_model.SymbolDoc): String {
    page.split("### `${member.qualifiedName}`\n")[1].split("\n### `")[0]
}

private func queryEnumCaseParameters(documentation: api_model.DocumentationSet,
    symbolId: String, language!: String = ""): JsonArray {
    let session = DocumentationQuerySession(documentation)
    let languageField = if (language.isEmpty()) { "" } else {
        ",\"language\":${JsonNode.string(language).toJson()}"
    }
    let request = "{\"operation\":\"get_symbol\",\"symbolId\":${JsonNode.string(symbolId).toJson()}," +
        "\"sections\":[\"parameters\"]${languageField}}"
    let response = JsonNode.parse(session.execute(request)).asObject()
    @Expect(response.get("status").getOrThrow().asString(), "ok")
    let item = response.get("result").getOrThrow().asObject().get("items")
        .getOrThrow().asArray()[0].asObject()
    let sections = item.get("sections").getOrThrow().asArray()
    for (index in 0..sections.size()) {
        let section = sections[index].asObject()
        if (section.get("name").getOrThrow().asString() == "parameters") {
            return section.get("value").getOrThrow().asObject()
                .get("parameters").getOrThrow().asArray()
        }
    }
    throw IllegalArgumentException("missing parameters section")
}

private func expectLocalizedPayloadReading(documentation: api_model.DocumentationSet,
    symbolId: String, language: String, descriptions: Array<String>): Unit {
    let snapshot = api_render.DocumentationReadSnapshot(documentation, locale: Some(language))
    let lines = snapshot.renderDeclarationMarkdown(symbolId).getOrThrow().split("\n")
    let parameters = queryEnumCaseParameters(documentation, symbolId, language: language)
    @Assert(parameters.size(), descriptions.size)
    for (index in 0..descriptions.size) {
        let label = "#${index}"
        let param = parameters[index].asObject()
        @Expect(param.get("name").getOrThrow().asString(), label)
        @Expect(param.get("documentation").getOrThrow().asString(), descriptions[index])
        var matches = 0
        var inItem = false
        var hasDescription = false
        for (line in lines) {
            if (line.startsWith("- `${label}`: ")) {
                matches++
                inItem = true
                if (line.endsWith(" — ${descriptions[index]}")) { hasDescription = true }
            } else if (inItem && !line.isEmpty()) {
                // Localized prose can follow a language label on an indented line.
                inItem = line.startsWith("    ")
                if (inItem && line.trimAscii() == descriptions[index]) { hasDescription = true }
            }
        }
        @Expect(matches, 1)
        @Expect(hasDescription, true)
    }
}

@Test
class EnumPayloadParameterTest {
    @TestCase
    func payloadCountsProjectPositionallyInHtmlMarkdownAndQuery(): Unit {
        let root = enumPayloadProject()
        try {
            let documentation = enumPayloadGenerate(root, "off")
            let origin = enumCaseDeclaration(documentation, "Origin")
            let circle = enumCaseDeclaration(documentation, "Circle")
            let rect = enumCaseDeclaration(documentation, "Rect")
            @Expect(origin.parameters.size, 0)
            @Expect(circle.parameters.size, 1)
            @Expect(rect.parameters.size, 2)
            // The wire keeps the captured placeholder; only reading surfaces rename.
            @Expect(rect.parameters[0].name, "_0")

            let pages = enumPayloadHtml(documentation)
            @Expect(!pages["Origin"].contains("cj-params__name"))
            @Expect(pages["Circle"].contains("cj-params__name\">#0<"))
            @Expect(!pages["Circle"].contains("cj-params__name\">#1<"))
            let html = pages["Rect"]
            @Expect(html.contains("cj-params__name\">#0<"))
            @Expect(html.contains("cj-params__name\">#1<"))
            @Expect(!html.contains("cj-params__name\">_0<"))
            @Expect(html.contains("width of the rectangle"))
            @Expect(html.contains("height of the rectangle"))

            let snapshot = api_render.DocumentationReadSnapshot(documentation, locale: Some("en"))
            let originText = snapshot.renderDeclarationMarkdown(origin.id).getOrThrow()
            let circleText = snapshot.renderDeclarationMarkdown(circle.id).getOrThrow()
            @Expect(!originText.contains("- `#0`: "))
            @Expect(circleText.contains("- `#0`: "))
            @Expect(!circleText.contains("- `#1`: "))
            let markdown = snapshot.renderDeclarationMarkdown(rect.id).getOrThrow()
            @Expect(markdown.contains("- `#0`: "))
            @Expect(markdown.contains("- `#1`: "))
            @Expect(!markdown.contains("- `_0`: "))
            @Expect(markdown.contains("width of the rectangle"))
            @Expect(markdown.contains("height of the rectangle"))

            let site = enumPayloadMarkdown(documentation, circle)
            let originSite = enumPayloadMarkdownMember(site, origin)
            let circleSite = enumPayloadMarkdownMember(site, circle)
            let rectSite = enumPayloadMarkdownMember(site, rect)
            @Expect(!originSite.contains("- Parameter `#"))
            @Expect(circleSite.contains("- Parameter `#0`: `T`"))
            @Expect(!circleSite.contains("- Parameter `#1`"))
            @Expect(rectSite.contains("- Parameter `#0`: [`Float64`]("))
            @Expect(rectSite.contains("- Parameter `#1`: [`Float64`]("))
            @Expect(!rectSite.contains("- Parameter `_0`"))
            @Expect(rectSite.contains("width of the rectangle"))
            @Expect(rectSite.contains("height of the rectangle"))

            let queryParameters = queryEnumCaseParameters(documentation, rect.id)
            @Expect(queryParameters.size(), 2)
            @Expect(queryParameters[0].asObject().get("name").getOrThrow().asString(), "#0")
            @Expect(queryParameters[1].asObject().get("name").getOrThrow().asString(), "#1")
            @Expect(queryParameters[0].asObject().get("documentation").getOrThrow().asString(),
                "width of the rectangle")
            @Expect(queryParameters[1].asObject().get("documentation").getOrThrow().asString(),
                "height of the rectangle")
            @Expect(queryEnumCaseParameters(documentation, origin.id).size(), 0)
            let circleParameters = queryEnumCaseParameters(documentation, circle.id)
            @Expect(circleParameters.size(), 1)
            @Expect(circleParameters[0].asObject().get("name").getOrThrow().asString(), "#0")
            @Expect(circleParameters[0].asObject().get("documentation").getOrThrow().isNull, true)
        } finally { let _ = removeIfExists(root, recursive: true) }
    }

    @TestCase
    func positionalParamBindsWithoutUnknownSubjectDiagnostic(): Unit {
        let root = enumPayloadProject()
        try {
            let documentation = enumPayloadGenerate(root, "strict")
            // No positional selector may be reported as an unknown parameter or
            // a missing documentation field.
            let findings = ArrayList<String>()
            for (diagnostic in documentation.diagnostics) {
                let positionalDiagnostic = ["CJDOC1001", "CJDOC1004", "CJDOC3001", "CJDOC3004",
                    "CJDOC3109"].contains(diagnostic.code)
                if (positionalDiagnostic) { findings.add("${diagnostic.code}: ${diagnostic.message}") }
            }
            @Expect(findings.size, 0)
            let rect = enumCaseDeclaration(documentation, "Rect")
            @Expect(rect.parameters[0].documentation, Some("width of the rectangle"))
            @Expect(rect.parameters[1].documentation, Some("height of the rectangle"))
        } finally { let _ = removeIfExists(root, recursive: true) }
    }

    @TestCase
    func duplicatePositionAliasesKeepTheFirstDescriptionInEveryReadingSurface(): Unit {
        for ((first, second, description) in [("#0", "_0", "first width"),
            ("_0", "#0", "first width"), ("#0", "_0", "")]) {
            let primary = if (description.isEmpty()) { "@param ${first}" } else { "@param ${first} ${description}" }
            let source = ENUM_PAYLOAD_SOURCE.replace("@param #0 width of the rectangle",
                "${primary}\n     * @param ${second} conflicting width")
            let root = enumPayloadProject(source: source)
            try {
                let documentation = enumPayloadGenerate(root, "standard")
                let rect = enumCaseDeclaration(documentation, "Rect")
                var duplicates = 0
                for (diagnostic in documentation.diagnostics where diagnostic.code == "CJDOC3002") {
                    @Expect(diagnostic.message, "duplicate @param '#0'")
                    duplicates++
                }
                @Expect(duplicates, 1)
                @Expect(rect.parameters[0].documentation, Some(description))
                let unlinted = enumPayloadGenerate(root, "off")
                let unlintedRect = enumCaseDeclaration(unlinted, "Rect")
                let ordinal = queryEnumCaseParameters(unlinted, unlintedRect.id)[0].asObject()
                @Expect(ordinal.get("documentation").getOrThrow().asString(), description)
                let html = enumPayloadHtml(documentation)["Rect"]
                @Expect(!html.contains("conflicting width"))
                let site = enumPayloadMarkdownMember(enumPayloadMarkdown(unlinted, unlintedRect), unlintedRect)
                @Expect(site.split("- `#0` — ").size, 2)
                @Expect(!site.contains("conflicting width"))
                @Expect(site.contains("- `#1` — height of the rectangle"))
                if (!description.isEmpty()) {
                    @Expect(html.contains(description))
                    @Expect(site.contains("- `#0` — ${description}"))
                    expectLocalizedPayloadReading(documentation, rect.id, "en",
                        [description, "height of the rectangle"])
                }
            } finally { let _ = removeIfExists(root, recursive: true) }
        }
    }

    @TestCase
    func localizedPayloadDescriptionSelectsAnOrdinalTag(): Unit {
        let root = enumPayloadLocalizedProject()
        try {
            let documentation = enumPayloadGenerate(root, "off")
            let rect = enumCaseDeclaration(documentation, "Rect")
            // The wire is unchanged: the payload still stores its placeholder.
            @Expect(rect.parameters[0].name, "_0")
            @Expect(rect.parameters[1].name, "_1")

            let english = api_render.projectDocumentationLanguage(documentation, "en")
            let englishRect = enumCaseDeclaration(english, "Rect")
            // Requested `_1` must win over the author's `#1` in the fallback language.
            @Expect(englishRect.parameters[0].documentation, Some("width in English"))
            @Expect(englishRect.parameters[1].documentation, Some("height in English"))

            let chinese = api_render.projectDocumentationLanguage(documentation, "zh-CN")
            let chineseRect = enumCaseDeclaration(chinese, "Rect")
            @Expect(chineseRect.parameters[0].documentation, Some("宽"))
            @Expect(chineseRect.parameters[1].documentation, Some("高"))

            // The reading surfaces built from the projection carry the prose.
            let romanPages = enumPayloadHtml(documentation)
            @Expect(romanPages["Rect"].contains("width in English"))
            @Expect(romanPages["Rect"].contains("height in English"))
            let searchIndex = romanPages["search-index"]
            @Expect(searchIndex.contains("#0 width in English"))
            @Expect(searchIndex.contains("#1 height in English"))
            @Expect(!searchIndex.contains("_0 width in English"))
            @Expect(!searchIndex.contains("_1 height in English"))
            @Expect(searchIndex.contains("_0 the author name"))
            let localizedPages = enumPayloadHtml(documentation, locale: "zh-CN")
            @Expect(localizedPages["Rect"].contains("宽"))
            @Expect(localizedPages["Rect"].contains("高"))
            @Expect(!localizedPages["Rect"].contains("width in English"))
            expectLocalizedPayloadReading(documentation, rect.id, "en", ["width in English", "height in English"])
            expectLocalizedPayloadReading(documentation, rect.id, "zh-CN", ["宽", "高"])
            let englishSite = enumPayloadMarkdownMember(enumPayloadMarkdown(documentation, rect), rect)
            let chineseSite = enumPayloadMarkdownMember(
                enumPayloadMarkdown(documentation, rect, locale: "zh-CN"), rect)
            @Expect(englishSite.contains("- Parameter `#1`: "))
            @Expect(englishSite.split("- `#1` — ")[1].contains("height in English"))
            @Expect(chineseSite.contains("- 参数 `#1`: "))
            @Expect(chineseSite.split("- `#1` — ")[1].contains("高"))
            @Expect(!chineseSite.contains("height in English"))

            // A named parameter keeps its own identity in both languages: the
            // ordinal rule is scoped to enum payloads, so `_0` on a function is
            // still an author name and never matches `#0`.
            for (language in ["en", "zh-CN"]) {
                let projected = api_render.projectDocumentationLanguage(documentation, language)
                let expected = if (language == "en") { "the author name" } else { "作者写下的名字" }
                var namedSeen = false
                for (declaration in projected.declarations where declaration.name == "named") {
                    namedSeen = true
                    @Expect(declaration.parameters[0].name, "_0")
                    @Expect(declaration.parameters[0].documentation, Some(expected))
                }
                @Expect(namedSeen, true)
                var rejected = false
                for (declaration in projected.declarations where declaration.name == "misplacedOrdinal") {
                    @Expect(declaration.parameters[0].name, "_0")
                    @Expect(declaration.parameters[0].documentation.isNone())
                    for (diagnostic in documentation.diagnostics where diagnostic.symbolId == Some(declaration.id)) {
                        if (diagnostic.code == "CJDOC3109" && diagnostic.message.contains("#0")) {
                            rejected = true
                        }
                    }
                }
                @Expect(rejected, true)
                // `#0` names no parameter of `misplaced`, so its prose is never
                // adopted as that function's parameter documentation.
                for (declaration in projected.declarations where declaration.name == "misplaced") {
                    @Expect(declaration.parameters[0].name, "value")
                    @Expect(declaration.parameters[0].documentation
                        .getOrDefault({ => "" }).contains("this selector"), false)
                }
            }
        } finally { let _ = removeIfExists(root, recursive: true) }
    }

    @TestCase
    func namedPlaceholderIsNotAPositionOutsideEnumPayloads(): Unit {
        // Model-level guard: `_0` is only a position on an enum case payload, so
        // a function that really is named `_0` keeps requiring its own subject.
        @Expect(api_model.parameterMatchesSubject("enumCase", "_0", "#0"))
        @Expect(api_model.parameterMatchesSubject("enumCase", "_1", "#1"))
        @Expect(api_model.parameterMatchesSubject("enumCase", "_0", "_0"))
        @Expect(!api_model.parameterMatchesSubject("function", "_0", "#0"))
        @Expect(api_model.parameterMatchesSubject("function", "_0", "_0"))
        @Expect(!api_model.parameterMatchesSubject("enumCase", "_0", "#1"))
        @Expect(!api_model.parameterMatchesSubject("enumCase", "_0", "#"))
        @Expect(!api_model.parameterMatchesSubject("enumCase", "_0", "#x"))
        @Expect(!api_model.parameterMatchesSubject("enumCase", "_0", "#00"))
        @Expect(api_model.positionalPayloadIndex("#9223372036854775808").isNone())
        @Expect(api_model.parameterDisplayName("enumCase", "_2"), "#2")
        @Expect(api_model.parameterDisplayName("function", "_2"), "_2")
        @Expect(api_model.parameterDisplayName("enumCase", "value"), "value")
    }
}
