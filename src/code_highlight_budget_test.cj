package cjdoc

import cjdoc.render.codec as render_codec

import cjdoc.binding.{DocumentationSet, SymbolDoc}
import cjdoc.documentation.assets.LocalAssetCollector
import cjdoc.documentation.DocumentationQualityConfig
import cjdoc.documentation.markdown.{MarkdownGenerationContext, publicMarkdown}
import cjdoc.highlight.{HighlightGenerationBudget, MAX_HIGHLIGHT_BLOCK_BYTES, MAX_HIGHLIGHT_SPANS_PER_BLOCK, MAX_HIGHLIGHT_TOTAL_PREPARED_BYTES, MAX_HIGHLIGHT_TOTAL_SPANS, highlightMetadataEncodedBytes}
import cjdoc.source.model.SourceFileOrigin

import cjdoc.source.Diagnostic
import cjdoc.source.SourceLocation
import cjdoc.documentation.comments.{DocComment, DocTag}
import cjdoc.model as api_model
import cjdoc.render as api_render
import std.collection.*
import std.env.getTempDirectory
import std.fs.*
import std.unittest.*
import std.unittest.testmacro.*

private func budgetTestMarkdown(body: String, context: MarkdownGenerationContext): api_model.MarkdownNode {
    let source = api_model.SourceRange("src/budget.cj", api_model.SourcePosition(1, 1, 0),
        api_model.SourcePosition(1, 1, 0))
    publicMarkdown(body, LocalAssetCollector(ArrayList<SourceFileOrigin>()), "src/budget.cj",
        source, "budget-symbol", context)
}
private func singleCodeBlockBudget(source: String): Int64 {
    let probe = HighlightGenerationBudget()
    let sample = probe.prepare(source, "cj", jsonDepth: 10, scope: "code-block").getOrThrow()
    highlightMetadataEncodedBytes(sample, jsonDepth: 10)
}

@Test
class CodeHighlightBudgetTest {
    @TestCase
    func exhaustedBudgetRetainsWholeBlocksAndReportsOnce(): Unit {
        let code = "let 名称 = 1\n"
        let context = MarkdownGenerationContext(highlightBytes: singleCodeBlockBudget(code))
        let body = "~~~cj\n" + code + "~~~\n\n~~~cj\n" + code + "~~~\n\n~~~cj\n" + code + "~~~\n"
        let tree = budgetTestMarkdown(body, context)
        @Assert(tree.children.size, 3)
        @Expect(tree.children[0].metadata.getOrThrow().codeHighlight.isSome())
        for (index in 0..3) {
            let block = tree.children[index]
            @Expect(block.literal, code)
            if (index > 0) { @Expect(block.metadata.getOrThrow().codeHighlight.isNone()) }
        }
        @Expect(context.highlight("let later = 2", "cj").isNone())
        @Assert(context.diagnostics().size, 1)
        @Expect(context.diagnostics()[0].code, "CJDOC3028")
        @Expect(context.diagnostics()[0].severity, "warning")
        @Expect(context.diagnostics()[0].message.contains("metadata-bytes"))
        @Expect(context.diagnostics().size, 1)
        let html = api_render.renderStandaloneMarkdownHtml(tree)
        @Expect(html.contains("let 名称 = 1\n"))
        @Expect(html.contains("名称"))
    }

    @TestCase
    func identicalInputsRetainIdenticalPrefix(): Unit {
        let code = "~~~cj\nlet x = 1\n~~~\n\n~~~cj\nlet y = 2\n~~~\n"
        let limit = singleCodeBlockBudget("let x = 1\n")
        let firstContext = MarkdownGenerationContext(highlightBytes: limit)
        let secondContext = MarkdownGenerationContext(highlightBytes: limit)
        let first = budgetTestMarkdown(code, firstContext)
        let second = budgetTestMarkdown(code, secondContext)
        @Assert(first.children.size, second.children.size)
        for (index in 0..first.children.size) {
            let left = first.children[index]
            let right = second.children[index]
            @Expect(left.literal, right.literal)
            @Expect(left.metadata.getOrThrow().codeHighlight.isSome(),
                right.metadata.getOrThrow().codeHighlight.isSome())
        }
        @Expect(api_render.renderStandaloneMarkdownHtml(first), api_render.renderStandaloneMarkdownHtml(second))
        @Expect(firstContext.diagnostics()[0].message, secondContext.diagnostics()[0].message)
    }

