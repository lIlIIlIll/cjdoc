protected package cjdoc.cli

import cjdoc.model.{ApiContractSnapshot, ApiDiffReport}
import cjdoc.query.{QueryExecution, QUERY_DEFAULT_BYTES, QUERY_MAX_BYTES, queryString}
import cjdoc.render.{DocumentationReadSnapshot, RenderResourceLimitException,
    apiContractSnapshotForDocumentation, encodeApiDiffReport}
import cjdoc.render.agent.{agentTruncate, readingResource, readingResourceCount}
import std.collection.*
import std.convert.Parsable
import yjson.*
import yjson_algorithms.JsonSchema

internal let MCP_DIFF_INPUT = """
{
  "type":"object", "additionalProperties":false,
  "required":["baselineSnapshotId","currentSnapshotId"],
  "properties":{
    "baselineSnapshotId":{"type":"string","minLength":1},
    "currentSnapshotId":{"type":"string","minLength":1},
    "maxBytes":{"type":"integer","minimum":1024,"maximum":${QUERY_MAX_BYTES},"default":${QUERY_DEFAULT_BYTES}}
  }
}
"""

private let DIFF_INPUT_SCHEMA = JsonSchema.parse(MCP_DIFF_INPUT)
private let RESOURCE_PREFIX = "cjdoc://snapshot/"
private let RESOURCE_PAGE_SIZE: Int64 = 32

internal class McpResourceError <: Exception {
    let code: Int64

    init(message: String, code!: Int64 = -32602) {
        super(message)
        this.code = code
    }
}

private func resourceOffset(text: String): Int64 {
    if (text.isEmpty() || text.size > 10) { throw McpResourceError("Invalid resource offset.") }
    let offset = try { Int64.parse(text) } catch (_: Exception) { -1 }
    if (offset < 0 || offset.toString() != text) { throw McpResourceError("Invalid resource offset.") }
    offset
}

private func contentLimit(params: JsonObject): Int64 {
    if (let Some(node) <- params.get("maxBytes")) {
        let limit = try { node.asInt64() } catch (_: Exception) { -1 }
        if (limit < 1024 || limit > QUERY_MAX_BYTES) {
            throw McpResourceError("maxBytes must be an integer in 1024..${QUERY_MAX_BYTES}.")
        }
        return limit
    }
    QUERY_DEFAULT_BYTES
}

private func intactContent(text: String, limit: Int64): String {
    if (text.size > limit) {
        throw McpResourceError("budget_exceeded: requires ${text.size} UTF-8 bytes; maxBytes is ${limit}.",
            code: -32000)
    }
    text
}

// No path resolver: URIs are exact keys into the publication projections already
// loaded for query. Duplicate manifests share a single reading identity.
internal class McpCatalog {
    private let snapshots: ArrayList<DocumentationReadSnapshot>
    private let cursorPrefix: String
    let touchedShards: Bool
    private let compare: (ApiContractSnapshot, ApiContractSnapshot) -> ApiDiffReport

    init(execution: QueryExecution, compare: (ApiContractSnapshot, ApiContractSnapshot) -> ApiDiffReport) {
        snapshots = execution.readingSnapshots()
        cursorPrefix = "cjdoc.resources/1:${execution.catalogIdentity}:"
        touchedShards = execution.isTouchedShards
        this.compare = compare
    }

    private func snapshot(id: String): DocumentationReadSnapshot {
        for (item in snapshots where item.snapshotId == id) { return item }
        throw McpResourceError("Snapshot is not loaded.", code: -32002)
    }

    func resources(method: String, params: JsonObject): JsonObject {
        for (index in 0..params.size()) {
            let key = params.nameAt(index)
            if (key == "_meta" && params.valueAt(index).kind() == JsonKind.Object) { continue }
            if (method == "resources/read" && (key == "uri" || key == "maxBytes")) { continue }
            if (method == "resources/list" && key == "cursor") { continue }
            throw McpResourceError("Unexpected resource parameter.")
        }
        if (method == "resources/read") {
            if (touchedShards) {
                throw McpResourceError("resources/read is not supported under touched_shards verification scope.")
            }
            return readResource(queryString(params, "uri"), contentLimit(params))
        }
        if (method == "resources/templates/list") {
            let result = JsonNode.object()
            result.put("resourceTemplates", JsonNode.array())
            return result
        }
        var offset: Int64 = 0
        if (params.contains("cursor")) {
            let cursor = queryString(params, "cursor")
            if (!cursor.startsWith(cursorPrefix)) { throw McpResourceError("Unknown resources/list cursor.") }
            offset = resourceOffset(cursor[cursorPrefix.size..])
            if (offset == 0 || offset % RESOURCE_PAGE_SIZE != 0) {
                throw McpResourceError("Invalid resources/list page.")
            }
        }
        listResources(offset)
    }

