package cjdoc.schema_data

import yjson.*

// Exact Doc IR v23 bundle schemas; CLI publishes these unmodified.
public let DOC_IR_V23_COMMON_SCHEMA = ##"{
  "$schema": "https://json-schema.org/draft/2020-12/schema",
  "$id": "https://github.com/lIlIIlIll/cjdoc/blob/main/docs/schema/doc-ir-v23-common.schema.json",
  "title": "cjdoc Doc IR v23 Common Definitions",
  "$defs": {
    "semanticState": { "enum": ["resolved", "partial", "unavailable", "ambiguous"] },
    "nullableString": { "type": ["string", "null"] },
    "stringArray": { "type": "array", "items": { "type": "string" } },
    "moduleId": { "type": "string", "pattern": "^cjdoc:module:v1:.+$" },
    "nullableModuleId": { "anyOf": [{ "$ref": "#/$defs/moduleId" }, { "type": "null" }] },
    "symbolId": { "type": "string", "pattern": "^cjdoc:v2:.+$" },
    "nullableSymbolId": { "anyOf": [{ "$ref": "#/$defs/symbolId" }, { "type": "null" }] },
    "sha256Digest": { "type": "string", "pattern": "^sha256:[0-9a-f]{64}$" },
    "nullableSha256Digest": { "anyOf": [{ "$ref": "#/$defs/sha256Digest" }, { "type": "null" }] },
    "documentationLanguage": {
      "type": "string",
      "maxLength": 64,
      "pattern": "^(?:(?:[a-z]{2,3}(?:-[a-z]{3}){0,3}|[a-z]{4,8})(?:-[A-Z][a-z]{3})?(?:-(?:[A-Z]{2}|[0-9]{3}))?(?:-(?:[a-z0-9]{5,8}|[0-9][a-z0-9]{3}))*(?:-[a-wy-z0-9](?:-[a-z0-9]{2,8})+)*(?:-x(?:-[a-z0-9]{1,8})+)?|x(?:-[a-z0-9]{1,8})+|en-GB-oed|sgn-(?:BE-FR|BE-NL|CH-DE)|i-(?:ami|bnn|default|enochian|hak|klingon|lux|mingo|navajo|pwn|tao|tay|tsu))$"
    },
    "nullableDocumentationLanguage": { "anyOf": [{ "$ref": "#/$defs/documentationLanguage" }, { "type": "null" }] },
    "shardLanguageBucket": { "anyOf": [{ "$ref": "#/$defs/documentationLanguage" }, { "const": "_base" }] },
    "nullableAuthorEntryId": { "anyOf": [{ "type": "string", "pattern": "^[a-z][a-z0-9_-]{0,63}$" }, { "type": "null" }] },
    "portablePath": {
      "type": "string",
      "minLength": 1,
      "maxLength": 1024,
      "pattern": "^[^/]+(?:/[^/]+)*$",
      "not": { "anyOf": [{ "pattern": "\\\\" }, { "pattern": "(^|/)[.]{1,2}(/|$)" }, { "pattern": "[\\u0000-\\u001f\\u007f]" }] }
    },
    "compactRange": {
      "type": "string",
      "pattern": "^[0-9]+:[1-9][0-9]*:[1-9][0-9]*:[0-9]+-[1-9][0-9]*:[1-9][0-9]*:[0-9]+$"
    },
    "nullableCompactRange": { "anyOf": [{ "$ref": "#/$defs/compactRange" }, { "type": "null" }] },
    "repository": {
      "type": "object",
      "additionalProperties": false,
      "required": ["url", "revision", "provider"],
      "properties": {
        "url": {
          "type": "string",
          "pattern": "^https://(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?[.])+[a-z](?:[a-z0-9-]{0,61}[a-z0-9])?(?:/[A-Za-z0-9._-]+){2,}$",
          "not": { "anyOf": [{ "pattern": "^https://[^/]{254}" }, { "pattern": "/[.]{1,2}(/|$)" }, { "pattern": "[\\u0000-\\u001f\\u007f]" }] }
        },
        "provider": { "enum": ["github", "gitcode", "gitlab", "gitea", "gitee"] },
        "revision": {
          "type": "string",
          "minLength": 1,
          "not": { "anyOf": [{ "pattern": "(^|/)[.]{1,2}(/|$)" }, { "pattern": "[\\u0000-\\u0020\\u007f]" }] }
        }
      },
      "oneOf": [
        { "properties": { "url": { "pattern": "^https://github[.]com/" }, "provider": { "const": "github" } } },
        { "properties": { "url": { "pattern": "^https://gitcode[.]com/" }, "provider": { "const": "gitcode" } } },
        { "properties": { "url": { "pattern": "^https://gitlab[.]com/" }, "provider": { "const": "gitlab" } } },
        { "properties": { "url": { "pattern": "^https://gitea[.]com/" }, "provider": { "const": "gitea" } } },
        { "properties": { "url": { "pattern": "^https://gitee[.]com/" }, "provider": { "const": "gitee" } } },
        { "required": ["provider"], "properties": { "url": { "not": { "pattern": "^https://(github|gitcode|gitlab|gitea|gitee)[.]com/" } } } }
      ],
      "if": {
        "anyOf": [
          { "properties": { "url": { "pattern": "^https://gitlab[.]com/" } } },
          { "required": ["provider"], "properties": { "provider": { "const": "gitlab" } } }
        ]
      },
      "then": { "properties": { "url": { "not": { "pattern": "/-(/|$)" } } } },
      "else": { "properties": { "url": { "pattern": "^https://[^/]+/[^/]+/[^/]+$" } } }
    },
    "sourceProvenanceState": { "enum": ["verified", "declared", "unavailable", "ambiguous"] },
    "sourceProvenanceReason": {
      "enum": [
        "receipt_matched", "legacy_project_repository", "no_registration",
        "no_project_repository", "missing_receipt", "unpinned_receipt",
        "receipt_unavailable", "invalid_receipt", "receipt_pin_mismatch",
        "receipt_repository_mismatch", "missing_file_record", "digest_mismatch",
        "conflicting_registration", "path_escape", "invalid_range",
        "capture_unavailable", "resource_limit"
      ]
    },
    "sourceProvenance": {
      "type": "object",
      "additionalProperties": false,
      "required": ["state", "reason", "repository", "repositoryPath", "sourceDigest", "normalizedDigest", "evidenceIdentity", "evidenceKind"],
      "properties": {
        "state": { "$ref": "#/$defs/sourceProvenanceState" },
        "reason": { "$ref": "#/$defs/sourceProvenanceReason" },
        "repository": { "anyOf": [{ "$ref": "#/$defs/repository" }, { "type": "null" }] },
        "repositoryPath": { "anyOf": [{ "$ref": "#/$defs/portablePath" }, { "type": "null" }] },
        "sourceDigest": { "$ref": "#/$defs/nullableSha256Digest" },
        "normalizedDigest": { "$ref": "#/$defs/nullableSha256Digest" },
        "evidenceIdentity": { "$ref": "#/$defs/nullableSha256Digest" },
        "evidenceKind": { "enum": ["caller_pinned_receipt", "none"] }
      },
      "allOf": [
        {
          "if": { "properties": { "state": { "const": "verified" } } },
          "then": {
            "properties": {
              "reason": { "const": "receipt_matched" },
              "repository": { "allOf": [{ "$ref": "#/$defs/repository" }, { "properties": { "revision": { "pattern": "^[0-9a-f]{40}$" } } }] },
              "repositoryPath": { "$ref": "#/$defs/portablePath" },
              "sourceDigest": { "$ref": "#/$defs/sha256Digest" },
              "normalizedDigest": { "$ref": "#/$defs/sha256Digest" },
              "evidenceIdentity": { "$ref": "#/$defs/sha256Digest" },
              "evidenceKind": { "const": "caller_pinned_receipt" }
            }
          }
        },
        {
          "if": { "properties": { "state": { "const": "declared" } } },
          "then": {
            "properties": {
              "reason": { "const": "legacy_project_repository" },
              "repository": { "$ref": "#/$defs/repository" },
              "repositoryPath": { "$ref": "#/$defs/portablePath" },
              "sourceDigest": { "type": "null" },
              "normalizedDigest": { "type": "null" },
              "evidenceIdentity": { "type": "null" },
              "evidenceKind": { "const": "none" }
            }
          }
        },
        {
          "if": { "properties": { "state": { "enum": ["unavailable", "ambiguous"] } } },
          "then": {
            "properties": {
              "repository": { "type": "null" },
              "repositoryPath": { "type": "null" },
              "evidenceIdentity": { "type": "null" },
              "evidenceKind": { "const": "none" },
              "reason": { "not": { "enum": ["receipt_matched", "legacy_project_repository"] } }
            }
          }
        },
        {
          "if": { "properties": { "state": { "const": "ambiguous" } } },
          "then": { "properties": { "reason": { "const": "conflicting_registration" } } },
          "else": { "properties": { "reason": { "not": { "const": "conflicting_registration" } } } }
        }
      ]
    },
    "contextFreeNavigationFailure": {
      "type": "array",
      "minItems": 2,
      "maxItems": 2,
      "prefixItems": [
        { "enum": ["unresolved", "ambiguous", "unavailable"] },
        { "type": "string", "minLength": 1 }
      ],
      "items": false
    },
    "contextualTypeNavigation": {
      "type": "object",
      "additionalProperties": false,
      "not": {
        "properties": {
          "state": { "enum": ["unresolved", "ambiguous", "unavailable"] },
          "matchLevel": { "const": "none" },
          "dependencyInstanceId": { "const": "" },
          "documentSetId": { "const": "" },
          "indexIdentity": { "const": "" },
          "symbolKey": { "const": "" },
          "url": { "const": "" },
          "apiIdentity": { "const": "" },
          "language": { "const": "" }
        }
      },
      "required": [
        "state", "matchLevel", "reason", "dependencyInstanceId", "documentSetId",
        "indexIdentity", "symbolKey", "url", "apiIdentity", "language"
      ],
      "properties": {
        "state": { "enum": ["resolved", "unresolved", "ambiguous", "unavailable"] },
        "matchLevel": { "enum": ["exact", "compatible", "manual", "none"] },
        "reason": { "type": "string", "minLength": 1 },
        "dependencyInstanceId": { "type": "string" },
        "documentSetId": { "type": "string" },
        "indexIdentity": { "type": "string" },
        "symbolKey": { "type": "string" },
        "url": { "type": "string" },
        "apiIdentity": { "type": "string" },
        "language": { "type": "string" }
      },
      "allOf": [
        {
          "if": { "properties": { "state": { "const": "resolved" } } },
          "then": { "properties": { "url": { "minLength": 1 }, "matchLevel": { "enum": ["exact", "compatible", "manual"] } } },
          "else": { "properties": { "url": { "const": "" } } }
        }
      ]
    },
    "typeNavigation": {
      "oneOf": [
        { "$ref": "#/$defs/contextFreeNavigationFailure" },
        { "$ref": "#/$defs/contextualTypeNavigation" }
      ]
    },
    "nullableTypeNavigation": { "anyOf": [{ "$ref": "#/$defs/typeNavigation" }, { "type": "null" }] },
    "capabilities": {
      "type": "object",
      "additionalProperties": false,
      "required": ["sourceBinding", "ownership", "visibility", "canonicalTypes", "canonicalSignatures", "relationships", "annotations"],
      "properties": {
        "sourceBinding": { "type": "boolean" },
        "ownership": { "type": "boolean" },
        "visibility": { "type": "boolean" },
        "canonicalTypes": { "type": "boolean" },
        "canonicalSignatures": { "type": "boolean" },
        "relationships": { "type": "boolean" },
        "annotations": { "type": "boolean" }
      }
    },
    "annotation": {
      "type": "object",
      "additionalProperties": false,
      "required": ["spelling", "provenance", "provider"],
      "properties": {
        "spelling": { "type": "string", "minLength": 1 },
        "provenance": { "enum": ["source", "provider"] },
        "provider": { "$ref": "#/$defs/nullableString" }
      },
      "allOf": [
        {
          "if": { "properties": { "provenance": { "const": "source" } } },
          "then": { "properties": { "provider": { "type": "null" } } },
          "else": { "properties": { "provider": { "type": "string", "minLength": 1 } } }
        }
      ]
    },
    "origin": {
      "anyOf": [
        { "const": "source" },
        {
          "type": "object",
          "additionalProperties": false,
          "required": ["kind", "macroSymbolId"],
          "properties": {
            "kind": { "type": "string", "minLength": 1 },
            "macroSymbolId": { "$ref": "#/$defs/nullableSymbolId" }
          }
        }
      ]
    },
    "semanticInfo": {
      "type": "object",
      "additionalProperties": false,
      "required": ["state", "provider", "canonicalSignature"],
      "properties": {
        "state": { "$ref": "#/$defs/semanticState" },
        "provider": { "type": "string", "minLength": 1 },
        "canonicalSignature": { "anyOf": [{ "type": "string", "minLength": 1, "pattern": "\\S" }, { "type": "null" }] }
      }
    },
    "codeHighlight": {
      "type": "object",
      "additionalProperties": false,
      "required": ["language", "sourceHash", "byteLength", "engineId", "engineRevision", "state", "reason", "spans"],
      "properties": {
        "language": { "type": "string" },
        "sourceHash": { "type": "string", "pattern": "^[0-9a-f]{64}$" },
        "byteLength": { "type": "integer", "minimum": 0 },
        "engineId": { "type": "string", "minLength": 1 },
        "engineRevision": { "type": "string", "minLength": 1 },
        "state": { "enum": ["complete", "partial", "plain"] },
        "reason": { "type": ["string", "null"], "enum": ["disabled", "no-language", "unsupported", "missing-metadata", "backend-unavailable", "invalid-spans", "resource-limit", "lexer-failed", "unterminated-token", null] },
        "spans": {
          "type": "array",
          "maxItems": 65536,
          "items": {
            "type": "object",
            "additionalProperties": false,
            "required": ["startByte", "endByte", "kind"],
            "properties": {
              "startByte": { "type": "integer", "minimum": 0 },
              "endByte": { "type": "integer", "minimum": 1 },
              "kind": { "enum": ["keyword", "type", "string", "number", "literal", "comment", "operator", "punctuation", "function", "property", "meta"] }
            }
          }
        }
      }
    },
    "indexedTypeRef": {
      "type": "object",
      "additionalProperties": false,
      "required": ["kind", "spelling", "nullable", "argumentIds", "semanticState", "semanticCanonical", "semanticProvider", "navigation"],
      "properties": {
        "kind": { "type": "string", "minLength": 1 },
        "spelling": { "type": "string" },
        "nullable": { "type": "boolean" },
        "argumentIds": { "type": "array", "maxItems": 64, "items": { "type": "integer", "minimum": 0 } },
        "semanticState": { "$ref": "#/$defs/semanticState" },
        "semanticCanonical": { "anyOf": [{ "type": "string", "minLength": 1, "pattern": "\\S" }, { "type": "null" }] },
        "semanticProvider": { "anyOf": [{ "type": "string", "minLength": 1 }, { "type": "null" }] },
        "navigation": { "$ref": "#/$defs/nullableTypeNavigation" }
      },
      "allOf": [
        {
          "if": { "properties": { "semanticState": { "const": "unavailable" } } },
          "then": { "properties": { "semanticCanonical": { "type": "null" }, "semanticProvider": { "type": "null" } } },
          "else": { "properties": { "semanticProvider": { "type": "string", "minLength": 1 } } }
        },
        {
          "if": { "properties": { "semanticState": { "const": "resolved" } } },
          "then": { "properties": { "semanticCanonical": { "type": "string", "minLength": 1 } } }
        }
      ]
    },
    "admonitionMetadata": {
      "type": "object", "additionalProperties": false, "required": ["level"],
      "properties": { "level": { "enum": ["note", "warning", "danger"] } }
    },
    "admonitionDocumentShape": {
      "properties": {
        "children": {
          "minItems": 1, "maxItems": 1,
          "items": { "properties": { "kind": { "const": "admonition" } } }
        }
      }
    },
    "headingMetadata": {
      "type": "object", "additionalProperties": false, "required": ["level"],
      "properties": { "level": { "type": "integer", "minimum": 1, "maximum": 6 } }
    },
    "listMetadata": {
      "type": "object", "additionalProperties": false, "required": ["listKind", "start", "delimiter", "tight"],
      "properties": {
        "listKind": { "enum": ["bullet", "ordered"] },
        "start": { "type": "integer", "minimum": 0, "maximum": 999999999 },
        "delimiter": { "enum": ["period", "parenthesis", "none"] },
        "tight": { "type": "boolean" }
      },
      "allOf": [
        { "if": { "properties": { "listKind": { "const": "bullet" } } }, "then": { "properties": { "start": { "const": 0 }, "delimiter": { "const": "none" } } } },
        { "if": { "properties": { "listKind": { "const": "ordered" } } }, "then": { "properties": { "start": { "minimum": 1, "maximum": 999999999 }, "delimiter": { "enum": ["period", "parenthesis"] } } } }
      ]
    },
    "listItemMetadata": {
      "type": "object", "additionalProperties": false, "required": ["taskState"],
      "properties": { "taskState": { "enum": ["notTask", "checked", "unchecked"] } }
    },
    "codeBlockMetadata": {
      "type": "object", "additionalProperties": false,
      "required": ["codeKind", "fenceCharacter", "fenceLength", "infoRaw", "language", "attributesRaw"],
      "properties": {
        "codeKind": { "enum": ["indented", "fenced"] },
        "fenceCharacter": { "type": ["string", "null"], "enum": ["`", "~", null] },
        "fenceLength": { "type": "integer", "minimum": 0, "maximum": 1024 },
        "infoRaw": { "type": "string", "not": { "pattern": "[\\r\\n]" } },
        "language": { "type": "string" },
        "attributesRaw": { "type": "string" },
        "codeHighlight": { "$ref": "#/$defs/codeHighlight" }
      },
      "allOf": [
        { "if": { "properties": { "codeKind": { "const": "indented" } } }, "then": { "properties": { "fenceCharacter": { "type": "null" }, "fenceLength": { "const": 0 } } } },
        { "if": { "properties": { "codeKind": { "const": "fenced" } } }, "then": { "properties": { "fenceCharacter": { "enum": ["`", "~"] }, "fenceLength": { "minimum": 3, "maximum": 1024 } } } }
      ]
    },
    "tableMetadata": {
      "type": "object", "additionalProperties": false, "required": ["alignments"],
      "properties": { "alignments": { "type": "array", "items": { "enum": ["none", "left", "center", "right"] } } }
    },
    "tableRowMetadata": {
      "type": "object", "additionalProperties": false, "required": ["header"],
      "properties": { "header": { "type": "boolean" } }
    },
    "tableCellMetadata": {
      "type": "object", "additionalProperties": false, "required": ["alignment"],
      "properties": { "alignment": { "enum": ["none", "left", "center", "right"] } }
    },
    "semanticLinkMetadata": {
      "type": "object", "additionalProperties": false,
      "required": ["target", "state", "targetSymbolId", "externalUrl", "semanticNavigation"],
      "properties": {
        "target": { "type": "string", "minLength": 1 },
        "state": { "enum": ["resolved", "unresolved", "ambiguous", "unavailable"] },
        "targetSymbolId": { "$ref": "#/$defs/nullableSymbolId" },
        "externalUrl": { "$ref": "#/$defs/nullableString" },
        "semanticNavigation": { "$ref": "#/$defs/nullableTypeNavigation" }
      }
    },
    "markdownChildNode": {
      "allOf": [{ "$ref": "#/$defs/markdownNode" }, { "properties": { "kind": { "not": { "const": "document" } } } }]
    },
    "markdownNonAdmonitionNode": {
      "allOf": [{ "$ref": "#/$defs/markdownNode" }, { "properties": { "kind": { "not": { "enum": ["document", "admonition"] } } } }]
    },
    "markdownNode": {
      "type": "object",
      "additionalProperties": false,
      "required": ["kind", "literal", "source", "metadata", "children"],
      "properties": {
        "kind": {
          "enum": [
            "document", "block_quote", "list", "list_item", "paragraph", "heading",
            "thematic_break", "code_block", "html_block", "table", "table_row", "table_cell",
            "custom_block", "text", "soft_break", "hard_break", "code_span", "emphasis",
            "strong", "strikethrough", "link", "image", "html_inline", "custom_inline",
            "semantic_link", "admonition"
          ]
        },
        "literal": { "type": "string" },
        "source": { "$ref": "#/$defs/nullableCompactRange" },
        "metadata": {
          "anyOf": [
            { "type": "null" },
            { "$ref": "#/$defs/admonitionMetadata" },
            { "$ref": "#/$defs/headingMetadata" },
            { "$ref": "#/$defs/listMetadata" },
            { "$ref": "#/$defs/listItemMetadata" },
            { "$ref": "#/$defs/codeBlockMetadata" },
            { "$ref": "#/$defs/tableMetadata" },
            { "$ref": "#/$defs/tableRowMetadata" },
            { "$ref": "#/$defs/tableCellMetadata" },
            { "$ref": "#/$defs/semanticLinkMetadata" }
          ]
        },
        "children": { "type": "array", "maxItems": 32767 }
      },
      "allOf": [
        {
          "if": { "properties": { "kind": { "const": "document" } } },
          "then": { "properties": { "children": { "items": { "$ref": "#/$defs/markdownChildNode" } } } },
          "else": { "properties": { "children": { "items": { "$ref": "#/$defs/markdownNonAdmonitionNode" } } } }
        },
        {
          "if": { "properties": { "kind": { "const": "admonition" } } },
          "then": {
            "properties": {
              "literal": { "const": "" },
              "metadata": { "$ref": "#/$defs/admonitionMetadata" },
              "children": {
                "minItems": 1,
                "items": {
                  "properties": {
                    "kind": { "enum": ["block_quote", "list", "paragraph", "heading", "thematic_break", "code_block", "html_block", "table", "custom_block"] }
                  }
                }
              }
            }
          }
        },
        { "if": { "properties": { "kind": { "const": "heading" } } }, "then": { "properties": { "metadata": { "anyOf": [{ "type": "null" }, { "$ref": "#/$defs/headingMetadata" }] } } } },
        { "if": { "properties": { "kind": { "const": "list" } } }, "then": { "properties": { "metadata": { "anyOf": [{ "type": "null" }, { "$ref": "#/$defs/listMetadata" }] } } } },
        { "if": { "properties": { "kind": { "const": "list_item" } } }, "then": { "properties": { "metadata": { "anyOf": [{ "type": "null" }, { "$ref": "#/$defs/listItemMetadata" }] } } } },
        { "if": { "properties": { "kind": { "const": "code_block" } } }, "then": { "properties": { "metadata": { "anyOf": [{ "type": "null" }, { "$ref": "#/$defs/codeBlockMetadata" }] } } } },
        { "if": { "properties": { "kind": { "const": "table" } } }, "then": { "properties": { "metadata": { "anyOf": [{ "type": "null" }, { "$ref": "#/$defs/tableMetadata" }] } } } },
        { "if": { "properties": { "kind": { "const": "table_row" } } }, "then": { "properties": { "metadata": { "anyOf": [{ "type": "null" }, { "$ref": "#/$defs/tableRowMetadata" }] } } } },
        { "if": { "properties": { "kind": { "const": "table_cell" } } }, "then": { "properties": { "metadata": { "anyOf": [{ "type": "null" }, { "$ref": "#/$defs/tableCellMetadata" }] } } } },
        {
          "if": { "properties": { "kind": { "enum": ["document", "block_quote", "paragraph", "thematic_break", "html_block", "custom_block", "text", "soft_break", "hard_break", "code_span", "emphasis", "strong", "strikethrough", "link", "image", "html_inline", "custom_inline"] } } },
          "then": { "properties": { "metadata": { "type": "null" } } }
        },
        { "if": { "properties": { "kind": { "const": "semantic_link" } } }, "then": { "properties": { "metadata": { "$ref": "#/$defs/semanticLinkMetadata" } } } }
      ]
    },
    "markdownDocument": {
      "allOf": [{ "$ref": "#/$defs/markdownNode" }, { "properties": { "kind": { "const": "document" } } }]
    },
    "tag": {
      "type": "object",
      "additionalProperties": false,
      "required": ["name", "subject", "description", "referenceState", "targetSymbolId", "navigation", "entryId", "source"],
      "properties": {
        "name": { "type": "string", "minLength": 1 },
        "subject": { "type": "string" },
        "description": { "type": "string" },
        "referenceState": { "$ref": "#/$defs/semanticState" },
        "targetSymbolId": { "$ref": "#/$defs/nullableSymbolId" },
        "directives": { "type": "string" },
        "exampleMarkdown": { "$ref": "#/$defs/markdownDocument" },
        "contentLanguage": { "$ref": "#/$defs/nullableDocumentationLanguage" },
        "translationState": { "enum": ["complete", "fallback", "empty-fallback", "conflict-fallback", "empty", "conflict", "missing", "unknown", "unpaired"] },
        "fieldId": { "type": "string" },
        "descriptionMarkdown": { "$ref": "#/$defs/markdownDocument" },
        "entryId": { "$ref": "#/$defs/nullableAuthorEntryId" },
        "source": { "$ref": "#/$defs/nullableCompactRange" },
        "navigation": { "$ref": "#/$defs/nullableTypeNavigation" }
      },
      "allOf": [
        {
          "if": { "properties": { "name": { "enum": ["note", "warning", "danger"] } } },
          "then": {
            "required": ["descriptionMarkdown", "fieldId", "translationState"],
            "properties": { "descriptionMarkdown": { "$ref": "#/$defs/admonitionDocumentShape" } },
            "allOf": [
              {
                "if": { "properties": { "fieldId": { "const": "" } } },
                "then": { "properties": { "translationState": { "const": "unpaired" } } },
                "else": { "properties": { "entryId": { "type": "string" } } }
              }
            ]
          }
        }
      ]
    },
    "documentationText": {
      "type": "object",
      "additionalProperties": false,
      "required": [
        "ordinal", "fieldId", "kind", "subject", "language", "text", "markdown", "source",
        "state", "referenceState", "targetSymbolId", "directives", "navigation",
        "entryId", "baseTextDigest"
      ],
      "properties": {
        "ordinal": { "type": "integer", "minimum": 0 },
        "fieldId": { "type": "string" },
        "kind": { "type": "string" },
        "subject": { "type": "string" },
        "language": { "$ref": "#/$defs/nullableDocumentationLanguage" },
        "text": { "type": "string" },
        "markdown": { "$ref": "#/$defs/markdownDocument" },
        "source": { "$ref": "#/$defs/nullableCompactRange" },
        "state": { "enum": ["valid", "empty", "conflict", "unpaired", "invalid"] },
        "referenceState": { "$ref": "#/$defs/semanticState" },
        "targetSymbolId": { "$ref": "#/$defs/nullableSymbolId" },
        "directives": { "type": "string" },
        "entryId": { "$ref": "#/$defs/nullableAuthorEntryId" },
        "navigation": { "$ref": "#/$defs/nullableTypeNavigation" },
        "baseTextDigest": { "$ref": "#/$defs/nullableSha256Digest" }
      },
      "allOf": [
        {
          "if": { "properties": { "kind": { "enum": ["note", "warning", "danger"] } } },
          "then": {
            "allOf": [
              { "properties": { "state": { "enum": ["valid", "empty", "unpaired", "invalid"] } } },
              {
                "if": { "properties": { "state": { "enum": ["valid", "unpaired"] } } },
                "then": { "properties": { "markdown": { "$ref": "#/$defs/admonitionDocumentShape" } } },
                "else": { "properties": { "markdown": { "properties": { "children": { "maxItems": 0 } } } } }
              },
              {
                "if": { "properties": { "state": { "enum": ["unpaired", "invalid"] } } },
                "then": { "properties": { "fieldId": { "const": "" } } },
                "else": { "properties": { "entryId": { "type": "string" } } }
              }
            ]
          }
        },
        {
          "if": { "properties": { "state": { "enum": ["valid", "empty", "conflict"] } } },
          "then": { "properties": { "fieldId": { "minLength": 1 } } }
        },
        {
          "if": { "properties": { "referenceState": { "const": "resolved" } } },
          "then": { "properties": { "targetSymbolId": { "$ref": "#/$defs/symbolId" } } }
        },
        {
          "if": { "properties": { "kind": { "enum": ["see", "throws"] }, "referenceState": { "not": { "const": "resolved" } } } },
          "then": { "properties": { "targetSymbolId": { "type": "null" } } }
        }
      ]
    },
    "metadataTitleText": { "type": "string", "minLength": 1, "maxLength": 256 },
    "documentationTitle": {
      "type": "object", "additionalProperties": false, "required": ["language", "title"],
      "properties": {
        "language": { "$ref": "#/$defs/documentationLanguage" },
        "title": { "$ref": "#/$defs/metadataTitleText" }
      }
    }
  }
}
"##

