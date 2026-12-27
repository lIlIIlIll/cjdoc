package cjdoc

import cjdoc.highlight.{
    CANGJIE_HIGHLIGHT_ENGINE, EXTERNAL_HIGHLIGHT_ENGINE, EXTERNAL_HIGHLIGHT_REVISION,
    CodeHighlightState, HighlightExternalOptions, HighlightGenerationBudget,
    validateExternalHighlightResponse}

import cjdoc.digest.Sha256Digest
import cjdoc.process.executeWithBoundedOutput
import std.collection.*
import std.env.*
import std.fs.*
import std.unittest.*
import std.unittest.testmacro.*
import yjson.*

private func externalTestResponse(source: String, spans: String): String {
    "{\"protocol\":\"cjdoc-highlight/1\",\"id\":\"test\",\"language\":\"python\"," +
    "\"engine\":{\"id\":\"highlight.js\",\"revision\":\"11.11.1/cjdoc-map-1\"}," +
    "\"state\":\"complete\",\"byteLength\":${source.size},\"sourceHash\":\"${Sha256Digest.digest(source)}\",\"spans\":${spans}}\n"
}

private func externalNodeCandidate(candidate: Path, windows: Bool): ?String {
    try {
        if (!candidate.isAbsolute() || !exists(candidate)) { return None }
        let resolved = canonicalize(candidate)
        let file = FileInfo(resolved)
        if (file.isRegular() && (windows || file.canExecute())) { return Some(resolved.toString()) }
    } catch (_: FSException) { return None }
    None
}

private func externalTestNode(): ?String {
    let windows = nativeTestHost() == "Windows"
    if (let Some(path) <- getVariable("CJDOC_HIGHLIGHT_NODE")) {
        if (path.isEmpty()) { return None }
        return externalNodeCandidate(Path(path), windows)
    }
    if (let Some(paths) <- getVariable("PATH")) {
        let separator = if (windows) { ";" } else { ":" }
        let executable = if (windows) { "node.exe" } else { "node" }
        for (path in paths.split(separator)) {
            if (path.isEmpty()) { continue }
            if (let Some(node) <- externalNodeCandidate(Path(path).join(executable), windows)) {
                return Some(node)
            }
        }
    }
    None
}

private func externalTestBlocks(node: JsonNode, result: ArrayList<JsonObject>): Unit {
    if (node.kind() == JsonKind.Object) {
        let object = node.asObject()
        if (let Some(kind) <- object.get("kind")) {
            if (kind.kind() == JsonKind.String && kind.asString() == "code_block") { result.add(object) }
        }
        for (index in 0..object.size()) { externalTestBlocks(object.valueAt(index), result) }
    } else if (node.kind() == JsonKind.Array) {
        let array = node.asArray()
        for (index in 0..array.size()) { externalTestBlocks(array.get(index).getOrThrow(), result) }
    }
}