    private func listResources(offset: Int64): JsonObject {
        let result = JsonNode.object()
        let resources = JsonNode.array()
        result.put("resources", resources)
        var skip = offset
        for (item in snapshots) {
            let count = readingResourceCount(item)
            if (skip >= count) { skip -= count; continue }
            for (ordinal in skip..count) {
                if (resources.size() == RESOURCE_PAGE_SIZE) {
                    result.put("nextCursor", JsonNode.string(cursorPrefix + (offset + RESOURCE_PAGE_SIZE).toString()))
                    return result
                }
                let (kind, name, _) = readingResource(item, ordinal)
                let entry = JsonNode.object()
                entry.put("uri", JsonNode.string("${RESOURCE_PREFIX}${item.snapshotId}/${kind}/${ordinal}"))
                entry.put("name", JsonNode.string(agentTruncate(name, 512)))
                entry.put("mimeType", JsonNode.string("text/markdown"))
                entry.put("description", JsonNode.string("${agentTruncate(item.publicationRevision, 512)} (${item.locale})"))
                resources.add(entry)
            }
            skip = 0
        }
        if (resources.size() == 0) { throw McpResourceError("Resource cursor outside this catalog.") }
        result
    }

    private func readResource(uri: String, limit: Int64): JsonObject {
        if (!uri.startsWith(RESOURCE_PREFIX) || uri.size > 160) { throw McpResourceError("Invalid cjdoc URI.") }
        let fields = uri[RESOURCE_PREFIX.size..].split("/")
        if (fields.size != 3 || !["project", "guides", "packages", "symbols"].contains(fields[1])) {
            throw McpResourceError("Invalid cjdoc URI.")
        }
        let ordinal = resourceOffset(fields[2])
        let item = snapshot(fields[0])
        if (ordinal >= readingResourceCount(item)) { throw McpResourceError("Resource not found.", code: -32002) }
        let (kind, _, render) = readingResource(item, ordinal)
        if (uri != "${RESOURCE_PREFIX}${item.snapshotId}/${kind}/${ordinal}") {
            throw McpResourceError("Resource not found.", code: -32002)
        }
        let text = try { intactContent(render(), limit) } catch (_: RenderResourceLimitException) {
            throw McpResourceError("Resource exceeds the renderer limit.", code: -32000)
        }
        let content = JsonNode.object()
        content.put("uri", JsonNode.string(uri))
        content.put("mimeType", JsonNode.string("text/markdown"))
        content.put("text", JsonNode.string(text))
        let contents = JsonNode.array()
        contents.add(content)
        let result = JsonNode.object()
        result.put("contents", contents)
        result
    }

    func diff(arguments: JsonObject): String {
        if (touchedShards) {
            throw McpResourceError("diff_api is not supported under touched_shards verification scope.")
        }
        if (!DIFF_INPUT_SCHEMA.validate(arguments).isEmpty()) {
            throw McpResourceError("Expected baselineSnapshotId, currentSnapshotId and optional maxBytes.")
        }
        let limit = contentLimit(arguments)
        let baseline = snapshot(queryString(arguments, "baselineSnapshotId"))
        let current = snapshot(queryString(arguments, "currentSnapshotId"))
        try {
            let report = compare(apiContractSnapshotForDocumentation(baseline.documentation),
                apiContractSnapshotForDocumentation(current.documentation))
            intactContent(encodeApiDiffReport(report), limit)
        } catch (error: IllegalArgumentException) {
            throw McpResourceError(error.message)
        } catch (_: RenderResourceLimitException) {
            throw McpResourceError("API diff exceeds the renderer limit.")
        }
    }
}