public let DOC_IR_V23_MANIFEST_SCHEMA = ##"{
  "$schema": "https://json-schema.org/draft/2020-12/schema",
  "$id": "https://github.com/lIlIIlIll/cjdoc/blob/main/docs/schema/doc-ir-v23-manifest.schema.json",
  "title": "cjdoc Doc IR v23 Manifest",
  "type": "object",
  "additionalProperties": false,
  "required": [
    "schemaVersion", "generator", "status", "apiCollectionState", "documentationRevision",
    "project", "configuration", "providers", "shardingPolicy", "budgets", "summary",
    "languages", "shards", "extensions"
  ],
  "properties": {
    "schemaVersion": { "const": "cjdoc.doc-ir-manifest/23" },
    "generator": {
      "type": "object", "additionalProperties": false,
      "required": ["name", "version", "toolchain"],
      "properties": {
        "name": { "const": "cjdoc" },
        "version": { "type": "string", "minLength": 1 },
        "toolchain": { "type": "string" }
      }
    },
    "status": { "enum": ["complete", "partial"] },
    "apiCollectionState": { "enum": ["resolved", "partial", "unavailable"] },
    "documentationRevision": { "type": "string" },
    "project": {
      "type": "object", "additionalProperties": false,
      "required": ["name", "kind", "repository"],
      "properties": {
        "name": { "type": "string", "minLength": 1 },
        "kind": { "type": "string", "minLength": 1 },
        "repository": { "anyOf": [{ "$ref": "doc-ir-v23-common.schema.json#/$defs/repository" }, { "type": "null" }] }
      }
    },
    "configuration": {
      "type": "object", "additionalProperties": false,
      "required": ["audience", "lintProfile", "cfgProfile"],
      "properties": {
        "audience": { "enum": ["external", "package", "all"] },
        "lintProfile": { "enum": ["off", "standard", "strict"] },
        "cfgProfile": { "type": "string", "minLength": 1 }
      }
    },
    "providers": {
      "type": "array", "maxItems": 256,
      "items": {
        "type": "object", "additionalProperties": false,
        "required": ["name", "version", "moduleId", "state", "capabilities"],
        "properties": {
          "name": { "type": "string", "minLength": 1, "maxLength": 1024, "pattern": "\\S" },
          "version": { "type": "string", "minLength": 1, "maxLength": 1024, "pattern": "\\S" },
          "moduleId": { "$ref": "doc-ir-v23-common.schema.json#/$defs/moduleId" },
          "state": { "$ref": "doc-ir-v23-common.schema.json#/$defs/semanticState" },
          "capabilities": { "$ref": "doc-ir-v23-common.schema.json#/$defs/capabilities" }
        }
      }
    },
    "shardingPolicy": {
      "type": "object", "additionalProperties": false,
      "required": ["keyScheme", "targetShardBytes", "maxShardBytes", "bucketAlgorithm"],
      "properties": {
        "keyScheme": { "const": "sha256-module-package-16hex" },
        "targetShardBytes": { "type": "integer", "minimum": 4096, "maximum": 8388608 },
        "maxShardBytes": { "type": "integer", "minimum": 65536, "maximum": 33554432 },
        "bucketAlgorithm": { "const": "sha256-symbol-id-u16be-mod" }
      }
    },
    "budgets": {
      "type": "object", "additionalProperties": false,
      "required": [
        "maxTotalBytes", "maxShardCount", "maxShardObjects", "maxShardArrayItems",
        "maxAssetBytes", "maxTotalAssetBytes",
        "maxExpansionStepsPerShard", "maxExpansionStepsPerQuery",
        "maxTypeDepth", "maxMarkdownDepth"
      ],
      "properties": {
        "maxTotalBytes": { "type": "integer", "minimum": 1, "maximum": 2147483648 },
        "maxShardCount": { "type": "integer", "minimum": 1, "maximum": 65536 },
        "maxShardObjects": { "type": "integer", "minimum": 1, "maximum": 262144 },
        "maxShardArrayItems": { "type": "integer", "minimum": 1, "maximum": 524288 },
        "maxAssetBytes": { "type": "integer", "minimum": 1, "maximum": 16777216 },
        "maxTotalAssetBytes": { "type": "integer", "minimum": 1, "maximum": 67108864 },
        "maxExpansionStepsPerShard": { "type": "integer", "minimum": 1024, "maximum": 1048576 },
        "maxExpansionStepsPerQuery": { "type": "integer", "minimum": 1024, "maximum": 4194304 },
        "maxTypeDepth": { "const": 64 },
        "maxMarkdownDepth": { "const": 64 }
      }
    },
    "summary": {
      "type": "object", "additionalProperties": false,
      "required": [
        "moduleCount", "packageCount", "fileCount", "declarationCount",
        "diagnosticCount", "assetCount", "totalShardBytes"
      ],
      "properties": {
        "moduleCount": { "type": "integer", "minimum": 0 },
        "packageCount": { "type": "integer", "minimum": 0 },
        "fileCount": { "type": "integer", "minimum": 0 },
        "declarationCount": { "type": "integer", "minimum": 0 },
        "diagnosticCount": { "type": "integer", "minimum": 0 },
        "assetCount": { "type": "integer", "minimum": 0 },
        "totalShardBytes": { "type": "integer", "minimum": 0 }
      }
    },
    "languages": {
      "type": "object", "additionalProperties": false,
      "required": ["languageOptions", "readingLanguage"],
      "properties": {
        "languageOptions": {
          "anyOf": [
            { "type": "null" },
            {
              "type": "object", "additionalProperties": false,
              "required": ["defaultLanguage", "languages", "fallback", "missingTranslation"],
              "properties": {
                "defaultLanguage": { "$ref": "doc-ir-v23-common.schema.json#/$defs/documentationLanguage" },
                "languages": {
                  "type": "array", "minItems": 1, "maxItems": 16, "uniqueItems": true,
                  "items": { "$ref": "doc-ir-v23-common.schema.json#/$defs/documentationLanguage" }
                },
                "fallback": {
                  "type": "array", "maxItems": 16, "uniqueItems": true,
                  "items": { "$ref": "doc-ir-v23-common.schema.json#/$defs/documentationLanguage" }
                },
                "missingTranslation": { "enum": ["warn", "deny"] }
              }
            }
          ]
        },
        "readingLanguage": { "$ref": "doc-ir-v23-common.schema.json#/$defs/nullableDocumentationLanguage" }
      }
    },
    "shards": {
      "type": "array", "minItems": 1, "maxItems": 65536,
      "items": {
        "type": "object", "additionalProperties": false,
        "required": [
          "role", "path", "schemaVersion", "sha256", "bytes", "entryCount",
          "language", "moduleId", "packageName", "bucket", "extensionId"
        ],
        "properties": {
          "role": {
            "enum": [
              "files_table", "signature_vocab", "modules", "declarations", "comments",
              "relations_forward", "relations_reverse", "diagnostics", "pages",
              "assets_index", "asset_blob", "symbol_index", "package_index", "extension"
            ]
          },
          "path": { "$ref": "doc-ir-v23-common.schema.json#/$defs/portablePath" },
          "schemaVersion": { "anyOf": [{ "type": "string", "minLength": 1 }, { "type": "null" }] },
          "sha256": { "$ref": "doc-ir-v23-common.schema.json#/$defs/sha256Digest" },
          "bytes": { "type": "integer", "minimum": 0 },
          "entryCount": { "type": "integer", "minimum": 0 },
          "language": { "anyOf": [{ "$ref": "doc-ir-v23-common.schema.json#/$defs/shardLanguageBucket" }, { "type": "null" }] },
          "moduleId": { "$ref": "doc-ir-v23-common.schema.json#/$defs/nullableModuleId" },
          "packageName": { "anyOf": [{ "type": "string", "minLength": 1 }, { "type": "null" }] },
          "bucket": { "anyOf": [{ "type": "integer", "minimum": 0, "maximum": 31 }, { "type": "null" }] },
          "extensionId": { "anyOf": [{ "type": "string", "pattern": "^[a-z][a-z0-9._-]{1,63}$" }, { "type": "null" }] }
        },
        "allOf": [
          {
            "if": { "properties": { "role": { "const": "asset_blob" } } },
            "then": { "properties": { "schemaVersion": { "type": "null" }, "entryCount": { "const": 1 } } },
            "else": { "properties": { "schemaVersion": { "type": "string", "minLength": 1 } } }
          },
          {
            "if": { "properties": { "role": { "const": "extension" } } },
            "then": { "properties": { "extensionId": { "type": "string", "minLength": 1 } } },
            "else": { "properties": { "extensionId": { "type": "null" } } }
          }
        ]
      }
    },
    "extensions": {
      "type": "array", "maxItems": 32,
      "items": {
        "type": "object", "additionalProperties": false,
        "required": ["id", "version", "required"],
        "properties": {
          "id": { "type": "string", "pattern": "^[a-z][a-z0-9._-]{1,63}$" },
          "version": { "type": "integer", "minimum": 1 },
          "required": { "type": "boolean" }
        }
      }
    }
  }
}
"##

