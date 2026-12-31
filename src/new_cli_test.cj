package cjdoc

import cjdoc.cli.{parseNewCli, schemaTextForCli}
import cjdoc.output.{prepareOutputAndCacheDirectories, withOutputPublication}
import cjdoc.digest.Sha256Digest
import cjdoc.model as public_model
import cjdoc.render as api_render
import cjdoc.storage.{appendDocIrBundle, readDocIrBundle}
import cjdoc.schema_data.*
import std.env.*
import std.fs.*
import std.unittest.*
import std.unittest.testmacro.*
import yjson.*

private func createNewCliTestTempDirectory(): Path {
    Directory.createTemp(canonicalize(getTempDirectory()))
}

private func cliHighlightInputDocumentation(): public_model.DocumentationSet {
    let moduleId = "cjdoc:module:v1:cli-highlight-limit"
    let prefix = "preserved_marker\n"
    let spanCount: Int64 = 16384
    let codeText = prefix + String.fromUtf8(Array<Byte>(spanCount, repeat: b'+')) + "\n"
    let spans = Array<public_model.CodeSpan>(spanCount, { index =>
        public_model.CodeSpan(prefix.size + index, prefix.size + index + 1, "punctuation")
    })
    let highlight = public_model.CodeHighlight("cangjie",
        Sha256Digest.digestBytes(codeText.toArray()), codeText.size,
        "cjdoc-cangjie-lexer", "fixture-v1", "complete", None<String>, spans)
    let codeBlock = public_model.MarkdownNode("code_block",
        public_model.MarkdownNodeMetadata.forCodeBlock("fenced", Some("~"), 3, "cj", "cangjie", "",
            codeHighlight: Some(highlight)), literal: codeText)
    let markdown = public_model.MarkdownNode("document", children: [codeBlock])
    let comment = public_model.DocComment("Example", "Example", "", markdown)
    let header = "public func sample(): Unit"
    let source = public_model.SourceRange("src/api.cj", public_model.SourcePosition(1, 1, 0),
        public_model.SourcePosition(1, header.size + 1, header.size))
    let symbolId = "cjdoc:v2:cjdoc%3Amodule%3Av1%3Acli-highlight-limit::fixture::function:sample#g0()"
    let symbol = public_model.SymbolDoc(symbolId, "function", "sample", "fixture.sample",
        "fixture", moduleId, "public", source, header, public_model.SemanticInfo("partial", "ast"),
        documentation: Some(comment))
    public_model.DocumentationSet(public_model.GeneratorInfo("cjdoc", "test"), "partial",
        public_model.ProjectInfo("cli-highlight-limit"),
        public_model.ConfigurationSnapshot(lintProfile: "off"),
        providers: [public_model.ProviderInfo("ast", "builtin", moduleId, "partial",
            public_model.SemanticCapabilities(false, false, false, false, false))],
        modules: [public_model.ModuleDoc(moduleId, "cli-highlight-limit", "root", "",
            packageNames: ["fixture"])],
        packages: [public_model.PackageDoc("fixture", moduleId, sourceFiles: ["src/api.cj"],
            symbolIds: [symbolId])],
        files: [public_model.FileDoc("src/api.cj", moduleId, "fixture")],
        declarations: [symbol], apiCollectionState: Some("resolved"))
}

@Test
class NewCliRegressionTest {
    @TestCase
    func currentSchemaInventoryRejectsRemovedNames(): Unit {
        @ExpectThrows[IllegalArgumentException](schemaTextForCli("doc-ir-v15"))
        @ExpectThrows[IllegalArgumentException](schemaTextForCli("api-surface-v2"))
        @ExpectThrows[IllegalArgumentException](schemaTextForCli("doctest-results"))
    }

    @TestCase
    func checkRejectsRendererOnlyLocalizationOptions(): Unit {
        @Expect(runCli(["check", "--locale", "en"]), 2)
    }

