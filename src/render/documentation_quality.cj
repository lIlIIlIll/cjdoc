package cjdoc.render

import cjdoc.render.html.RenderProjection
import cjdoc.render.codec.appendSearchJsonString
import cjdoc.render.foundation.{RenderTextBuffer, RenderArtifactStore}
import cjdoc.model.*
import cjdoc.quality.*

internal func appendDocumentationQualityArtifact(artifacts: RenderArtifactStore,
    documentation: DocumentationSet): Unit {
    let projection = RenderProjection(documentation)
    var meaningfulSymbols: Int64 = 0
    var parameters: Int64 = 0
    var meaningfulParameters: Int64 = 0
    let findings = RenderTextBuffer()
    var first = true
    // The Doc IR already carries the result of applying the project's lint
    // policy. Do not reconstruct disabled findings from source text.
    for (finding in documentation.diagnostics) {
        if (finding.code != "CJDOC3047" && finding.code != "CJDOC3048" && finding.code != "CJDOC3049") {
            continue
        }
        let symbolId = finding.symbolId.getOrDefault({ => "" })
        if (!projection.visibleIndex.contains(symbolId)) { continue }
        if (!first) { findings.append(",") }; first = false
        findings.append("{\"symbolId\": "); appendSearchJsonString(findings, symbolId)
        findings.append(", \"code\": "); appendSearchJsonString(findings, finding.code)
        findings.append(", \"message\": "); appendSearchJsonString(findings, finding.message)
        findings.append("}")
    }
    for (symbol in projection.visibleSymbols) {
        if (hasMeaningfulDocumentationSummary(symbol, documentation.project.name)) { meaningfulSymbols++ }
        for (parameter in symbol.parameters where !parameter.name.startsWith("_")) {
            parameters++
            if (let Some(value) <- parameter.documentation) {
                if (!value.trimAscii().isEmpty() && !trivialParameterDocumentation(parameter)) {
                    meaningfulParameters++
                }
            }
        }
    }
    let out = RenderTextBuffer()
    out.append("{\n  \"schemaVersion\": \"cjdoc.documentation-quality/1\",\n")
    out.append("  \"audience\": "); appendSearchJsonString(out, documentation.configuration.audience)
    out.append(",\n  \"assessment\": \"conservative-placeholder-heuristic\",\n")
    out.append("  \"symbols\": {\"total\": ${projection.visibleSymbols.size}, \"meaningful\": ${meaningfulSymbols}, \"percent\": ${coveragePercent(meaningfulSymbols, projection.visibleSymbols.size)}},\n")
    out.append("  \"parameters\": {\"total\": ${parameters}, \"meaningful\": ${meaningfulParameters}, \"percent\": ${coveragePercent(meaningfulParameters, parameters)}},\n")
    out.append("  \"findings\": [${findings.toString()}]\n}\n")
    let _ = artifacts.addText("coverage/quality.json", "application/json", out.toString())
}