    @TestCase
    func examplesCommentsAndSignaturesShareOneAllowance(): Unit {
        let context = MarkdownGenerationContext(highlightBytes: singleCodeBlockBudget("let x = 1\n"))
        let body = "~~~cj\nlet x = 1\n~~~\n"
        let comment = DocComment("original raw comment", body, "")
        comment.examples.add(DocTag("example", "example", body))
        let symbol = SymbolDoc("function", "sample", "fixture", "module", "public",
            SourceLocation("src/budget.cj", 1, 1, 1, 1), "public func sample(): Unit")
        symbol.id = "budget-symbol"
        symbol.qualifiedName = "fixture.sample"
        symbol.documentation = Some(comment)
        let declaration = publicSymbol(symbol, PublicSourceMapper(), HashMap<String, String>(),
            LocalAssetCollector(ArrayList<SourceFileOrigin>()), context, HashSet<String>())
        let projected = declaration.documentation.getOrThrow()
        let example = projected.tags[0]
        @Expect(example.description, body)
        @Expect(example.exampleMarkdown.getOrThrow().children[0].literal, "let x = 1\n")
        @Expect(example.exampleMarkdown.getOrThrow().children[0].metadata.getOrThrow().codeHighlight.isSome())
        @Expect(projected.markdown.children[0].metadata.getOrThrow().codeHighlight.isNone())
        @Expect(projected.markdown.children[0].literal, "let x = 1\n")
        @Expect(projected.rawText, comment.raw)
        @Expect(projected.summary, body)
        @Expect(declaration.headerSpelling, symbol.sourceSignature)
        @Expect(declaration.signatureHighlight.isNone())
        @Assert(context.diagnostics().size, 1)
        @Expect(context.diagnostics()[0].message.contains("metadata-bytes"))
    }

    @TestCase
    func totalSpanAndPreparationLimitsRejectWholeMetadata(): Unit {
        let budget = HighlightGenerationBudget()
        let tooMany = String.fromUtf8(Array<Byte>(MAX_HIGHLIGHT_TOTAL_SPANS + 1, repeat: b'('))
        @Expect(budget.prepare(tooMany, "cj").isNone())
        @Expect(budget.prepare("let x = 1", "cj").isNone())
        @Expect(budget.diagnostics().size, 1)
        let inputBudget = HighlightGenerationBudget()
        let chunk = String.fromUtf8(Array<Byte>(MAX_HIGHLIGHT_BLOCK_BYTES, repeat: b'a'))
        for (_ in 0..(MAX_HIGHLIGHT_TOTAL_PREPARED_BYTES / chunk.size)) {
            @Expect(inputBudget.prepare(chunk, "cj").isSome())
        }
        @Expect(inputBudget.prepare("x", "cj").isNone())
        @Expect(inputBudget.diagnostics().size, 1)
    }

    @TestCase
    func perBlockLimitsRemainUnchangedWithoutDroppingCode(): Unit {
        @Expect(MAX_HIGHLIGHT_BLOCK_BYTES, 262144)
        @Expect(MAX_HIGHLIGHT_SPANS_PER_BLOCK, 65536)
        for (source in [String.fromUtf8(Array<Byte>(MAX_HIGHLIGHT_BLOCK_BYTES + 1, repeat: b'a')),
            String.fromUtf8(Array<Byte>(MAX_HIGHLIGHT_SPANS_PER_BLOCK + 1, repeat: b'('))]) {
            let context = MarkdownGenerationContext()
            let tree = budgetTestMarkdown("~~~cj\n" + source + "\n~~~\n", context)
            let block = tree.children[0]
            @Expect(block.literal, source + "\n")
            let value = block.metadata.getOrThrow().codeHighlight.getOrThrow()
            @Expect(value.state, "plain")
            @Expect(value.reason, Some("resource-limit"))
            @Expect(value.spans.size, 0)
            @Expect(context.diagnostics().size, 0)
        }
    }