    @TestCase
    func removedMarkdownLayoutOptionIsUnknownForEveryValue(): Unit {
        for (layout in ["site", "single"]) {
            for (args in [
                ["generate", "--markdown-layout", layout],
                ["render", "--input", "missing.json", "--markdown-layout", layout],
                ["check", "--markdown-layout", layout]
            ]) {
                try {
                    let _ = parseNewCli(args)
                    @Expect(false)
                } catch (error: IllegalArgumentException) {
                    @Expect(error.message, "unknown option '--markdown-layout'")
                }
                @Expect(runCli(args), 2)
            }
        }
    }
    @TestCase
    func nonDiffCommandsRejectApiDenyFlags(): Unit {
        @Expect(runCli(["check", "--deny-breaking-api"]), 2)
        @Expect(runCli(["generate", "--deny-potentially-breaking-api"]), 2)
        @Expect(runCli(["render", "--input", "missing.json", "--deny-breaking-api"]), 2)
    }

    @TestCase
    func docIrInputMustBeBundleDirectoryAndRejectRawJsonOrOverlap(): Unit {
        let parent = createNewCliTestTempDirectory()
        try {
            // Empty directory has no manifest.
            @Expect(runCli(["render", "--input", parent.toString(), "--stdout"]), 2)
            @Expect(runCli(["verify", "--input", parent.toString()]), 2)
            // Raw logical /23 and /22 JSON files are rejected by render/verify/export/query.
            let rawV23 = parent.join("logical-v23.json")
            File.writeTo(rawV23, api_render.encodeDocIr(cliSpoolInputDocumentation()).toArray())
            let rawV22 = parent.join("logical-v22.json")
            File.writeTo(rawV22, "{\"schemaVersion\":\"cjdoc.doc-ir/22\"}".toArray())
            for (raw in [rawV23, rawV22]) {
                @Expect(runCli(["render", "--input", raw.toString(), "--stdout"]), 2)
                @Expect(runCli(["verify", "--input", raw.toString()]), 2)
                @Expect(runCli(["export", "--input", raw.toString(), "--format", "json", "--stdout"]), 2)
                @Expect(runCli(["query", "--snapshot", raw.toString(), "--request", raw.toString()]), 2)
            }
            let input = cliSpoolWriteInput(parent.join("input-site"), cliSpoolInputDocumentation())
            @Expect(runCli(["verify", "--input", input.toString()]), 0)
            @Expect(runCli(["verify", "--help"]), 0)
            @Expect(runCli(["export", "--help"]), 0)
            // Source/output overlap must fail before creating output or lock state.
            let subOutput = input.join("nested-out")
            @Expect(runCli(["render", "--input", input.toString(), "--output", input.toString()]), 2)
            @Expect(runCli(["render", "--input", input.toString(), "--output", subOutput.toString()]), 2)
            @Expect(runCli(["render", "--input", input.toString(), "--output", parent.join("input-site").toString()]), 2)
            @Expect(!exists(subOutput))
        } finally { let _ = removeIfExists(parent, recursive: true) }
    }

    @TestCase
    func generateRejectsOutputCacheOverlapBeforeCreatingOutput(): Unit {
        let parent = createNewCliTestTempDirectory()
        let output = parent.join("site")
        try {
            @Expect(runCli(["generate", "--project", parent.toString(),
                "--output", output.toString(), "--cache-dir", output.join("cache").toString()]), 2)
            @Expect(!exists(output))
        } finally { let _ = removeIfExists(parent, recursive: true) }
    }

    @TestCase
    func renderWithSmallDocIrLimitStripsHighlightsButPreservesSourceText(): Unit {
        let parent = createNewCliTestTempDirectory()
        let bundleRoot = parent.join("bundle")
        let renderRoot = parent.join("rendered")
        try {
            let documentation = cliHighlightInputDocumentation()
            @Expect(api_render.encodeDocIr(documentation).size > 1024 * 1024, true)
            let input = cliSpoolWriteInput(bundleRoot, documentation)

            @Expect(runCli(["render", "--input", input.toString(),
                "--output", renderRoot.toString(), "--format", "html",
                "--max-doc-ir-mib", "1"]), 0)
            let agentDocsPath = renderRoot.join("html/agent/docs.json")
            @Expect(exists(agentDocsPath))
            let agentDocs = String.fromUtf8(File.readFrom(agentDocsPath))
            @Expect(agentDocs.contains("CJDOC3028"), true)
            @Expect(agentDocs.contains("preserved_marker"), true)
            @Expect(agentDocs.contains("\"codeHighlight\""), false)
            @Expect(agentDocs.contains("\"signatureHighlight\""), false)
            @Expect(agentDocs.size <= 1024 * 1024, true)
        } finally { let _ = removeIfExists(parent, recursive: true) }
    }