public let DOC_IR_V23_FILES_SCHEMA = ##"{
  "$schema": "https://json-schema.org/draft/2020-12/schema",
  "$id": "https://github.com/lIlIIlIll/cjdoc/blob/main/docs/schema/doc-ir-v23-files.schema.json",
  "title": "cjdoc Doc IR v23 Files Table",
  "type": "object",
  "additionalProperties": false,
  "required": ["schemaVersion", "files"],
  "properties": {
    "schemaVersion": { "const": "cjdoc.doc-ir-files/23" },
    "files": {
      "type": "array", "maxItems": 262144,
      "items": {
        "type": "object", "additionalProperties": false,
        "required": ["path", "moduleId", "packageName", "provenance"],
        "properties": {
          "path": { "$ref": "doc-ir-v23-common.schema.json#/$defs/portablePath" },
          "moduleId": { "$ref": "doc-ir-v23-common.schema.json#/$defs/moduleId" },
          "packageName": { "type": "string", "minLength": 1 },
          "provenance": { "$ref": "doc-ir-v23-common.schema.json#/$defs/sourceProvenance" }
        }
      }
    }
  }
}
"##

public let DOC_IR_V23_SIG_VOCAB_SCHEMA = ##"{
  "$schema": "https://json-schema.org/draft/2020-12/schema",
  "$id": "https://github.com/lIlIIlIll/cjdoc/blob/main/docs/schema/doc-ir-v23-sig-vocab.schema.json",
  "title": "cjdoc Doc IR v23 Signature Token Vocabulary",
  "type": "object",
  "additionalProperties": false,
  "required": ["schemaVersion", "policy", "tokens"],
  "properties": {
    "schemaVersion": { "const": "cjdoc.doc-ir-sig-vocab/23" },
    "policy": { "const": "static-core-v1" },
    "tokens": {
      "type": "array", "minItems": 1, "maxItems": 1024, "uniqueItems": true,
      "items": { "type": "string", "pattern": "^[A-Z0-9_]+:[1-9][0-9]*:.+$", "maxLength": 256 }
    }
  }
}
"##