    @TestCase
    func builtinLimitsAreAtomicAndIncludeCacheHits(): Unit {
        let nested = String.fromUtf8(Array<Byte>(MAX_HIGHLIGHT_SPANS_PER_BLOCK + 1, repeat: b'['))
        let oversized = String.fromUtf8(Array<Byte>(MAX_HIGHLIGHT_BLOCK_BYTES + 1, repeat: b'x'))
        let budget = HighlightGenerationBudget()
        for ((language, source) in [("json", nested), ("toml", "values = " + nested),
            ("bash", nested.replace("[", ";")), ("bash", oversized)]) {
            let result = budget.prepare(source, language).getOrThrow()
            @Expect(result.reason, Some("resource-limit"))
            @Expect(result.spans.size, 0)
            @Expect(result.matchesSource(source))
        }
        let sizingBudget = HighlightGenerationBudget()
        let sample = sizingBudget.prepare("true", "json", jsonDepth: 3, scope: "code-block").getOrThrow()
        let shared = HighlightGenerationBudget(
            byteLimit: 2 * highlightMetadataEncodedBytes(sample, jsonDepth: 3))
        @Expect(shared.prepare("true", "JSON").getOrThrow().state, "complete")
        @Expect(shared.prepare("true", "json").getOrThrow().state, "complete")
        @Expect(shared.prepare("x = 1", "toml").isNone())
        @Expect(shared.prepare("echo", "bash").isNone())
        @Expect(shared.diagnostics()[0].code, "CJDOC3028")
        @Expect(shared.diagnostics()[0].message.contains("metadata-bytes"))
    }

    @TestCase
    func nearCodecLimitDropsHighlightingRatherThanDeclarations(): Unit {
        let input = DocumentationSet("near-codec-limit")
        let signature = String.fromUtf8(Array<Byte>(100, repeat: b'('))
        for (index in 0..150) {
            let symbol = SymbolDoc("function", "sample", "fixture", "module", "public",
                SourceLocation("src/budget.cj", 1, 1, 1, 1), signature)
            symbol.id = "budget-symbol-${index}"
            symbol.qualifiedName = "fixture.sample${index}"
            input.symbols.add(symbol)
        }
        let chunk = String.fromUtf8(Array<Byte>(1024 * 1024, repeat: b'x'))
        for (_ in 0..31) { input.diagnostics.add(Diagnostic("warning", "CJDOC3999", chunk)) }
        let result = publicDocumentation(input, GenerationRequest("unused", lintProfile: "off", maxDocIrMiB: 32),
            DocumentationQualityConfig())
        @Assert(result.declarations.size, 150)
        for (symbol in result.declarations) {
            @Expect(symbol.headerSpelling, signature)
            @Expect(symbol.signatureHighlight.isNone())
        }
        @Expect(render_codec.docIrFitsEncodedBudget(result, api_model.DOC_IR_MAX_JSON_DOCUMENT_BYTES))
        var budgetWarnings: Int64 = 0
        for (diagnostic in result.diagnostics) {
            @Expect(diagnostic.code != "CJDOC3027")
            if (diagnostic.code == "CJDOC3028") { budgetWarnings++ }
        }
        @Expect(budgetWarnings, 1)
        var codecFallbackDetail = false
        for (diagnostic in result.diagnostics where diagnostic.code == "CJDOC3028") {
            codecFallbackDetail = diagnostic.message.contains("codec-budget-fallback") &&
                diagnostic.message.contains("encoded bytes budget exceeded")
        }
        @Expect(codecFallbackDetail, true)
    }

    @TestCase
    func manyShortSignaturesRetainTailHighlightsWithinDefaultBudget(): Unit {
        let input = DocumentationSet("short-signatures")
        let count: Int64 = 550
        for (index in 0..count) {
            let signature = if (index % 2 == 0) {
                "public func findItem${index}(value: Int64): Option<Int64>"
            } else {
                "public class Vector${index}<T>"
            }
            let symbol = SymbolDoc("function", "item${index}", "fixture.collection", "module", "public",
                SourceLocation("src/api.cj", index + 1, 1, index + 1, 1), signature)
            symbol.id = "short-symbol-${index}"
            symbol.qualifiedName = "fixture.collection.item${index}"
            input.symbols.add(symbol)
        }
        let result = publicDocumentation(input, GenerationRequest("unused", lintProfile: "off"),
            DocumentationQualityConfig())
        @Assert(result.declarations.size, count)
        for (declaration in result.declarations) {
            @Expect(declaration.signatureHighlight.isSome())
        }
        for (diagnostic in result.diagnostics) {
            @Expect(diagnostic.code != "CJDOC3028")
        }
        @Expect(render_codec.docIrFitsEncodedBudget(result, api_model.DOC_IR_MAX_JSON_DOCUMENT_BYTES))
    }

