protected package cjdoc.highlight

import cjdoc.model as public_model
import std.collection.*

private func highlightBackendFailureDiagnostic(strict: Bool): public_model.Diagnostic {
    let diagnostic = if (strict) {
        public_model.Diagnostic("error", "CJDOC4027",
            "highlighting backend failed and [highlight].on-error is \"error\"; code text was preserved")
    } else {
        public_model.Diagnostic("warning", "CJDOC3120",
            "highlighting backend unavailable or invalid; code text was preserved")
    }
    diagnostic.markHighlightFailure()
    diagnostic
}

private func highlightEngine(language: String, backend: String): (String, String) {
    if (backend == "external") { return (EXTERNAL_HIGHLIGHT_ENGINE, EXTERNAL_HIGHLIGHT_REVISION) }
    match (language) {
        case "cangjie" => (CANGJIE_HIGHLIGHT_ENGINE, CANGJIE_HIGHLIGHT_REVISION)
        case "toml" => ("cjdoc-toml-lexer", "1")
        case "json" => ("cjdoc-json-lexer", "1")
        case "bash" => ("cjdoc-bash-lexer", "1")
        case _ => ("cjdoc-plain", "1")
    }
}

// Provable upper bound on the pretty-printed JSON byte delta of one CodeHighlight
// object (including its parent property key/indent) at the given outer JSON depth.
protected func highlightMetadataEncodedBytes(value: public_model.CodeHighlight,
    jsonDepth!: Int64 = 3): Int64 {
    let depth = if (jsonDepth < 0) { 0 } else { jsonDepth }
    // Parent key, punctuation, newline and indent. The signature key is longer than codeHighlight.
    var bytes: Int64 = 24 + 2 * depth
    // Compact CodeHighlight object fixed keys and punctuation (101B) + values.
    bytes += 101
    bytes += public_model.jsonStringEncodedBytes(value.language)
    bytes += public_model.jsonStringEncodedBytes(value.sourceHash)
    bytes += public_model.jsonIntEncodedBytes(value.byteLength)
    bytes += public_model.jsonStringEncodedBytes(value.engineId)
    bytes += public_model.jsonStringEncodedBytes(value.engineRevision)
    bytes += public_model.jsonStringEncodedBytes(value.state)
    bytes += match (value.reason) {
        case Some(reason) => public_model.jsonStringEncodedBytes(reason)
        case None => 4
    }
    bytes += public_model.jsonPrettyContainerOverheadBytes(depth, 8, true)
    bytes += public_model.jsonPrettyContainerOverheadBytes(depth + 1, value.spans.size, false)
    let spanPretty = public_model.jsonPrettyContainerOverheadBytes(depth + 2, 3, true)
    for (span in value.spans) {
        // Compact CodeSpan fixed keys/punctuation (33B) + comma + values + pretty indent.
        bytes += 34 + public_model.jsonIntEncodedBytes(span.startByte) +
            public_model.jsonIntEncodedBytes(span.endByte) +
            public_model.jsonStringEncodedBytes(span.kind) + spanPretty
    }
    bytes
}

// Shared by signatures, comment fences and @example trees in projection order.
// Charge a tight pretty-JSON upper bound at each item's actual JSON depth.
protected class HighlightGenerationBudget {
    private let byteLimit: Int64
    private var preparedBytes: Int64 = 0
    private var metadataBytes: Int64 = 0
    private var spans: Int64 = 0
    private var exhausted: Bool = false
    private var exhaustedLimitKind: String = ""
    private var exhaustedUsed: Int64 = 0
    private var exhaustedLimit: Int64 = 0
    private var omittedSignatures: Int64 = 0
    private var omittedCodeBlocks: Int64 = 0
    private var backendFailed: Bool = false
    private var cangjieRevision: String = ""
    private let cache = HashMap<String, public_model.CodeHighlight>()
    private let externalOptions: ?HighlightExternalOptions
    private let allowLanguage: ?(String) -> Bool
    private let onError: String
    private let codecFallbackReason: String

    protected init(byteLimit!: Int64 = MAX_HIGHLIGHT_TOTAL_BYTES,
        allowLanguage!: ?(String) -> Bool = None,
        onError!: String = "warn",
        externalOptions!: ?HighlightExternalOptions = None,
        codecFallbackReason!: String = "") {
        this.onError = onError
        this.externalOptions = externalOptions
        this.allowLanguage = allowLanguage
        this.codecFallbackReason = codecFallbackReason
        let capped = if (byteLimit < 0) { 0 } else if (byteLimit > MAX_HIGHLIGHT_TOTAL_BYTES) {
            MAX_HIGHLIGHT_TOTAL_BYTES
        } else { byteLimit }
        this.byteLimit = if (capped > public_model.DOC_IR_MAX_JSON_DOCUMENT_BYTES) {
            public_model.DOC_IR_MAX_JSON_DOCUMENT_BYTES
        } else { capped }
    }