public let DOC_IR_V23_MODULES_SCHEMA = ##"{
  "$schema": "https://json-schema.org/draft/2020-12/schema",
  "$id": "https://github.com/lIlIIlIll/cjdoc/blob/main/docs/schema/doc-ir-v23-modules.schema.json",
  "title": "cjdoc Doc IR v23 Modules, Packages, Metadata and Dependencies",
  "type": "object",
  "additionalProperties": false,
  "required": ["schemaVersion", "localFiles", "metadata", "dependencies", "documentSets", "externalDocumentation", "modules", "packages"],
  "properties": {
    "schemaVersion": { "const": "cjdoc.doc-ir-modules/23" },
    "localFiles": {
      "type": "array", "maxItems": 65536, "uniqueItems": true,
      "items": { "$ref": "doc-ir-v23-common.schema.json#/$defs/portablePath" }
    },
    "metadata": {
      "type": "object", "additionalProperties": false,
      "required": ["groups", "tags", "fields"],
      "properties": {
        "groups": {
          "type": "array", "maxItems": 2048,
          "items": {
            "type": "object", "additionalProperties": false,
            "required": ["moduleId", "packageName", "ownerId", "id", "title", "titles", "order"],
            "properties": {
              "moduleId": { "type": "string", "minLength": 1 },
              "packageName": { "type": "string", "minLength": 1 },
              "ownerId": { "$ref": "doc-ir-v23-common.schema.json#/$defs/nullableSymbolId" },
              "id": { "type": "string", "pattern": "^[A-Za-z0-9_-]{1,64}$" },
              "title": { "$ref": "doc-ir-v23-common.schema.json#/$defs/metadataTitleText" },
              "titles": { "type": "array", "maxItems": 16, "items": { "$ref": "doc-ir-v23-common.schema.json#/$defs/documentationTitle" } },
              "order": { "anyOf": [{ "type": "integer", "minimum": 0, "maximum": 999999 }, { "type": "null" }] }
            }
          }
        },
        "tags": {
          "type": "array", "maxItems": 2048,
          "items": {
            "type": "object", "additionalProperties": false,
            "required": ["moduleId", "id", "title", "titles"],
            "properties": {
              "moduleId": { "type": "string", "minLength": 1 },
              "id": { "type": "string", "pattern": "^[A-Za-z0-9_-]{1,64}$" },
              "title": { "$ref": "doc-ir-v23-common.schema.json#/$defs/metadataTitleText" },
              "titles": { "type": "array", "maxItems": 16, "items": { "$ref": "doc-ir-v23-common.schema.json#/$defs/documentationTitle" } }
            }
          }
        },
        "fields": {
          "type": "array", "maxItems": 2048,
          "items": {
            "type": "object", "additionalProperties": false,
            "required": ["moduleId", "id", "title", "titles", "repeatable", "uses"],
            "properties": {
              "moduleId": { "type": "string", "minLength": 1 },
              "id": { "type": "string", "pattern": "^[a-z][a-z0-9-]{0,63}$" },
              "title": { "$ref": "doc-ir-v23-common.schema.json#/$defs/metadataTitleText" },
              "titles": { "type": "array", "maxItems": 16, "items": { "$ref": "doc-ir-v23-common.schema.json#/$defs/documentationTitle" } },
              "repeatable": { "type": "boolean" },
              "uses": {
                "type": "array", "minItems": 1, "maxItems": 131072,
                "items": {
                  "type": "object", "additionalProperties": false,
                  "required": ["symbolId", "values"],
                  "properties": {
                    "symbolId": { "type": "string", "minLength": 1 },
                    "values": { "type": "array", "minItems": 1, "items": { "type": "string", "minLength": 1, "maxLength": 16384 } }
                  }
                }
              }
            }
          }
        }
      }
    },
    "dependencies": {
      "type": "array",
      "items": {
        "type": "object", "additionalProperties": false,
        "required": ["moduleId", "componentModuleId", "name", "instanceId", "kind", "identity", "state", "evidence", "version", "revision", "target", "cfg"],
        "properties": {
          "moduleId": { "type": "string", "minLength": 1 },
          "componentModuleId": { "type": "string" },
          "name": { "type": "string", "minLength": 1 },
          "instanceId": { "type": "string", "minLength": 1 },
          "kind": { "enum": ["source", "binary", "std", "stdx", "toolchain"] },
          "identity": { "type": "string" },
          "state": { "enum": ["unknown", "declared", "observed", "verified", "conflict"] },
          "evidence": { "type": "string" },
          "version": { "type": "string" },
          "revision": { "type": "string" },
          "target": { "type": "string" },
          "cfg": { "type": "string" }
        }
      }
    },
    "documentSets": {
      "type": "array",
      "items": {
        "type": "object", "additionalProperties": false,
        "required": ["id", "moduleId", "library", "identity", "state", "source", "target", "cfg", "audience", "language", "revision", "apiVersion", "documentationRevision", "indexIdentity", "baseUrl"],
        "properties": {
          "id": { "type": "string", "minLength": 1 },
          "moduleId": { "type": "string" },
          "library": { "type": "string", "minLength": 1 },
          "identity": { "type": "string" },
          "state": { "enum": ["observed", "verified", "declared", "unknown"] },
          "source": { "type": "string" },
          "target": { "type": "string" },
          "cfg": { "type": "string" },
          "audience": { "type": "string" },
          "language": { "type": "string" },
          "revision": { "type": "string" },
          "apiVersion": { "type": "string" },
          "documentationRevision": { "type": "string" },
          "indexIdentity": { "type": "string" },
          "baseUrl": { "type": "string" }
        }
      }
    },
    "externalDocumentation": {
      "type": "array",
      "items": {
        "type": "object", "additionalProperties": false,
        "required": ["symbolId", "name", "state", "url", "reason", "version", "index", "format", "fingerprint"],
        "properties": {
          "symbolId": { "$ref": "doc-ir-v23-common.schema.json#/$defs/symbolId" },
          "name": { "type": "string", "minLength": 1 },
          "state": { "enum": ["available", "unavailable", "ambiguous"] },
          "url": { "type": "string" },
          "reason": { "type": "string" },
          "version": { "type": "string" },
          "index": { "type": "string" },
          "format": { "type": "string" },
          "fingerprint": { "type": "string" }
        },
        "allOf": [
          { "if": { "properties": { "state": { "const": "available" } } }, "then": { "properties": { "url": { "minLength": 1 } } } },
          { "if": { "properties": { "state": { "enum": ["unavailable", "ambiguous"] } } }, "then": { "properties": { "url": { "const": "" } } } }
        ]
      }
    },
    "modules": {
      "type": "array",
      "items": {
        "type": "object", "additionalProperties": false,
        "required": ["id", "name", "role", "sourcePrefix", "organization", "packageNames", "dependencyIds"],
        "properties": {
          "id": { "$ref": "doc-ir-v23-common.schema.json#/$defs/moduleId" },
          "name": { "type": "string", "minLength": 1 },
          "role": { "enum": ["root", "workspace", "pathDependency", "externalDependency"] },
          "sourcePrefix": { "anyOf": [{ "const": "" }, { "$ref": "doc-ir-v23-common.schema.json#/$defs/portablePath" }] },
          "organization": { "$ref": "doc-ir-v23-common.schema.json#/$defs/nullableString" },
          "packageNames": { "$ref": "doc-ir-v23-common.schema.json#/$defs/stringArray" },
          "dependencyIds": { "type": "array", "items": { "$ref": "doc-ir-v23-common.schema.json#/$defs/moduleId" } }
        }
      }
    },
    "packages": {
      "type": "array",
      "items": {
        "type": "object", "additionalProperties": false,
        "required": ["name", "moduleId", "sourceFiles", "symbolIds", "reExports"],
        "properties": {
          "name": { "type": "string", "minLength": 1 },
          "moduleId": { "$ref": "doc-ir-v23-common.schema.json#/$defs/moduleId" },
          "sourceFiles": { "type": "array", "items": { "$ref": "doc-ir-v23-common.schema.json#/$defs/portablePath" } },
          "symbolIds": { "type": "array", "items": { "$ref": "doc-ir-v23-common.schema.json#/$defs/symbolId" } },
          "reExports": {
            "type": "array", "maxItems": 100000,
            "items": {
              "type": "object", "additionalProperties": false,
              "required": ["id", "kind", "organization", "targetPackageName", "targetModuleId", "alias", "state", "source", "bindings"],
              "properties": {
                "id": { "type": "string", "pattern": "^cjdoc:reexport:v1:[0-9a-f]{64}$" },
                "kind": { "enum": ["single", "alias", "all", "multi", "packageAlias"] },
                "organization": { "$ref": "doc-ir-v23-common.schema.json#/$defs/nullableString" },
                "targetPackageName": { "type": "string", "minLength": 1 },
                "targetModuleId": { "$ref": "doc-ir-v23-common.schema.json#/$defs/nullableModuleId" },
                "alias": { "$ref": "doc-ir-v23-common.schema.json#/$defs/nullableString" },
                "state": { "$ref": "doc-ir-v23-common.schema.json#/$defs/semanticState" },
                "source": { "$ref": "doc-ir-v23-common.schema.json#/$defs/compactRange" },
                "bindings": {
                  "type": "array",
                  "items": {
                    "type": "object", "additionalProperties": false,
                    "required": ["exposedName", "importedName", "targetSymbolIds"],
                    "properties": {
                      "exposedName": { "type": "string", "minLength": 1 },
                      "importedName": { "type": "string", "minLength": 1 },
                      "targetSymbolIds": { "type": "array", "minItems": 1, "items": { "$ref": "doc-ir-v23-common.schema.json#/$defs/symbolId" } }
                    }
                  }
                }
              }
            }
          }
        }
      }
    }
  }
}
"##

