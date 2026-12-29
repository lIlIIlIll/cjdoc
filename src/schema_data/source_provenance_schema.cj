package cjdoc.schema_data

import yjson.*

private let SOURCE_PROVENANCE_SCHEMA_TEMPLATE = ##"{
  "$schema": "https://json-schema.org/draft/2020-12/schema",
  "$id": "https://github.com/lIlIIlIll/cjdoc/blob/main/docs/schema/source-provenance.schema.json",
  "title": "cjdoc caller-pinned source receipt",
  "type": "object", "additionalProperties": false,
  "required": ["schemaVersion", "repository", "files"],
  "properties": {
    "schemaVersion": {"const": "cjdoc.source-provenance/1"},
    "files": {
      "type": "array", "maxItems": 100000,
      "items": {
        "type": "object", "additionalProperties": false, "required": ["path", "sha256"],
        "properties": {
          "path": {"$ref": "#/$defs/sourceRepositoryPath"},
          "sha256": {"type": "string", "pattern": "^[0-9a-f]{64}$"}
        }
      }
    }
  },
  "$defs": {}
}"##

// Existing receipt and artifact versions allow inference on known hosts.
// The custom-host branch still requires an explicit provider.
internal func publishedRepositorySchema(repository: JsonNode): JsonNode {
    repository.asObject().put("required", JsonNode.parse(##"["url","revision"]"##))
    repository
}

/** Strict receipt format; the trust pin is supplied independently by the caller. */
public func sourceProvenanceReceiptSchema(): String {
    let schema = JsonNode.parse(SOURCE_PROVENANCE_SCHEMA_TEMPLATE).asObject()
    let definitions = schema.get("$defs").getOrThrow().asObject()
    let frozen = JsonNode.parse(DOC_IR_V23_SCHEMA).asObject().get("$defs").getOrThrow().asObject()
    let repository = publishedRepositorySchema(frozen.get("repository").getOrThrow())
    repository.asObject().get("properties").getOrThrow().asObject().put("revision",
        JsonNode.parse(##"{"type":"string","pattern":"^[0-9a-f]{40}$","maxLength":40}"##))
    schema.get("properties").getOrThrow().asObject().put("repository", repository)
    definitions.put("sourceRepositoryPath", frozen.get("sourceRepositoryPath").getOrThrow())
    schema.toJson()
}