    private func recordOmission(scope: String): Unit {
        if (scope == "signature") { omittedSignatures++ }
        else { omittedCodeBlocks++ }
    }

    private func markExhausted(limitKind: String, used: Int64, limit: Int64, scope: String): Unit {
        if (!exhausted) {
            exhausted = true
            exhaustedLimitKind = limitKind
            exhaustedUsed = used
            exhaustedLimit = limit
        }
        recordOmission(scope)
    }

    protected func prepare(source: String, language: String, witness!: Array<String> = [],
        jsonDepth!: Int64 = 3, scope!: String = "code-block",
        wireCopies!: Int64 = 1): ?public_model.CodeHighlight {
        if (exhausted) {
            recordOmission(scope)
            return None
        }
        let normalized = public_model.normalizeCodeLanguage(language)
        let disabled = match (allowLanguage) {
            case Some(allows) => !allows(normalized)
            case None => false
        }
        if (byteLimit == 0) {
            markExhausted("codec-budget-fallback", 0, 0, scope)
            return None
        }
        if (source.size > MAX_HIGHLIGHT_TOTAL_PREPARED_BYTES - preparedBytes) {
            markExhausted("prepared-bytes", preparedBytes, MAX_HIGHLIGHT_TOTAL_PREPARED_BYTES, scope)
            return None
        }
        preparedBytes += source.size
        // Lexical data only: no owner, routes, audience identifiers or semantic links.
        // This cache lives only for this projected generation and is never exported.
        let backend = public_model.codeLanguageBackend(normalized)
        let (engine, mapping) = highlightEngine(normalized, backend)
        let needsLexer = !disabled && normalized == "cangjie" && source.size <= MAX_HIGHLIGHT_BLOCK_BYTES
        if (needsLexer && cangjieRevision.isEmpty()) {
            cangjieRevision = try { cangjieLexerBehaviorRevision() }
                catch (_: Exception) { CANGJIE_HIGHLIGHT_REVISION + "/lexer-witness-unavailable" }
        }
        let revision = if (needsLexer) { cangjieRevision } else { mapping }
        let protocol = if (backend == "external") { EXTERNAL_HIGHLIGHT_PROTOCOL + ":ignoreIllegals=true" } else { "" }
        let sourceHash = public_model.contractFingerprint(source)
        let key = "${sourceHash}:${engine}:${revision}:${protocol}:${disabled}:${normalized}"
        let value = match (cache.get(key)) {
            case Some(found) => found
            case None =>
                let reason = if (disabled) { Some("disabled") }
                    else if (revision.endsWith("/lexer-witness-unavailable")) { Some("lexer-failed") }
                    else { None<String> }
                let result = highlightCode(source, normalized, backend,
                    externalOptions: externalOptions, disabledReason: reason, witness: witness)
                let prepared = toPublicHighlight(sourceHash, result, revision)
                if (prepared.state == "complete" || prepared.state == "partial" ||
                    ["disabled", "no-language", "unsupported"].contains(
                        prepared.reason.getOrDefault({ => "" }))) { cache[key] = prepared }
                prepared
        }
        // A completed backend attempt remains observable even when its optional colors do not fit.
        recordBackendFailure(value)
        let copies = if (wireCopies < 1) { 1 } else { wireCopies }
        let bytes = highlightMetadataEncodedBytes(value, jsonDepth: jsonDepth)
        if (value.spans.size > (MAX_HIGHLIGHT_TOTAL_SPANS - spans) / copies) {
            markExhausted("total-spans", spans, MAX_HIGHLIGHT_TOTAL_SPANS, scope)
            return None
        }
        if (bytes > (byteLimit - metadataBytes) / copies) {
            markExhausted("metadata-bytes", metadataBytes, byteLimit, scope)
            return None
        }
        spans += value.spans.size * copies
        metadataBytes += bytes * copies
        Some(value)
    }

    // Only a failed backend counts as a highlight error. A language that is
    // unsupported, switched off, or missing metadata is an intended plain result,
    // and genuinely unterminated source is a property of the code, not of the
    // highlighting pipeline, so `on-error = "error"` must not fail those runs.
    private func recordBackendFailure(value: public_model.CodeHighlight): Unit {
        if (value.state != "plain") { return }
        match (value.reason) {
            case Some("backend-unavailable") | Some("lexer-failed") | Some("invalid-spans") =>
                backendFailed = true
            case _ => ()
        }
    }