@Test
class CodeHighlightExternalTest {
    @TestCase
    func responseValidationRejectsWholePayload(): Unit {
        let source = "True中"
        let valid = externalTestResponse(source, "[{\"startByte\":0,\"endByte\":4,\"kind\":\"literal\"}]")
        @Expect(validateExternalHighlightResponse(source, "python", "test", valid).spans().size, 1)
        let badRanges = [
            "[{\"startByte\":4,\"endByte\":7,\"kind\":\"string\"},{\"startByte\":0,\"endByte\":4,\"kind\":\"literal\"}]",
            "[{\"startByte\":0,\"endByte\":4,\"kind\":\"literal\"},{\"startByte\":3,\"endByte\":7,\"kind\":\"string\"}]",
            "[{\"startByte\":0,\"endByte\":8,\"kind\":\"string\"}]",
            "[{\"startByte\":0,\"endByte\":5,\"kind\":\"string\"}]",
            "[{\"startByte\":0,\"endByte\":4,\"kind\":\"html\"}]"
        ]
        let invalid = ArrayList<String>([
            valid.replace("cjdoc-highlight/1", "wrong"), valid.replace("\"test\"", "\"other\""),
            valid.replace("cjdoc-map-1", "cjdoc-map-2"), valid.replace("highlight.js", "other"),
            valid.replace("\"python\"", "\"json\""), valid.replace("\"complete\"", "\"partial\""),
            valid.replace("\"state\":\"complete\"", "\"state\":\"plain\",\"reason\":\"unknown\""),
            valid.replace("\"state\":\"complete\"", "\"state\":\"plain\",\"reason\":\"backend-unavailable\""),
            valid.replace(Sha256Digest.digest(source), Sha256Digest.digest("other")),
            valid.replace("\"byteLength\":7", "\"byteLength\":8"),
            valid.replace("\"id\":\"test\"", "\"id\":\"test\",\"id\":\"test\""),
            valid.replace("\"state\"", "\"html\":\"unsafe\",\"state\""), valid + valid,
            valid.removeSuffix("\n")
        ])
        for (ranges in badRanges) { invalid.add(externalTestResponse(source, ranges)) }
        for (payload in invalid) {
            let result = validateExternalHighlightResponse(source, "python", "test", payload)
            @Expect(match (result.state) { case CodeHighlightState.Plain => true; case _ => false })
            @Expect(result.spans().size, 0)
        }
    }

    @TestCase
    func plainResponsesMapOnlyFixedReasons(): Unit {
        let complete = externalTestResponse("True", "[]")
        for ((wire, reason) in [("unsupported-language", "unsupported"), ("resource-limit", "resource-limit"),
            ("invalid-spans", "invalid-spans"),
            ("malformed-json", "backend-unavailable"), ("invalid-request", "backend-unavailable")]) {
            let payload = complete.replace("\"state\":\"complete\"", "\"state\":\"plain\",\"reason\":\"" + wire + "\"")
            let result = validateExternalHighlightResponse("True", "python", "test", payload)
            @Expect(result.reason, Some(reason))
            @Expect(result.spans().size, 0)
        }
    }

    @TestCase
    func defaultAndBuiltinNeverLaunchExternalProcess(): Unit {
        let source = "let 名称 = 1\n"
        let defaults = HighlightGenerationBudget()
        let normal = defaults.prepare(source, "cj").getOrThrow()
        @Expect(normal.state, "complete")
        @Expect(normal.engineId, CANGJIE_HIGHLIGHT_ENGINE)
        @Expect(defaults.prepare("True", "python").getOrThrow().reason, Some("backend-unavailable"))
        // Even authorized nonexistent executables are ignored by the built-in route.
        let missing = HighlightExternalOptions(getWorkingDirectory().join("missing-cjdoc-node").toString(),
            getWorkingDirectory().join("missing-cjdoc-adapter").toString())
        let authorized = HighlightGenerationBudget(externalOptions: Some(missing))
        let builtin = authorized.prepare(source, "cj").getOrThrow()
        @Expect(builtin.state, normal.state)
        @Expect(builtin.spans.size, normal.spans.size)
        for ((language, code) in [("toml", "valid = true"), ("json", "true"), ("bash", "echo 'hi'")]) {
            let result = authorized.prepare(code, language).getOrThrow()
            @Expect(result.engineId, "cjdoc-${language}-lexer")
            @Expect(result.state, "complete")
        }
        for (language in ["py", "yml"]) {
            let result = defaults.prepare("true", language).getOrThrow()
            @Expect(result.engineId, EXTERNAL_HIGHLIGHT_ENGINE)
            @Expect(result.reason, Some("backend-unavailable"))
        }
    }