public let DOC_IR_V23_DECL_SHARD_SCHEMA = ##"{
  "$schema": "https://json-schema.org/draft/2020-12/schema",
  "$id": "https://github.com/lIlIIlIll/cjdoc/blob/main/docs/schema/doc-ir-v23-decl-shard.schema.json",
  "title": "cjdoc Doc IR v23 Declaration Shard",
  "type": "object",
  "additionalProperties": false,
  "required": ["schemaVersion", "moduleId", "packageName", "bucket", "localFiles", "localTypes", "declarations"],
  "properties": {
    "schemaVersion": { "const": "cjdoc.doc-ir-decl-shard/23" },
    "moduleId": { "$ref": "doc-ir-v23-common.schema.json#/$defs/moduleId" },
    "packageName": { "type": "string", "minLength": 1 },
    "bucket": { "anyOf": [{ "type": "integer", "minimum": 0, "maximum": 31 }, { "type": "null" }] },
    "localFiles": {
      "type": "array", "maxItems": 4096, "uniqueItems": true,
      "items": { "$ref": "doc-ir-v23-common.schema.json#/$defs/portablePath" }
    },
    "localTypes": {
      "type": "array", "maxItems": 32768,
      "items": { "$ref": "doc-ir-v23-common.schema.json#/$defs/indexedTypeRef" }
    },
    "declarations": {
      "type": "array", "maxItems": 16384,
      "items": {
        "type": "object", "additionalProperties": false,
        "required": [
          "id", "kind", "name", "qualifiedName", "ownerId", "visibility",
          "genericParameters", "parameters", "returnTypeId", "annotations",
          "documentationState", "source", "headerSpelling", "sourceApiSignature",
          "semantic", "origin", "enumNonExhaustive"
        ],
        "properties": {
          "id": { "$ref": "doc-ir-v23-common.schema.json#/$defs/symbolId" },
          "kind": { "type": "string", "minLength": 1 },
          "name": { "type": "string" },
          "qualifiedName": { "type": "string", "minLength": 1 },
          "ownerId": { "$ref": "doc-ir-v23-common.schema.json#/$defs/nullableSymbolId" },
          "visibility": { "enum": ["public", "protected", "internal", "private"] },
          "genericParameters": { "$ref": "doc-ir-v23-common.schema.json#/$defs/stringArray" },
          "parameters": {
            "type": "array",
            "items": {
              "type": "object", "additionalProperties": false,
              "required": ["name", "typeId", "documentation", "defaultExpression"],
              "properties": {
                "name": { "type": "string" },
                "typeId": { "type": "integer", "minimum": 0 },
                "documentation": { "$ref": "doc-ir-v23-common.schema.json#/$defs/nullableString" },
                "defaultExpression": { "$ref": "doc-ir-v23-common.schema.json#/$defs/nullableString" }
              }
            }
          },
          "returnTypeId": { "anyOf": [{ "type": "integer", "minimum": 0 }, { "type": "null" }] },
          "annotations": { "type": "array", "items": { "$ref": "doc-ir-v23-common.schema.json#/$defs/annotation" } },
          "documentationState": { "enum": ["available", "missing"] },
          "source": { "$ref": "doc-ir-v23-common.schema.json#/$defs/compactRange" },
          "headerSpelling": { "type": "string" },
          "sourceApiSignature": {
            "type": "object", "additionalProperties": false,
            "required": ["state", "encoded"],
            "properties": {
              "state": { "enum": ["available", "unavailable"] },
              "encoded": { "type": "string" }
            },
            "allOf": [
              { "if": { "properties": { "state": { "const": "available" } } }, "then": { "properties": { "encoded": { "minLength": 1 } } } },
              { "if": { "properties": { "state": { "const": "unavailable" } } }, "then": { "properties": { "encoded": { "maxLength": 0 } } } }
            ]
          },
          "semantic": { "$ref": "doc-ir-v23-common.schema.json#/$defs/semanticInfo" },
          "origin": { "$ref": "doc-ir-v23-common.schema.json#/$defs/origin" },
          "enumNonExhaustive": { "type": ["boolean", "null"] },
          "signatureHighlight": { "$ref": "doc-ir-v23-common.schema.json#/$defs/codeHighlight" }
        }
      }
    }
  }
}
"##