    @TestCase
    func estimatedHighlightBytesUpperBoundsActualPrettyJson(): Unit {
        let root = Directory.createTemp(getTempDirectory())
        try {
            Directory.create(root.join("src"))
            File.writeTo(root.join("cjpm.toml"), ("[package]\nname = \"highlight_bound\"\n" +
                "version = \"1.0.0\"\noutput-type = \"static\"\n").toArray())
            File.writeTo(root.join("src/api.cj"), ("package highlight_bound\n" +
                "public func findIndex<T>(items: Array<T>, target: T): Option<Int64> { None }\n").toArray())
            let onRequest = GenerationRequest(root.toString(), lintProfile: "off",
                astPreflightExecutable: PUBLIC_TEST_AST_PREFLIGHT,
                highlight: Some(HighlightConfig(mode: "static", languages: ["cangjie"])))
            let offRequest = GenerationRequest(root.toString(), lintProfile: "off",
                astPreflightExecutable: PUBLIC_TEST_AST_PREFLIGHT,
                highlight: Some(HighlightConfig(mode: "off")))
            let withSig = DocumentationEngine().generate(onRequest)
            let withoutSig = DocumentationEngine().generate(offRequest)
            let sigHighlight = withSig.declarations[0].signatureHighlight.getOrThrow()
            let sigActualDelta = api_render.encodeDocIr(withSig).size - api_render.encodeDocIr(withoutSig).size
            let sigEstimated = highlightMetadataEncodedBytes(sigHighlight, jsonDepth: 3)
            @Expect(sigEstimated >= sigActualDelta)
            @Expect(sigEstimated <= sigActualDelta + 64)

            // 46 nested blockquotes place the @example code block at Markdown depth 47.
            let prefix = StringBuilder()
            for (_ in 0..46) { prefix.append("> ") }
            let nestedMarkdown = "${prefix}~~~cj\n${prefix}let deep = 42\n${prefix}~~~\n"
            File.writeTo(root.join("src/api.cj"), "package highlight_bound\npublic func deep(): Unit {}\n".toArray())
            let deepSigOnlyDelta = api_render.encodeDocIr(DocumentationEngine().generate(onRequest)).size -
                api_render.encodeDocIr(DocumentationEngine().generate(offRequest)).size

            let deepSource = StringBuilder()
            deepSource.append("package highlight_bound\n")
            deepSource.append("/**\n * Deep example.\n * @example\n")
            deepSource.append(" * ${prefix}~~~cj\n")
            deepSource.append(" * ${prefix}let deep = 42\n")
            deepSource.append(" * ${prefix}~~~\n")
            deepSource.append(" */\npublic func deep(): Unit {}\n")
            File.writeTo(root.join("src/api.cj"), deepSource.toString().toArray())
            let withDeep = DocumentationEngine().generate(onRequest)
            let withoutDeep = DocumentationEngine().generate(offRequest)
            var node = withDeep.declarations[0].documentation.getOrThrow().tags[0].exampleMarkdown.getOrThrow()
            var mdDepth: Int64 = 0
            while (node.kind != "code_block") {
                @Assert(!node.children.isEmpty())
                node = node.children[0]
                mdDepth++
            }
            let deepHighlight = node.metadata.getOrThrow().codeHighlight.getOrThrow()
            let deepBlockActualDelta = (api_render.encodeDocIr(withDeep).size -
                api_render.encodeDocIr(withoutDeep).size) - deepSigOnlyDelta
            let deepBlockEstimated = highlightMetadataEncodedBytes(deepHighlight, jsonDepth: 8 + 2 * mdDepth)
            @Expect(mdDepth >= 40)
            @Expect(deepBlockEstimated >= deepBlockActualDelta)
            let tightReject = MarkdownGenerationContext(highlightBytes: deepBlockActualDelta - 1)
            var rejectedNode = budgetTestMarkdown(nestedMarkdown, tightReject)
            while (rejectedNode.kind != "code_block") { rejectedNode = rejectedNode.children[0] }
            @Expect(rejectedNode.metadata.getOrThrow().codeHighlight.isNone())
            @Assert(tightReject.diagnostics().size, 1)
            @Expect(tightReject.diagnostics()[0].code, "CJDOC3028")
        } finally { let _ = removeIfExists(root, recursive: true) }
    }