    @TestCase
    func htmlDocIrBudgetIsCheckedAfterLocaleSelection(): Unit {
        let parent = createNewCliTestTempDirectory()
        let output = parent.join("rendered")
        try {
            let documentation = cliLocalizedAdmonitionDocumentation()
            let maxDocIrBytes: Int64 = 1024 * 1024
            @Expect(api_render.encodeDocIr(documentation).size > maxDocIrBytes, true)
            for (locale in ["en", "zh-CN"]) {
                let localized = api_render.projectDocumentationLanguage(documentation, locale)
                @Expect(api_render.encodeDocIr(localized).size < maxDocIrBytes, true)
            }
            let input = cliSpoolWriteInput(parent.join("input-site"), documentation)
            @Expect(runCli(["render", "--input", input.toString(),
                "--output", output.toString(), "--format", "html", "--all-languages",
                "--max-doc-ir-mib", "1"]), 0)
            for (locale in ["en", "zh-CN"]) {
                let docsPath = output.join("html/${locale}/agent/docs.json")
                @Expect(exists(docsPath))
                let docs = String.fromUtf8(File.readFrom(docsPath))
                @Expect(docs.contains("CJDOC3028"), false)
                @Expect(docs.size <= maxDocIrBytes, true)
            }
        } finally { let _ = removeIfExists(parent, recursive: true) }
    }

    @TestCase
    func htmlFallbackDiagnosticDoesNotLeakAcrossLocales(): Unit {
        let documentation = cliLocalizedAdmonitionDocumentation(includeEnglishHighlights: true)
        let maxDocIrBytes: Int64 = 1024 * 1024
        let english = api_render.projectDocumentationLanguage(documentation, "en")
        let chinese = api_render.projectDocumentationLanguage(documentation, "zh-CN")
        @Expect(api_render.encodeDocIr(english).size > maxDocIrBytes, true)
        @Expect(api_render.encodeDocIr(chinese).size > maxDocIrBytes, true)

        let (rendered, artifacts) = renderArtifactsWithCommandFallback(
            documentation, ["html"], None<GenerationRequest>,
            locale: "en", allLanguages: true, maxDocIrBytes: maxDocIrBytes)
        var warningCount: Int64 = 0
        var englishDocs = ""
        var chineseDocs = ""
        for (diagnostic in rendered.diagnostics) {
            if (diagnostic.code == "CJDOC3028") { warningCount++ }
        }
        for (artifact in artifacts) {
            if (artifact.path == "html/en/agent/docs.json") { englishDocs = artifact.content }
            if (artifact.path == "html/zh-CN/agent/docs.json") { chineseDocs = artifact.content }
        }
        @Expect(warningCount, 2)
        @Expect(countOccurrences(englishDocs, "CJDOC3028"), 1)
        @Expect(countOccurrences(chineseDocs, "CJDOC3028"), 1)
        @Expect(englishDocs.contains("locale_code_marker"), true)
        @Expect(englishDocs.contains("\"codeHighlight\""), false)
        @Expect(chineseDocs.contains("\"codeHighlight\""), false)
        @Expect(englishDocs.size <= maxDocIrBytes, true)
        @Expect(chineseDocs.size <= maxDocIrBytes, true)
    }

    @TestCase
    func checkAndStdoutValidateCacheAgainstFutureOutputTransactionState(): Unit {
        let parent = createNewCliTestTempDirectory()
        let lockState = parent.join("target/.cjdoc-output-parent.lock")
        let transactionState = parent.join("target/.cjdoc-output-transaction.txn")
        try {
            Directory.create(parent.join("src"), recursive: true)
            File.writeTo(parent.join("cjpm.toml"), ("[package]\n" +
                "  cjc-version = \"1.1.0\"\n  name = \"cli_cache_isolation\"\n" +
                "  organization = \"\"\n  version = \"0.1.0\"\n" +
                "  output-type = \"static\"\n\n[dependencies]\n").toArray())
            File.writeTo(parent.join("src/api.cj"),
                "package cli_cache_isolation\npublic func answer(): Int64 { 42 }\n".toArray())

            @Expect(runCli(["check", "--project", parent.toString(),
                "--cache-dir", lockState.toString()]), 2)
            @Expect(runCli(["generate", "--project", parent.toString(), "--stdout",
                "--cache-dir", transactionState.toString()]), 2)
            @Expect(!exists(lockState))
            @Expect(!exists(transactionState))
        } finally { let _ = removeIfExists(parent, recursive: true) }
    }