    @TestCase
    func publicRequestRequiresAbsolutePairedPaths(): Unit {
        let adapter = getWorkingDirectory().join("adapter.mjs").toString()
        let node = getWorkingDirectory().join("node").toString()
        @ExpectThrows[IllegalArgumentException](GenerationRequest("unused", highlightAdapter: Some(adapter)))
        @ExpectThrows[IllegalArgumentException](GenerationRequest("unused", highlightNode: Some(node)))
        @ExpectThrows[IllegalArgumentException](GenerationRequest("unused", highlightAdapter: Some("relative"), highlightNode: Some(node)))
        @ExpectThrows[IllegalArgumentException](GenerationRequest("unused", highlightAdapter: Some(adapter), highlightNode: Some("")))
        @Expect(GenerationRequest("unused", highlightAdapter: Some(adapter), highlightNode: Some(node)).highlightNode, Some(node))
    }

    @TestCase
    func realBinaryHighlightsPinnedAdapterWhenProvisioned(): Unit {
        let node = externalTestNode()
        let adapter = Path(getVariable("CJDOC_TEST_HIGHLIGHT_ADAPTER").getOrDefault(
            { => nativeFixturePath("tools/highlight/adapter.mjs") }))
        let library = adapter.parent.join("node_modules/highlight.js")
        if (node.isNone() || !exists(adapter) || !FileInfo(canonicalize(adapter)).isRegular() ||
            !exists(library) || !FileInfo(canonicalize(library)).isDirectory()) {
            reportNativeDegraded("realBinaryHighlightsPinnedAdapterWhenProvisioned",
                "pinned Highlight.js adapter or Node is unavailable")
            return
        }
        let root = Directory.createTemp(getTempDirectory())
        try {
            Directory.create(root.join("src"))
            // Exercise external and local fences in the same authorized generation.
            File.writeTo(root.join("cjpm.toml"), ("[package]\nname = \"external_test\"\nversion = \"1.0.0\"\n" +
                "output-type = \"static\"\n").toArray())
            File.writeTo(root.join("cjdoc.toml"),
                "[highlight]\nmode = \"static\"\nlanguages = [\"cangjie\", \"python\", \"json\"]\n".toArray())
            File.writeTo(root.join("src/lib.cj"), ("package external_test\n/**\n * Examples.\n *\n" +
                " * ```python\n * True\n * ```\n *\n * ```json\n * true\n * ```\n */\npublic func example(): Unit {}\n").toArray())
            let (exitCode, output, _) = executeWithBoundedOutput(nativeTestBinary(),
                ["generate", "--project", root.toString(), "--format", "json", "--stdout", "--no-cache",
                 "--highlight-adapter", canonicalize(adapter).toString(),
                 "--highlight-node", node.getOrThrow()], outputLimit: 1024 * 1024)
            @Assert(exitCode, 0)
            let blocks = ArrayList<JsonObject>()
            externalTestBlocks(JsonNode.parse(String.fromUtf8(output)), blocks)
            @Assert(blocks.size, 2)
            for (block in blocks) {
                let code = block["literal"].asString()
                let highlight = block["metadata"].asObject()["codeHighlight"].asObject()
                @Assert(highlight["state"].asString(), "complete")
                if (code.trimAscii() == "True") {
                    @Assert(highlight["engineId"].asString(), EXTERNAL_HIGHLIGHT_ENGINE)
                    @Assert(highlight["engineRevision"].asString(), EXTERNAL_HIGHLIGHT_REVISION)
                } else {
                    @Assert(highlight["engineId"].asString(), "cjdoc-json-lexer")
                }
                let spans = highlight["spans"].asArray()
                @Assert(spans.size() > 0)
                let restored = StringBuilder()
                var end: Int64 = 0
                for (index in 0..spans.size()) {
                    let span = spans.get(index).getOrThrow().asObject()
                    let start = span["startByte"].asInt64()
                    let next = span["endByte"].asInt64()
                    restored.append(code[end..start]); restored.append(code[start..next]); end = next
                }
                restored.append(code[end..])
                @Assert(restored.toString().toArray(), code.toArray())
            }
            reportNativeVerified("realBinaryHighlightsPinnedAdapterWhenProvisioned")
        } finally { let _ = removeIfExists(root, recursive: true) }
    }
}