    @TestCase
    func exhaustedDiagnosticsDistinguishLimitAndAffectedScope(): Unit {
        let overLegacyCapBudget = HighlightGenerationBudget()
        let overLegacyCap = String.fromUtf8(Array<Byte>(8193, repeat: b'('))
        let accepted = overLegacyCapBudget.prepare(overLegacyCap, "cj", jsonDepth: 3, scope: "signature").getOrThrow()
        @Expect(accepted.spans.size, 8193)
        @Expect(overLegacyCapBudget.diagnostics().isEmpty())

        let spanBudget = HighlightGenerationBudget()
        let tooManySpans = String.fromUtf8(Array<Byte>(MAX_HIGHLIGHT_TOTAL_SPANS + 1, repeat: b'('))
        @Expect(spanBudget.prepare(tooManySpans, "cj", jsonDepth: 3, scope: "signature").isNone())
        @Expect(spanBudget.prepare("let x = 1", "cj", jsonDepth: 10, scope: "code-block").isNone())
        @Assert(spanBudget.diagnostics().size, 1)
        @Expect(spanBudget.diagnostics()[0].code, "CJDOC3028")
        @Expect(spanBudget.diagnostics()[0].message.contains("total-spans (0/32768 spans)"))
        @Expect(spanBudget.diagnostics()[0].message.contains("omitted 1 signatures, 1 code blocks"))

        let preparedBudget = HighlightGenerationBudget()
        let chunk = String.fromUtf8(Array<Byte>(MAX_HIGHLIGHT_BLOCK_BYTES, repeat: b'a'))
        for (_ in 0..(MAX_HIGHLIGHT_TOTAL_PREPARED_BYTES / chunk.size)) {
            @Expect(preparedBudget.prepare(chunk, "cj", jsonDepth: 10, scope: "code-block").isSome())
        }
        @Expect(preparedBudget.prepare("public func tail(): Unit", "cj", jsonDepth: 3, scope: "signature").isNone())
        @Assert(preparedBudget.diagnostics().size, 1)
        @Expect(preparedBudget.diagnostics()[0].code, "CJDOC3028")
        @Expect(preparedBudget.diagnostics()[0].message.contains("prepared-bytes (4194304/4194304 bytes)"))
        @Expect(preparedBudget.diagnostics()[0].message.contains("omitted 1 signatures, 0 code blocks"))

        let fallbackBudget = HighlightGenerationBudget(byteLimit: 0)
        @Expect(fallbackBudget.prepare("public func dropped(): Unit", "cj", jsonDepth: 3, scope: "signature").isNone())
        @Assert(fallbackBudget.diagnostics().size, 1)
        @Expect(fallbackBudget.diagnostics()[0].message.contains("codec-budget-fallback (0/0 bytes)"))
        @Expect(fallbackBudget.diagnostics()[0].message.contains("omitted 1 signatures, 0 code blocks"))

        let fallbackReasonBudget = HighlightGenerationBudget(byteLimit: 0,
            codecFallbackReason: "$.declarations[0]: encoded bytes budget exceeded")
        @Expect(fallbackReasonBudget.prepare("public func dropped(): Unit", "cj", jsonDepth: 3, scope: "signature").isNone())
        @Expect(fallbackReasonBudget.diagnostics()[0].message.contains(
            "codec-budget-fallback ($.declarations[0]: encoded bytes budget exceeded)"))
    }

    @TestCase
    func guideOmissionsUpdateExhaustedBudgetDiagnosticCounts(): Unit {
        let root = Directory.createTemp(getTempDirectory())
        try {
            Directory.create(root.join("src"))
            Directory.create(root.join("docs"))
            File.writeTo(root.join("cjpm.toml"), ("[package]\nname = \"guide_omission\"\n" +
                "version = \"1.0.0\"\noutput-type = \"static\"\n").toArray())
            File.writeTo(root.join("cjdoc.toml"), ("[[docs.pages]]\nid = \"guide\"\n" +
                "source = \"docs/guide.md\"\nroute = \"concepts/guide.html\"\n").toArray())
            File.writeTo(root.join("docs/guide.md"), "# Guide\n\n~~~cj\nlet fromGuide = 1\n~~~\n".toArray())
            let hugeFence = String.fromUtf8(Array<Byte>(MAX_HIGHLIGHT_TOTAL_SPANS + 1, repeat: b'('))
            File.writeTo(root.join("src/api.cj"), ("package guide_omission\n" +
                "/**\n * ~~~cj\n * ${hugeFence}\n * ~~~\n */\n" +
                "public func trigger(): Unit {}\n").toArray())
            let result = DocumentationEngine().generate(GenerationRequest(root.toString(), lintProfile: "off",
                astPreflightExecutable: PUBLIC_TEST_AST_PREFLIGHT,
                highlight: Some(HighlightConfig(mode: "static", languages: ["cangjie"]))))
            var budgetDiagnostics: Int64 = 0
            var message = ""
            for (diagnostic in result.diagnostics where diagnostic.code == "CJDOC3028") {
                budgetDiagnostics++
                message = diagnostic.message
            }
            @Assert(budgetDiagnostics, 1)
            @Expect(message.contains("total-spans (0/32768 spans)"))
            @Expect(message.contains("omitted 1 signatures, 2 code blocks"))
        } finally { let _ = removeIfExists(root, recursive: true) }
    }

