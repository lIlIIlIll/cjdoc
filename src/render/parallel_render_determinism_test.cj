package cjdoc.render

import cjdoc.model.*
import std.collection.*
import std.unittest.*
import std.unittest.testmacro.*

private func parallelRenderFixture(): DocumentationSet {
    let moduleId = "cjdoc:module:v1:parallel-fixture"
    let idPrefix = "cjdoc:v2:cjdoc%3Amodule%3Av1%3Aparallel-fixture::"
    let sourceA = SourceRange("src/a.cj", SourcePosition(1, 1, 0), SourcePosition(1, 20, 19))
    let sourceB = SourceRange("src/b.cj", SourcePosition(1, 1, 0), SourcePosition(1, 20, 19))
    let declarations = ArrayList<SymbolDoc>()
    let pkgASymbols = ArrayList<String>()
    let pkgBSymbols = ArrayList<String>()

    for (pkgIndex in 0..2) {
        let pkgName = if (pkgIndex == 0) { "demo.alpha" } else { "demo.beta" }
        let file = if (pkgIndex == 0) { sourceA } else { sourceB }
        let targetList = if (pkgIndex == 0) { pkgASymbols } else { pkgBSymbols }
        for (classIndex in 0..6) {
            let className = "Box${classIndex}"
            let classId = "${idPrefix}${pkgName}.${className}"
            targetList.add(classId)
            let doc = DocComment("Summary for ${className}.", "Summary for ${className}.", "",
                MarkdownNode("document", children: [
                    MarkdownNode("paragraph", children: [MarkdownNode("text", literal: "Summary for ${className}.")])
                ]))
            declarations.add(SymbolDoc(classId, "class", className, "${pkgName}.${className}",
                pkgName, moduleId, "public", file,
                "public class ${className}", SemanticInfo("resolved", "source-ast"),
                documentation: Some(doc)))
            for (memberIndex in 0..5) {
                let fnName = if (memberIndex < 2) { "overload" } else { "method${memberIndex}" }
                let memberId = "${idPrefix}${pkgName}.${className}.${fnName}#${memberIndex}"
                targetList.add(memberId)
                let paramType = TypeRef("named", if (memberIndex == 0) { "Int64" } else { "String" },
                    SemanticType("unavailable"))
                declarations.add(SymbolDoc(memberId, "func", fnName, "${pkgName}.${className}.${fnName}",
                    pkgName, moduleId, "public", file,
                    "public func ${fnName}(value: ${paramType.spelling}): Unit",
                    SemanticInfo("resolved", "source-ast"),
                    ownerId: Some(classId),
                    parameters: [ParameterDoc("value", paramType)],
                    returnType: Some(TypeRef("named", "Unit", SemanticType("unavailable"))),
                    documentation: Some(doc)))
            }
        }
    }

    DocumentationSet(GeneratorInfo("cjdoc", "test"), "complete",
        ProjectInfo("parallel-fixture"),
        ConfigurationSnapshot(audience: "external", lintProfile: "off"),
        providers: [ProviderInfo("source-ast", "1.0", moduleId, "resolved",
            SemanticCapabilities(true, false, false, false, false))],
        modules: [ModuleDoc(moduleId, "parallel-fixture", "root", "",
            packageNames: ["demo.alpha", "demo.beta"])],
        packages: [
            PackageDoc("demo.alpha", moduleId, sourceFiles: ["src/a.cj"], symbolIds: pkgASymbols.toArray()),
            PackageDoc("demo.beta", moduleId, sourceFiles: ["src/b.cj"], symbolIds: pkgBSymbols.toArray())
        ],
        files: [
            FileDoc("src/a.cj", moduleId, "demo.alpha"),
            FileDoc("src/b.cj", moduleId, "demo.beta")
        ],
        declarations: declarations.toArray(),
        languageOptions: Some(DocumentationLanguageOptions("en", languages: ["en", "zh-CN"])))
}

private func assertArtifactsByteIdentical(baseline: Array<RenderArtifact>,
    candidate: Array<RenderArtifact>): Unit {
    @Assert(candidate.size == baseline.size)
    for (index in 0..baseline.size) {
        @Expect(candidate[index].path, baseline[index].path)
        @Expect(candidate[index].mediaType, baseline[index].mediaType)
        @Expect(candidate[index].content, baseline[index].content)
    }
}

@Test
class ParallelRenderDeterminismTest {
    @TestCase
    func htmlAndMarkdownRenderingAreByteIdenticalAcrossJobCounts(): Unit {
        let documentation = parallelRenderFixture()
        let serialHtml = renderDocumentationFormatsWithOptions(documentation, ["html"],
            locale: "en", jobs: 1)
        @Assert(serialHtml.size > 40)
        for (jobs in [2, 4, 8]) {
            let parallelHtml = renderDocumentationFormatsWithOptions(documentation, ["html"],
                locale: "en", jobs: jobs)
            assertArtifactsByteIdentical(serialHtml, parallelHtml)
        }

        let serialMarkdown = renderDocumentationFormatsWithOptions(documentation, ["markdown"],
            locale: "en", jobs: 1)
        @Assert(serialMarkdown.size > 10)
        for (jobs in [2, 4, 8]) {
            let parallelMarkdown = renderDocumentationFormatsWithOptions(documentation, ["markdown"],
                locale: "en", jobs: jobs)
            assertArtifactsByteIdentical(serialMarkdown, parallelMarkdown)
        }
    }

    @TestCase
    func allLanguagesHtmlRenderingIsByteIdenticalAcrossJobCounts(): Unit {
        let documentation = parallelRenderFixture()
        let serialAll = renderDocumentationFormatsWithOptions(documentation, ["html"],
            allLanguages: true, jobs: 1)
        @Assert(serialAll.size > 80)
        let parallelAll = renderDocumentationFormatsWithOptions(documentation, ["html"],
            allLanguages: true, jobs: 4)
        assertArtifactsByteIdentical(serialAll, parallelAll)
    }
}