    @TestCase
    func rendererLimitFallsBackOnlyForGeneratedDocumentationBeforeAnyWrite(): Unit {
        let documentation = public_model.DocumentationSet(
            public_model.GeneratorInfo("cjdoc", "test"), "complete",
            public_model.ProjectInfo("small"), public_model.ConfigurationSnapshot())
        let request = GenerationRequest("unused")
        let (fallback, artifacts) = renderArtifactsWithCommandFallback(documentation,
            ["json"], Some(request), injectResourceLimitForTest: true)
        @Expect(fallback.project.name, "resource-limited")
        @Expect(fallback.diagnostics.size, 1)
        @Expect(fallback.diagnostics[0].code, "CJDOC3027")
        @Expect(artifacts.size, 1)

        let parent = createNewCliTestTempDirectory()
        let output = parent.join("site")
        try {
            @ExpectThrows(renderArtifactsWithCommandFallback(documentation,
                ["json"], None<GenerationRequest>, injectResourceLimitForTest: true))
            @Expect(!exists(output))
        } finally { let _ = removeIfExists(parent, recursive: true) }
    }

    @TestCase
    func successAnnouncementRunsOnlyAfterStrictLockRelease(): Unit {
        let parent = createNewCliTestTempDirectory()
        let output = parent.join("site")
        let announced = [false]
        try {
            @ExpectThrows(withOutputPublication(output.toString(), false, { _ =>
                File.writeTo(parent.join(".cjdoc-output-parent.lock/owner.json"), "{}".toArray())
                0
            }, afterRelease: { => announced[0] = true }))
            @Expect(announced[0], false)
            @Expect(exists(parent.join(".cjdoc-output-parent.lock")))
        } finally { let _ = removeIfExists(parent, recursive: true) }
    }
}

private func countOccurrences(value: String, needle: String): Int64 {
    let haystack = value.toArray()
    let pattern = needle.toArray()
    var count: Int64 = 0
    var offset: Int64 = 0
    while (offset + pattern.size <= haystack.size) {
        var matched = true
        var index: Int64 = 0
        while (index < pattern.size) {
            if (haystack[offset + index] != pattern[index]) {
                matched = false
                break
            }
            index++
        }
        if (matched) {
            count++
            offset += pattern.size
        } else {
            offset++
        }
    }
    count
}