    @TestCase
    func localizedReusedMarkdownChargesBothWireOccurrences(): Unit {
        let perOccurrence = String.fromUtf8(Array<Byte>(
            MAX_HIGHLIGHT_TOTAL_SPANS / 2 + 1, repeat: b'('))
        let singleCopyBudget = HighlightGenerationBudget()
        @Expect(singleCopyBudget.prepare(perOccurrence, "cj", jsonDepth: 10, scope: "code-block").isSome())
        let twoCopyBudget = HighlightGenerationBudget()
        @Expect(twoCopyBudget.prepare(perOccurrence, "cj", jsonDepth: 10,
            scope: "code-block", wireCopies: 2).isNone())

        let root = Directory.createTemp(getTempDirectory())
        try {
            Directory.create(root.join("src"))
            File.writeTo(root.join("cjpm.toml"), ("[package]\nname = \"localized_copies\"\n" +
                "version = \"1.0.0\"\noutput-type = \"static\"\n").toArray())
            File.writeTo(root.join("cjdoc.toml"), ("[i18n]\ndefault-language = \"zh-CN\"\n" +
                "languages = [\"zh-CN\", \"en\"]\n").toArray())
            File.writeTo(root.join("src/api.cj"), ("package localized_copies\n" +
                "/**\n * @summary[lang=zh-CN] 摘要。\n * @summary[lang=en] Summary.\n" +
                " * @example[lang=zh-CN]\n * ~~~cj\n * ${perOccurrence}\n * ~~~\n */\n" +
                "public func sample(): Unit {}\n").toArray())
            let result = DocumentationEngine().generate(GenerationRequest(root.toString(), lintProfile: "off",
                astPreflightExecutable: PUBLIC_TEST_AST_PREFLIGHT,
                highlight: Some(HighlightConfig(mode: "static", languages: ["cangjie"]))))
            var budgetDiagnostics: Int64 = 0
            var message = ""
            for (diagnostic in result.diagnostics where diagnostic.code == "CJDOC3028") {
                budgetDiagnostics++
                message = diagnostic.message
            }
            let comment = result.declarations[0].documentation.getOrThrow()
            @Expect(comment.localizationScope, "all")
            @Expect(!comment.localizedTexts.isEmpty())
            @Assert(budgetDiagnostics, 1)
            @Expect(message.contains("total-spans (0/32768 spans)"))
            @Expect(result.declarations[0].signatureHighlight.isNone())

            // Two 3,000-span examples serialize four wire copies (3 + 1), not six.
            let threeK = String.fromUtf8(Array<Byte>(3000, repeat: b'('))
            File.writeTo(root.join("src/api.cj"), ("package localized_copies\n" +
                "/**\n * @summary[lang=zh-CN] 摘要。\n * @summary[lang=en] Summary.\n" +
                " * @example[lang=zh-CN]\n * ~~~cj\n * ${threeK}\n * ~~~\n" +
                " * @example[lang=zh-CN]\n * ~~~cj\n * ${threeK}\n * ~~~\n */\n" +
                "public func duplicateExamples(): Unit {}\n").toArray())
            let duplicateResult = DocumentationEngine().generate(GenerationRequest(root.toString(), lintProfile: "off",
                astPreflightExecutable: PUBLIC_TEST_AST_PREFLIGHT,
                highlight: Some(HighlightConfig(mode: "static", languages: ["cangjie"]))))
            for (diagnostic in duplicateResult.diagnostics) {
                @Expect(diagnostic.code != "CJDOC3028")
            }
            @Expect(duplicateResult.declarations[0].signatureHighlight.isSome())
            var highlightedLocalizedExamples: Int64 = 0
            for (text in duplicateResult.declarations[0].documentation.getOrThrow().localizedTexts where
                text.kind == "example") {
                var block = text.markdown
                while (block.kind != "code_block" && !block.children.isEmpty()) { block = block.children[0] }
                if (block.kind == "code_block" && block.metadata.getOrThrow().codeHighlight.isSome()) {
                    highlightedLocalizedExamples++
                }
            }
            @Expect(highlightedLocalizedExamples, 2)
        } finally { let _ = removeIfExists(root, recursive: true) }
    }
}