public let DOC_IR_V23_COMMENT_SHARD_SCHEMA = ##"{
  "$schema": "https://json-schema.org/draft/2020-12/schema",
  "$id": "https://github.com/lIlIIlIll/cjdoc/blob/main/docs/schema/doc-ir-v23-comment-shard.schema.json",
  "title": "cjdoc Doc IR v23 Comment Shard",
  "type": "object",
  "additionalProperties": false,
  "required": ["schemaVersion", "language", "moduleId", "packageName", "bucket", "localFiles", "entries"],
  "properties": {
    "schemaVersion": { "const": "cjdoc.doc-ir-comment-shard/23" },
    "language": { "$ref": "doc-ir-v23-common.schema.json#/$defs/shardLanguageBucket" },
    "moduleId": { "$ref": "doc-ir-v23-common.schema.json#/$defs/moduleId" },
    "packageName": { "type": "string", "minLength": 1 },
    "bucket": { "anyOf": [{ "type": "integer", "minimum": 0, "maximum": 31 }, { "type": "null" }] },
    "localFiles": {
      "type": "array", "maxItems": 4096, "uniqueItems": true,
      "items": { "$ref": "doc-ir-v23-common.schema.json#/$defs/portablePath" }
    },
    "entries": {
      "type": "array", "maxItems": 16384,
      "items": {
        "oneOf": [
          {
            "type": "object", "additionalProperties": false,
            "required": ["symbolId", "form", "rawText", "plainSummary", "defaultLanguage", "fieldId", "translationState", "source"],
            "properties": {
              "symbolId": { "$ref": "doc-ir-v23-common.schema.json#/$defs/symbolId" },
              "form": { "const": "plainSummary" },
              "rawText": { "type": "string" },
              "plainSummary": { "type": "string", "minLength": 1 },
              "defaultLanguage": { "$ref": "doc-ir-v23-common.schema.json#/$defs/documentationLanguage" },
              "fieldId": { "type": "string", "minLength": 1 },
              "translationState": { "enum": [null, "complete", "fallback"] },
              "source": { "$ref": "doc-ir-v23-common.schema.json#/$defs/compactRange" }
            }
          },
          {
            "type": "object", "additionalProperties": false,
            "required": ["symbolId", "form", "rawText", "summary", "description", "markdown", "tags", "localizationScope", "defaultLanguage", "localizedTexts"],
            "properties": {
              "symbolId": { "$ref": "doc-ir-v23-common.schema.json#/$defs/symbolId" },
              "form": { "const": "full" },
              "rawText": { "type": "string" },
              "summary": { "type": "string" },
              "description": { "type": "string" },
              "markdown": { "$ref": "doc-ir-v23-common.schema.json#/$defs/markdownDocument" },
              "tags": { "type": "array", "items": { "$ref": "doc-ir-v23-common.schema.json#/$defs/tag" } },
              "localizationScope": { "enum": ["all", "admonitions"] },
              "defaultLanguage": { "$ref": "doc-ir-v23-common.schema.json#/$defs/nullableDocumentationLanguage" },
              "localizedTexts": { "type": "array", "items": { "$ref": "doc-ir-v23-common.schema.json#/$defs/documentationText" } }
            },
            "allOf": [
              {
                "if": { "properties": { "localizationScope": { "const": "admonitions" } } },
                "then": {
                  "properties": {
                    "defaultLanguage": { "type": "null" },
                    "localizedTexts": { "items": { "properties": { "kind": { "enum": ["note", "warning", "danger"] } } } }
                  }
                }
              }
            ]
          },
          {
            "type": "object", "additionalProperties": false,
            "required": ["symbolId", "form", "localizedTexts"],
            "properties": {
              "symbolId": { "$ref": "doc-ir-v23-common.schema.json#/$defs/symbolId" },
              "form": { "const": "localized" },
              "localizedTexts": { "type": "array", "minItems": 1, "items": { "$ref": "doc-ir-v23-common.schema.json#/$defs/documentationText" } }
            }
          }
        ]
      }
    }
  }
}
"##