private func cliLocalizedAdmonitionDocumentation(includeEnglishHighlights!: Bool = false):
    public_model.DocumentationSet {
    let moduleId = "cjdoc:module:v1:cli-localized-budget"
    let symbolId = "cjdoc:v2:cjdoc%3Amodule%3Av1%3Acli-localized-budget::fixture::function:sample#g0()"
    let fieldId = symbolId + ":doc:note:author-resource-note"
    let enBody = "en-admonition-marker\n" +
        String.fromUtf8(Array<Byte>(150000, repeat: b'e'))
    let zhBody = "zh-admonition-marker\n" +
        String.fromUtf8(Array<Byte>(150000, repeat: b'z'))
    let enChildren: Array<public_model.MarkdownNode> = if (includeEnglishHighlights) {
        let spanCount: Int64 = 16384
        let codeText = "locale_code_marker\n" +
            String.fromUtf8(Array<Byte>(spanCount, repeat: b'+')) + "\n"
        let spans = Array<public_model.CodeSpan>(spanCount, { index =>
            public_model.CodeSpan("locale_code_marker\n".size + index,
                "locale_code_marker\n".size + index + 1, "punctuation")
        })
        let highlight = public_model.CodeHighlight("cangjie",
            Sha256Digest.digestBytes(codeText.toArray()), codeText.size,
            "cjdoc-cangjie-lexer", "fixture-v1", "complete", None<String>, spans)
        [
            public_model.MarkdownNode("paragraph", children: [
                public_model.MarkdownNode("text", literal: enBody)]),
            public_model.MarkdownNode("code_block",
                public_model.MarkdownNodeMetadata.forCodeBlock("fenced", Some("~"), 3,
                    "cj", "cangjie", "", codeHighlight: Some(highlight)),
                literal: codeText)
        ]
    } else {
        [public_model.MarkdownNode("paragraph", children: [
            public_model.MarkdownNode("text", literal: enBody)])]
    }
    let enMarkdown = public_model.MarkdownNode("document", children: [
        public_model.MarkdownNode("admonition",
            public_model.MarkdownNodeMetadata.forAdmonition("note"),
            children: enChildren)
    ])
    let zhMarkdown = public_model.MarkdownNode("document", children: [
        public_model.MarkdownNode("admonition",
            public_model.MarkdownNodeMetadata.forAdmonition("note"),
            children: [public_model.MarkdownNode("paragraph", children: [
                public_model.MarkdownNode("text", literal: zhBody)])])
    ])
    let enTag = public_model.DocTag("note", "", enBody, contentLanguage: Some("en"),
        translationState: "complete", fieldId: fieldId,
        descriptionMarkdown: Some(enMarkdown), entryId: Some("resource-note"))
    let zhTag = public_model.DocTag("note", "", zhBody, contentLanguage: Some("zh-CN"),
        translationState: "complete", fieldId: fieldId,
        descriptionMarkdown: Some(zhMarkdown), entryId: Some("resource-note"))
    let comment = public_model.DocComment("", "", "", public_model.MarkdownNode("document"),
        tags: [enTag, zhTag], localizedTexts: [
            public_model.DocumentationText(fieldId, "note", "", Some("en"), enBody, enMarkdown,
                entryId: Some("resource-note")),
            public_model.DocumentationText(fieldId, "note", "", Some("zh-CN"), zhBody, zhMarkdown,
                entryId: Some("resource-note"))
        ], localizationScope: "admonitions")
    let header = "public func sample(): Unit"
    let source = public_model.SourceRange("src/api.cj", public_model.SourcePosition(1, 1, 0),
        public_model.SourcePosition(1, header.size + 1, header.size))
    let symbol = public_model.SymbolDoc(symbolId, "function", "sample", "fixture.sample",
        "fixture", moduleId, "public", source, header, public_model.SemanticInfo("partial", "ast"),
        documentation: Some(comment))
    public_model.DocumentationSet(public_model.GeneratorInfo("cjdoc", "test"), "partial",
        public_model.ProjectInfo("cli-localized-budget"),
        public_model.ConfigurationSnapshot(lintProfile: "off"),
        providers: [public_model.ProviderInfo("ast", "builtin", moduleId, "partial",
            public_model.SemanticCapabilities(false, false, false, false, false))],
        modules: [public_model.ModuleDoc(moduleId, "cli-localized-budget", "root", "",
            packageNames: ["fixture"])],
        packages: [public_model.PackageDoc("fixture", moduleId, sourceFiles: ["src/api.cj"],
            symbolIds: [symbolId])],
        files: [public_model.FileDoc("src/api.cj", moduleId, "fixture")],
        declarations: [symbol], apiCollectionState: Some("resolved"),
        languageOptions: Some(public_model.DocumentationLanguageOptions("en",
            languages: ["en", "zh-CN"])))
}

private func cliSpoolInputDocumentation(
    diagnostics!: Array<public_model.Diagnostic> = []): public_model.DocumentationSet {
    public_model.DocumentationSet(public_model.GeneratorInfo("cjdoc", "test"), "partial",
        public_model.ProjectInfo("spool-cli"), public_model.ConfigurationSnapshot(lintProfile: "off"),
        diagnostics: diagnostics)
}

private func cliSpoolWriteInput(root: Path, documentation: public_model.DocumentationSet): Path {
    let _ = withOutputPublication(root.toString(), true, { publication =>
        appendDocIrBundle(publication.begin(), documentation)
        0
    })
    root.join("doc-ir")
}