    protected func close(): Unit {
        if (let Some(options) <- externalOptions) { options.close() }
        cache.clear()
    }

    protected func onErrorName(): String { onError }

    // Escalation for `[highlight].on-error = "error"`: the same failure that is a
    // warning by default must be able to fail the run explicitly.
    protected func escalationDiagnostics(): Array<public_model.Diagnostic> {
        if (onError != "error" || !backendFailed) { return [] }
        [highlightBackendFailureDiagnostic(true)]
    }

    private func exhaustedDiagnosticMessage(): String {
        let limitDetail = match (exhaustedLimitKind) {
            case "metadata-bytes" => "metadata-bytes (${exhaustedUsed}/${exhaustedLimit} bytes)"
            case "total-spans" => "total-spans (${exhaustedUsed}/${exhaustedLimit} spans)"
            case "prepared-bytes" => "prepared-bytes (${exhaustedUsed}/${exhaustedLimit} bytes)"
            case "codec-budget-fallback" =>
                if (codecFallbackReason.isEmpty()) { "codec-budget-fallback (0/0 bytes)" }
                else { "codec-budget-fallback (${codecFallbackReason})" }
            case _ => "unknown (${exhaustedUsed}/${exhaustedLimit})"
        }
        "highlight metadata was omitted after the ${limitDetail} budget was exhausted " +
            "(omitted ${omittedSignatures} signatures, ${omittedCodeBlocks} code blocks); code text was preserved"
    }

    protected func diagnostics(): Array<public_model.Diagnostic> {
        let result = ArrayList<public_model.Diagnostic>()
        if (exhausted) { result.add(public_model.Diagnostic("warning", "CJDOC3028",
            exhaustedDiagnosticMessage())) }
        if (backendFailed && onError == "warn") { result.add(highlightBackendFailureDiagnostic(false)) }
        result.toArray()
    }
}

// Retain only diagnostics produced by the highlighter, never code/message guesses.
protected func retainedHighlightBackendDiagnostics(source: public_model.DocumentationSet):
    Array<public_model.Diagnostic> {
    let result = ArrayList<public_model.Diagnostic>()
    for (diagnostic in source.diagnostics) {
        if (diagnostic.isHighlightFailure) { result.add(diagnostic) }
    }
    result.toArray()
}

private func toPublicHighlight(sourceHash: String, value: CodeHighlight, revision: String): public_model.CodeHighlight {
    let spans = ArrayList<public_model.CodeSpan>()
    for (span in value.spans()) {
        spans.add(public_model.CodeSpan(span.startByte, span.endByte, codeKindName(span.kind)))
    }
    let state = match (value.state) {
        case CodeHighlightState.Complete => "complete"
        case CodeHighlightState.Partial => "partial"
        case CodeHighlightState.Plain => "plain"
    }
    public_model.CodeHighlight(value.language, sourceHash, value.byteLength,
        value.engineId, revision, state, value.reason, spans.toArray())
}

protected func highlightCode(source: String, language: String, backend: String,
    externalOptions!: ?HighlightExternalOptions = None,
    disabledReason!: ?String = None, witness!: Array<String> = []): CodeHighlight {
    let (engine, revision) = highlightEngine(language, backend)
    func plain(reason: String): CodeHighlight {
        CodeHighlight(source, language, [], CodeHighlightState.Plain, Some(reason),
            engineId: engine, engineRevision: revision)
    }
    if (source.size > MAX_HIGHLIGHT_BLOCK_BYTES) { return plain("resource-limit") }
    // A configured-off language outranks the backend vocabulary: the block is not
    // colored because the project said so, not because a backend was missing.
    if (let Some(reason) <- disabledReason) {
        if (!language.isEmpty()) {
            return plain(reason)
        }
    }
    try {
        if (backend == "builtin") {
            let (spans, state, reason) = if (language != "cangjie") { fenceHighlightSpans(source, language) }
                else if (witness.isEmpty()) { cangjieHighlightSpans(source) }
                else { cangjieSignatureHighlightSpans(source, witness) }
            return CodeHighlight(source, language, spans, state, reason,
                engineId: engine, engineRevision: revision)
        }
        if (backend == "external") {
            if (let Some(options) <- externalOptions) { return externalCodeHighlight(source, language, options) }
        }
        let reason = if (backend == "external") { "backend-unavailable" }
            else if (language.isEmpty()) { "no-language" } else { "unsupported" }
        plain(reason)
    } catch (_: Exception) {
        plain("invalid-spans")
    }
}