public let DOC_IR_V23_RELATIONS_SCHEMA = ##"{
  "$schema": "https://json-schema.org/draft/2020-12/schema",
  "$id": "https://github.com/lIlIIlIll/cjdoc/blob/main/docs/schema/doc-ir-v23-relations.schema.json",
  "title": "cjdoc Doc IR v23 Symbol Relations (Forward)",
  "type": "object",
  "additionalProperties": false,
  "required": ["schemaVersion", "scope", "moduleId", "localTypes", "typeEdges", "symbolEdges"],
  "properties": {
    "schemaVersion": { "const": "cjdoc.doc-ir-relations/23" },
    "scope": { "const": "declarations_and_docs_only" },
    "moduleId": { "$ref": "doc-ir-v23-common.schema.json#/$defs/moduleId" },
    "localTypes": {
      "type": "array", "maxItems": 32768,
      "items": { "$ref": "doc-ir-v23-common.schema.json#/$defs/indexedTypeRef" }
    },
    "typeEdges": {
      "type": "array", "maxItems": 262144,
      "items": {
        "type": "object", "additionalProperties": false,
        "required": ["fromSymbolId", "kind", "targetTypeId"],
        "properties": {
          "fromSymbolId": { "$ref": "doc-ir-v23-common.schema.json#/$defs/symbolId" },
          "kind": { "type": "string", "minLength": 1 },
          "targetTypeId": { "type": "integer", "minimum": 0 }
        }
      }
    },
    "symbolEdges": {
      "type": "array", "maxItems": 262144,
      "items": {
        "type": "object", "additionalProperties": false,
        "required": [
          "fromSymbolId", "kind", "targetDisplay", "bindingState", "targetSymbolId",
          "sourceEvidence", "semanticState", "navigation", "reason"
        ],
        "properties": {
          "fromSymbolId": { "$ref": "doc-ir-v23-common.schema.json#/$defs/symbolId" },
          "kind": { "type": "string", "minLength": 1 },
          "targetDisplay": { "type": "string" },
          "bindingState": { "$ref": "doc-ir-v23-common.schema.json#/$defs/semanticState" },
          "targetSymbolId": { "$ref": "doc-ir-v23-common.schema.json#/$defs/nullableSymbolId" },
          "sourceEvidence": { "enum": ["ast_syntax", "chir_semantic", "doc_comment", "reexport_binding", "external_inventory", "unknown"] },
          "semanticState": { "$ref": "doc-ir-v23-common.schema.json#/$defs/semanticState" },
          "navigation": { "$ref": "doc-ir-v23-common.schema.json#/$defs/nullableTypeNavigation" },
          "reason": { "$ref": "doc-ir-v23-common.schema.json#/$defs/nullableString" }
        },
        "allOf": [
          {
            "if": { "properties": { "sourceEvidence": { "enum": ["ast_syntax", "unknown"] } } },
            "then": { "properties": { "semanticState": { "not": { "const": "resolved" } } } }
          },
          {
            "if": { "properties": { "bindingState": { "const": "resolved" } } },
            "then": { "properties": { "targetSymbolId": { "$ref": "doc-ir-v23-common.schema.json#/$defs/symbolId" } } }
          }
        ]
      }
    }
  }
}
"##

public let DOC_IR_V23_RELATIONS_REVERSE_SCHEMA = ##"{
  "$schema": "https://json-schema.org/draft/2020-12/schema",
  "$id": "https://github.com/lIlIIlIll/cjdoc/blob/main/docs/schema/doc-ir-v23-relations-reverse.schema.json",
  "title": "cjdoc Doc IR v23 Symbol Relations (Reverse)",
  "type": "object",
  "additionalProperties": false,
  "required": ["schemaVersion", "scope", "moduleId", "symbolEdges"],
  "properties": {
    "schemaVersion": { "const": "cjdoc.doc-ir-relations-reverse/23" },
    "scope": { "const": "declarations_and_docs_only" },
    "moduleId": { "$ref": "doc-ir-v23-common.schema.json#/$defs/moduleId" },
    "symbolEdges": {
      "type": "array", "maxItems": 262144,
      "items": {
        "type": "object", "additionalProperties": false,
        "required": ["toSymbolId", "kind", "fromSymbolId", "bindingState", "sourceEvidence", "semanticState"],
        "properties": {
          "toSymbolId": { "$ref": "doc-ir-v23-common.schema.json#/$defs/symbolId" },
          "kind": { "type": "string", "minLength": 1 },
          "fromSymbolId": { "$ref": "doc-ir-v23-common.schema.json#/$defs/symbolId" },
          "bindingState": { "$ref": "doc-ir-v23-common.schema.json#/$defs/semanticState" },
          "sourceEvidence": { "enum": ["ast_syntax", "chir_semantic", "doc_comment", "reexport_binding", "external_inventory", "unknown"] },
          "semanticState": { "$ref": "doc-ir-v23-common.schema.json#/$defs/semanticState" }
        }
      }
    }
  }
}
"##

public let DOC_IR_V23_DIAGNOSTICS_SCHEMA = ##"{
  "$schema": "https://json-schema.org/draft/2020-12/schema",
  "$id": "https://github.com/lIlIIlIll/cjdoc/blob/main/docs/schema/doc-ir-v23-diagnostics.schema.json",
  "title": "cjdoc Doc IR v23 Diagnostics Shard",
  "type": "object",
  "additionalProperties": false,
  "required": [
    "schemaVersion", "localFiles", "orphanDocComments", "macroInvocations",
    "unsupportedDeclarations", "unboundSemanticDeclarations", "diagnostics"
  ],
  "properties": {
    "schemaVersion": { "const": "cjdoc.doc-ir-diagnostics/23" },
    "localFiles": {
      "type": "array", "maxItems": 65536, "uniqueItems": true,
      "items": { "$ref": "doc-ir-v23-common.schema.json#/$defs/portablePath" }
    },
    "orphanDocComments": {
      "type": "array",
      "items": {
        "type": "object", "additionalProperties": false,
        "required": ["rawText", "source"],
        "properties": {
          "rawText": { "type": "string" },
          "source": { "$ref": "doc-ir-v23-common.schema.json#/$defs/compactRange" }
        }
      }
    },
    "macroInvocations": {
      "type": "array",
      "items": {
        "type": "object", "additionalProperties": false,
        "required": ["name", "source"],
        "properties": {
          "name": { "type": "string", "minLength": 1 },
          "source": { "$ref": "doc-ir-v23-common.schema.json#/$defs/compactRange" }
        }
      }
    },
    "unsupportedDeclarations": {
      "type": "array",
      "items": {
        "type": "object", "additionalProperties": false,
        "required": ["kind", "name", "reason", "source"],
        "properties": {
          "kind": { "type": "string" },
          "name": { "type": "string" },
          "reason": { "type": "string", "minLength": 1 },
          "source": { "$ref": "doc-ir-v23-common.schema.json#/$defs/compactRange" }
        }
      }
    },
    "unboundSemanticDeclarations": {
      "type": "array",
      "items": {
        "type": "object", "additionalProperties": false,
        "required": ["provider", "display", "reason"],
        "properties": {
          "provider": { "type": "string", "minLength": 1 },
          "display": { "type": "string" },
          "reason": { "type": "string", "minLength": 1 }
        }
      }
    },
    "diagnostics": {
      "type": "array",
      "items": {
        "type": "object", "additionalProperties": false,
        "required": ["ordinal", "severity", "code", "message", "source", "symbolId"],
        "properties": {
          "ordinal": { "type": "integer", "minimum": 0 },
          "severity": { "enum": ["warning", "error"] },
          "code": { "type": "string", "pattern": "^CJDOC[0-9]{4}$" },
          "message": { "type": "string", "minLength": 1 },
          "source": { "$ref": "doc-ir-v23-common.schema.json#/$defs/nullableCompactRange" },
          "symbolId": { "$ref": "doc-ir-v23-common.schema.json#/$defs/nullableSymbolId" }
        }
      }
    }
  }
}
"##