@Test
class CliOutputSpoolTest {
    @TestCase
    func rejectedWriteOnFailureRebuildKeepsOldOwnedAndUnownedFiles(): Unit {
        let parent = createNewCliTestTempDirectory()
        let output = parent.join("site")
        let inputRoot = parent.join("input-site")
        try {
            let input = cliSpoolWriteInput(inputRoot, cliSpoolInputDocumentation())
            let options = parseNewCli(["render", "--input", input.toString(),
                "--format", "html", "--output", output.toString()])
            let (prepared, cache) = prepareOutputAndCacheDirectories(output.toString(), None<String>)
            // First serve-style rebuild publishes, the second is gated off by a
            // diagnostic error, exactly like serve's writeOnFailure=false.
            @Expect(runServeRebuild(options, prepared, cache, false), 0)
            let accepted = File.readFrom(output.join("html/index.html"))
            File.writeTo(output.join("CNAME"), "docs.example.test\n".toArray())
            let _ = cliSpoolWriteInput(inputRoot, cliSpoolInputDocumentation(
                diagnostics: [public_model.Diagnostic("error", "CJDOC4027", "Presentation failed")]))
            @Expect(runServeRebuild(options, prepared, cache, false), 1)
            @Expect(File.readFrom(output.join("html/index.html")), accepted)
            @Expect(File.readFrom(output.join("CNAME")), "docs.example.test\n".toArray())
            // The rejected spool and its lock state must not survive.
            @Expect(!exists(parent.join(".cjdoc-output-parent.lock")))
            @Expect(!exists(parent.join(".cjdoc-output-transaction.preparing")))
            @Expect(!exists(parent.join(".cjdoc-output-transaction.txn")))
        } finally { let _ = removeIfExists(parent, recursive: true) }
    }

    @TestCase
    func rendererResourceFallbackRestartsFromAnEmptySpool(): Unit {
        let parent = createNewCliTestTempDirectory()
        let output = parent.join("site")
        try {
            @Expect(withOutputPublication(output.toString(), false, { publication =>
                let store = publication.begin()
                let _ = store.addText("stale.html", "text/html", "<p>stale</p>")
                let fallback = renderArtifactsIntoWithCommandFallback(store, { => publication.restart() },
                    cliSpoolInputDocumentation(), ["json"], Some(GenerationRequest("unused", lintProfile: "off")),
                    injectResourceLimitForTest: true)
                @Expect(fallback.project.name, "resource-limited")
                @Expect(fallback.apiCollectionState, "unavailable")
                @Expect(fallback.diagnostics[0].code, "CJDOC3027")
                0
            }), 0)
            @Expect(!exists(output.join("stale.html")))
            @Expect(!exists(output.join("docs.json")))
            @Expect(exists(output.join("doc-ir/manifest.json")))
            let published = readDocIrBundle(output.join("doc-ir"))
            @Expect(published.project.name, "resource-limited")
        } finally { let _ = removeIfExists(parent, recursive: true) }
    }

    @TestCase
    func directoryOutputPublishesVersionAndLanguageHomes(): Unit {
        let parent = createNewCliTestTempDirectory()
        let output = parent.join("multilingual")
        try {
            let input = cliSpoolWriteInput(parent.join("input-site"), public_model.DocumentationSet(
                public_model.GeneratorInfo("cjdoc", "test"), "partial",
                public_model.ProjectInfo("spool-multilingual"),
                public_model.ConfigurationSnapshot(lintProfile: "off"),
                languageOptions: Some(public_model.DocumentationLanguageOptions("en",
                    languages: ["en", "zh-CN"]))))
            @Expect(runCli(["render", "--input", input.toString(), "--format", "html",
                "--all-languages", "--doc-version", "v1.2.0", "--output", output.toString()]), 0)
            for (language in ["en", "zh-CN"]) {
                let home = String.fromUtf8(File.readFrom(output.join("html/${language}/index.html")))
                @Expect(home.contains("spool-multilingual"))
            }
            let manifest = JsonNode.parse(String.fromUtf8(
                File.readFrom(output.join("site-manifest.json")))).asObject()
            @Expect(manifest["schemaVersion"].asString(), "cjdoc.site-manifest/1")
            @Expect(manifest["version"].asString(), "v1.2.0")
            let version = JsonNode.parse(String.fromUtf8(
                File.readFrom(output.join("html/version.json")))).asObject()
            @Expect(version["schemaVersion"].asString(), "cjdoc.version/1")
            @Expect(version["id"].asString(), "v1.2.0")
            @Expect(version["label"].asString(), "v1.2.0")
            @Expect(version["project"].asString(), "spool-multilingual")
        } finally { let _ = removeIfExists(parent, recursive: true) }
    }
}