public let DOC_IR_V23_PAGES_SCHEMA = ##"{
  "$schema": "https://json-schema.org/draft/2020-12/schema",
  "$id": "https://github.com/lIlIIlIll/cjdoc/blob/main/docs/schema/doc-ir-v23-pages.schema.json",
  "title": "cjdoc Doc IR v23 Documentation Pages Shard",
  "type": "object",
  "additionalProperties": false,
  "required": ["schemaVersion", "language", "localFiles", "pages"],
  "properties": {
    "schemaVersion": { "const": "cjdoc.doc-ir-pages/23" },
    "language": { "$ref": "doc-ir-v23-common.schema.json#/$defs/shardLanguageBucket" },
    "localFiles": {
      "type": "array", "maxItems": 4096, "uniqueItems": true,
      "items": { "$ref": "doc-ir-v23-common.schema.json#/$defs/portablePath" }
    },
    "pages": {
      "type": "array", "maxItems": 128,
      "items": {
        "type": "object", "additionalProperties": false,
        "required": ["ordinal", "id", "source", "route", "title", "kind", "packageName", "language", "defaultLanguage", "text", "markdown", "sections", "targetSymbolIds"],
        "properties": {
          "ordinal": { "type": "integer", "minimum": 0 },
          "id": { "type": "string", "minLength": 1 },
          "source": { "type": "string" },
          "route": { "type": "string" },
          "title": { "type": "string" },
          "kind": { "enum": ["project", "package", "module", "guide"] },
          "packageName": { "type": "string" },
          "language": { "$ref": "doc-ir-v23-common.schema.json#/$defs/nullableDocumentationLanguage" },
          "defaultLanguage": { "$ref": "doc-ir-v23-common.schema.json#/$defs/nullableDocumentationLanguage" },
          "text": { "type": "string" },
          "markdown": { "$ref": "doc-ir-v23-common.schema.json#/$defs/markdownDocument" },
          "targetSymbolIds": { "type": "array", "uniqueItems": true, "items": { "$ref": "doc-ir-v23-common.schema.json#/$defs/symbolId" } },
          "bindings": {
            "type": "array",
            "items": {
              "type": "object", "additionalProperties": false,
              "required": ["target", "selector", "provenance", "version", "sourceLine", "language", "state", "targetSymbolId", "navigation"],
              "properties": {
                "target": { "type": "string" },
                "selector": { "type": "string" },
                "provenance": { "type": "string" },
                "version": { "type": "string" },
                "sourceLine": { "type": "integer", "minimum": 1 },
                "language": { "type": "string" },
                "state": { "enum": ["resolved", "unresolved", "ambiguous", "unavailable", "conflict"] },
                "targetSymbolId": { "$ref": "doc-ir-v23-common.schema.json#/$defs/nullableSymbolId" },
                "navigation": { "$ref": "doc-ir-v23-common.schema.json#/$defs/nullableTypeNavigation" }
              }
            }
          },
          "sections": {
            "type": "array",
            "items": {
              "type": "object", "additionalProperties": false,
              "required": ["id", "anchor"],
              "properties": { "id": { "type": "string" }, "anchor": { "type": "string" } }
            }
          }
        }
      }
    }
  }
}
"##

public let DOC_IR_V23_ASSETS_SCHEMA = ##"{
  "$schema": "https://json-schema.org/draft/2020-12/schema",
  "$id": "https://github.com/lIlIIlIll/cjdoc/blob/main/docs/schema/doc-ir-v23-assets.schema.json",
  "title": "cjdoc Doc IR v23 Assets Index",
  "type": "object",
  "additionalProperties": false,
  "required": ["schemaVersion", "assets"],
  "properties": {
    "schemaVersion": { "const": "cjdoc.doc-ir-assets/23" },
    "assets": {
      "type": "array", "maxItems": 100000,
      "items": {
        "type": "object", "additionalProperties": false,
        "required": ["id", "mediaType", "sourcePath", "blobPath"],
        "properties": {
          "id": { "type": "string", "pattern": "^sha256-[0-9a-f]{64}$" },
          "mediaType": { "enum": ["image/png", "image/jpeg", "image/gif", "image/webp", "image/avif"] },
          "sourcePath": { "$ref": "doc-ir-v23-common.schema.json#/$defs/portablePath" },
          "blobPath": { "$ref": "doc-ir-v23-common.schema.json#/$defs/portablePath" }
        }
      }
    }
  }
}
"##

public let DOC_IR_V23_SYMBOL_INDEX_SCHEMA = ##"{
  "$schema": "https://json-schema.org/draft/2020-12/schema",
  "$id": "https://github.com/lIlIIlIll/cjdoc/blob/main/docs/schema/doc-ir-v23-symbol-index.schema.json",
  "title": "cjdoc Doc IR v23 Symbol Location Index",
  "type": "object",
  "additionalProperties": false,
  "required": ["schemaVersion", "entries"],
  "properties": {
    "schemaVersion": { "const": "cjdoc.doc-ir-symbol-index/23" },
    "entries": {
      "type": "array", "maxItems": 524288,
      "items": {
        "type": "object", "additionalProperties": false,
        "required": ["symbolId", "moduleId", "packageName", "kind", "declShard", "commentShards"],
        "properties": {
          "symbolId": { "$ref": "doc-ir-v23-common.schema.json#/$defs/symbolId" },
          "moduleId": { "$ref": "doc-ir-v23-common.schema.json#/$defs/moduleId" },
          "packageName": { "type": "string", "minLength": 1 },
          "kind": { "type": "string", "minLength": 1 },
          "declShard": { "$ref": "doc-ir-v23-common.schema.json#/$defs/portablePath" },
          "commentShards": {
            "type": "array", "maxItems": 17,
            "items": {
              "type": "object", "additionalProperties": false,
              "required": ["language", "shard"],
              "properties": {
                "language": { "$ref": "doc-ir-v23-common.schema.json#/$defs/shardLanguageBucket" },
                "shard": { "$ref": "doc-ir-v23-common.schema.json#/$defs/portablePath" }
              }
            }
          }
        }
      }
    }
  }
}
"##

public let DOC_IR_V23_PACKAGE_INDEX_SCHEMA = ##"{
  "$schema": "https://json-schema.org/draft/2020-12/schema",
  "$id": "https://github.com/lIlIIlIll/cjdoc/blob/main/docs/schema/doc-ir-v23-package-index.schema.json",
  "title": "cjdoc Doc IR v23 Package Location Index",
  "type": "object",
  "additionalProperties": false,
  "required": ["schemaVersion", "entries"],
  "properties": {
    "schemaVersion": { "const": "cjdoc.doc-ir-package-index/23" },
    "entries": {
      "type": "array", "maxItems": 65536,
      "items": {
        "type": "object", "additionalProperties": false,
        "required": ["moduleId", "packageName", "bucketCount", "declShards", "commentShards"],
        "properties": {
          "moduleId": { "$ref": "doc-ir-v23-common.schema.json#/$defs/moduleId" },
          "packageName": { "type": "string", "minLength": 1 },
          "bucketCount": { "enum": [1, 2, 4, 8, 16, 32] },
          "declShards": { "type": "array", "minItems": 1, "maxItems": 32, "items": { "$ref": "doc-ir-v23-common.schema.json#/$defs/portablePath" } },
          "commentShards": {
            "type": "array", "maxItems": 544,
            "items": {
              "type": "object", "additionalProperties": false,
              "required": ["language", "shard"],
              "properties": {
                "language": { "$ref": "doc-ir-v23-common.schema.json#/$defs/shardLanguageBucket" },
                "shard": { "$ref": "doc-ir-v23-common.schema.json#/$defs/portablePath" }
              }
            }
          }
        }
      }
    }
  }
}
"##

private func inlineCommonDefs(raw: String): String {
    let rewritten = raw.replace("doc-ir-v23-common.schema.json#/$defs/", "#/$defs/")
    let schema = JsonNode.parse(rewritten).asObject()
    if (schema.contains("$defs")) {
        throw IllegalArgumentException("doc-ir v23 shard schema must not define its own $defs")
    }
    let commonDefs = JsonNode.parse(DOC_IR_V23_COMMON_SCHEMA).asObject().get("$defs").getOrThrow()
    schema.put("$defs", commonDefs)
    schema.toJson()
}

/** Return a standalone Doc IR v23 schema for a shard role (or manifest) with common $defs inlined. */
protected func docIrShardSchema(role: String): String {
    let raw = match (role) {
        case "manifest" => DOC_IR_V23_MANIFEST_SCHEMA
        case "files_table" => DOC_IR_V23_FILES_SCHEMA
        case "signature_vocab" => return DOC_IR_V23_SIG_VOCAB_SCHEMA
        case "modules" => DOC_IR_V23_MODULES_SCHEMA
        case "declarations" => DOC_IR_V23_DECL_SHARD_SCHEMA
        case "comments" => DOC_IR_V23_COMMENT_SHARD_SCHEMA
        case "relations_forward" => DOC_IR_V23_RELATIONS_SCHEMA
        case "relations_reverse" => DOC_IR_V23_RELATIONS_REVERSE_SCHEMA
        case "diagnostics" => DOC_IR_V23_DIAGNOSTICS_SCHEMA
        case "pages" => DOC_IR_V23_PAGES_SCHEMA
        case "assets_index" => DOC_IR_V23_ASSETS_SCHEMA
        case "symbol_index" => DOC_IR_V23_SYMBOL_INDEX_SCHEMA
        case "package_index" => DOC_IR_V23_PACKAGE_INDEX_SCHEMA
        case _ => throw IllegalArgumentException("unknown doc-ir v23 shard role '${role}'")
    }
    inlineCommonDefs(raw)
}
