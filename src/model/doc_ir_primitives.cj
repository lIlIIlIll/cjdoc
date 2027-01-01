package cjdoc.model

import std.collection.*

public let DOC_IR_SCHEMA_VERSION = "cjdoc.doc-ir/23"
public let DOC_IR_MAX_TYPE_DEPTH: Int64 = 64
public let DOC_IR_MAX_MARKDOWN_DEPTH: Int64 = 64
public let DOC_IR_MAX_FENCE_LENGTH: Int64 = 1024
protected let DOC_IR_MAX_JSON_STRING_BYTES: Int64 = 24 * 1024 * 1024
// The document budget is independent of string, object, and occurrence limits.
// Larger documents may require a larger runtime heap.
protected let DOC_IR_MAX_JSON_DOCUMENT_BYTES: Int64 = 64 * 1024 * 1024
protected let DOC_IR_MAX_OUTPUT_ARTIFACT_BYTES: Int64 = 64 * 1024 * 1024
// Aggregate physical JSON occurrences, counted equally by encoder and strict decoder.
// The full 10k projection including translation diagnostics needs 166520 objects
// and 163952 array items. Round each dimension up to the next 4096 occurrences.
protected let DOC_IR_MAX_SCHEMA_OBJECTS: Int64 = 167936
protected let DOC_IR_MAX_SCHEMA_ARRAY_ITEMS: Int64 = 167936
protected let DOC_IR_MAX_TYPE_OCCURRENCES: Int64 = 32768
protected let DOC_IR_MAX_TYPE_EDGES: Int64 = 32768
protected let DOC_IR_MAX_MARKDOWN_OCCURRENCES: Int64 = 32768
protected let DOC_IR_MAX_MARKDOWN_EDGES: Int64 = 32768
protected let DOC_IR_MAX_PROVIDER_IDENTITY_BYTES: Int64 = 1024
protected let DOC_IR_MAX_ORDERED_LIST_NUMBER: Int64 = 999999999
protected let DOC_IR_MAX_REEXPORT_EDGES: Int64 = 100000

protected func jsonStringEncodedBytes(value: String): Int64 {
    var bytes = value.size + 2
    for (rune in value.runes()) {
        match (rune) {
            case '"' | '\\' | '\u{0008}' | '\u{000c}' | '\n' | '\r' | '\t' => bytes += 1
            case _ => if (UInt32(rune) < 0x20u32) { bytes += 5 }
        }
    }
    bytes
}

protected func jsonIntEncodedBytes(value: Int64): Int64 {
    if (value == 0) { return 1 }
    var current = value
    var bytes: Int64 = if (current < 0) { 1 } else { 0 }
    while (current != 0) {
        bytes++
        current /= 10
    }
    bytes
}

// Mirrors prettyJson: newline + 2-space indent per depth level, plus one space per object colon.
protected func jsonPrettyContainerOverheadBytes(depth: Int64, entries: Int64, object: Bool): Int64 {
    let rows = if (entries == 0) { 1 } else { entries }
    let childIndent = 2 * (depth + 1)
    let colonSpaces = if (object) { entries } else { 0 }
    rows * (1 + childIndent) + (1 + 2 * depth) + colonSpaces
}

public func isSemanticState(value: String): Bool {
    value == "resolved" || value == "partial" || value == "unavailable" || value == "ambiguous"
}

public class SourcePosition {
    public let line: Int64
    public let column: Int64
    public let byteOffset: Int64

    public init(line: Int64, column: Int64, byteOffset: Int64) {
        if (line < 1 || column < 1 || byteOffset < 0) {
            throw IllegalArgumentException("source positions use 1-based line/UTF-8-byte column and 0-based byte offset")
        }
        this.line = line
        this.column = column
        this.byteOffset = byteOffset
    }
}

public class SourceRange {
    public let path: String
    public let start: SourcePosition
    public let end: SourcePosition

    public init(path: String, start: SourcePosition, end: SourcePosition) {
        if (path.isEmpty() || path.startsWith("/") || path.contains("\\")) {
            throw IllegalArgumentException("source path must be a non-empty portable relative path")
        }
        this.path = path
        this.start = start
        this.end = end
    }
}

public class SourceApiSignature {
    public let state: String
    private let tokensStorage: ArrayList<String>

    public init(state: String, tokens!: Array<String> = []) {
        if (state != "available" && state != "unavailable") {
            throw IllegalArgumentException("invalid source API signature state")
        }
        if ((state == "available" && tokens.isEmpty()) ||
            (state == "unavailable" && !tokens.isEmpty())) {
            throw IllegalArgumentException("source API signature state/tokens mismatch")
        }
        for (token in tokens) {
            if (token.isEmpty()) { throw IllegalArgumentException("source API signature token cannot be empty") }
        }
        this.state = state
        this.tokensStorage = ArrayList<String>(tokens)
    }

    public prop tokens: ReadOnlyList<String> { get() { tokensStorage } }
}

public class GeneratorInfo {
    public let name: String
    public let version: String
    // Empty means unknown linked-parser build. A supplied value is caller
    // provenance, not automatic verification of a runtime SDK/parser build.
    public let toolchain: String

    public init(name: String, version: String, toolchain!: String = "") {
        this.name = name
        this.version = version
        this.toolchain = toolchain
    }
}

private func validRepositoryHost(host: String): Bool {
    if (host.size > 253) { return false }
    let labels = host.split(".")
    if (labels.size < 2) { return false }
    for (part in labels) {
        if (part.isEmpty() || part.size > 63 || part.startsWith("-") || part.endsWith("-")) { return false }
        for (index in 0..part.size) {
            let byte = part[index]
            if (!((byte >= b'a' && byte <= b'z') || (byte >= b'0' && byte <= b'9') || byte == b'-')) {
                return false
            }
        }
    }
    let first = labels[labels.size - 1][0]
    first >= b'a' && first <= b'z'
}

private func validRepositoryRootPath(path: String, gitlab: Bool): Bool {
    // Scan without materializing an unbounded array of subgroup names on replay.
    var start: Int64 = 0
    var count: Int64 = 0
    for (index in 0..(path.size + 1)) {
        if (index == path.size || path[index] == b'/') {
            let segment = path[start..index]
            if (segment.isEmpty() || segment == "." || segment == ".." || (gitlab && segment == "-")) {
                return false
            }
            count++
            start = index + 1
            continue
        }
        let byte = path[index]
        if (!((byte >= b'a' && byte <= b'z') || (byte >= b'A' && byte <= b'Z') ||
            (byte >= b'0' && byte <= b'9') || byte == b'.' || byte == b'_' || byte == b'-')) {
            return false
        }
    }
    count == 2 || (gitlab && count > 2)
}

private func repositoryProvider(url: String, requested: ?String): String {
    if (!url.startsWith("https://")) { return "" }
    let parts = url[8..].split("/", 2)
    if (parts.size != 2) { return "" }
    let known = match (parts[0]) {
        case "github.com" => "github"
        case "gitcode.com" => "gitcode"
        case "gitlab.com" => "gitlab"
        case "gitea.com" => "gitea"
        case "gitee.com" => "gitee"
        case _ => ""
    }
    let provider = requested.getOrDefault({ => known })
    if (known.isEmpty()) {
        if (!["github", "gitcode", "gitlab", "gitea", "gitee"].contains(provider) ||
            !validRepositoryHost(parts[0])) { return "" }
    } else if (provider != known) {
        return ""
    }
    if (!validRepositoryRootPath(parts[1], provider == "gitlab")) { return "" }
    provider
}

private func validRepositoryRevision(value: String): Bool {
    if (value.isEmpty()) { return false }
    var start: Int64 = 0
    for (index in 0..(value.size + 1)) {
        if (index == value.size || value[index] == b'/') {
            let segment = value[start..index]
            if (segment == "." || segment == "..") { return false }
            start = index + 1
        } else if (value[index] <= 0x20u8 || value[index] == 0x7Fu8) {
            return false
        }
    }
    true
}

/** Canonical HTTPS repository root. Self-hosted domains require an explicit provider. */
public class RepositoryInfo {
    public let url: String
    public let revision: String
    public let provider: String

    public init(url: String, revision: String, provider!: ?String = None) {
        let resolved = repositoryProvider(url, provider)
        if (resolved.isEmpty()) {
            throw IllegalArgumentException("repository URL must be a canonical HTTPS root matching its provider")
        }
        if (!validRepositoryRevision(revision)) {
            throw IllegalArgumentException("repository revision must be non-empty without whitespace, controls or dot segments")
        }
        this.url = url
        this.revision = revision
        this.provider = resolved
    }
}

public class ProjectInfo {
    public let name: String
    public let kind: String
    public let repository: ?RepositoryInfo

    public init(name: String, kind!: String = "package", repository!: ?RepositoryInfo = None) {
        this.name = name
        this.kind = kind
        this.repository = repository
    }
}

public class ConfigurationSnapshot {
    public let audience: String
    public let lintProfile: String
    public let cfgProfile: String

    public init(audience!: String = "external", lintProfile!: String = "standard",
        cfgProfile!: String = "default") {
        this.audience = audience
        this.lintProfile = lintProfile
        this.cfgProfile = cfgProfile
    }
}

public class SemanticCapabilities {
    public let sourceBinding: Bool
    public let ownership: Bool
    public let visibility: Bool
    public let canonicalTypes: Bool
    public let canonicalSignatures: Bool
    public let relationships: Bool
    public let annotations: Bool

    public init(sourceBinding: Bool, ownership: Bool, visibility: Bool, canonicalTypes: Bool,
        canonicalSignatures: Bool, relationships!: Bool = false,
        annotations!: Bool = false) {
        this.sourceBinding = sourceBinding
        this.ownership = ownership
        this.visibility = visibility
        this.canonicalTypes = canonicalTypes
        this.canonicalSignatures = canonicalSignatures
        this.relationships = relationships
        this.annotations = annotations
    }
}

public class ProviderInfo {
    public let name: String
    public let version: String
    public let moduleId: String
    public let state: String
    public let capabilities: SemanticCapabilities

    public init(name: String, version: String, moduleId: String, state: String,
        capabilities: SemanticCapabilities) {
        if (!isSemanticState(state)) { throw IllegalArgumentException("invalid provider semantic state") }
        if (moduleId.isEmpty()) { throw IllegalArgumentException("provider moduleId cannot be empty") }
        this.name = name
        this.version = version
        this.moduleId = moduleId
        this.state = state
        this.capabilities = capabilities
    }
}

private func portableModuleSourcePrefix(value: String): Bool {
    if (value.isEmpty()) { return true }
    if (value.startsWith("/") || value.endsWith("/") || value.contains("//") ||
        value.contains("\\")) { return false }
    let segments = value.split("/")
    for (segment in segments) {
        if (segment.isEmpty() || segment == "." || segment == "..") { return false }
    }
    let first = segments[0].toArray()
    if (first.size >= 2 && first[1] == b':' &&
        ((first[0] >= b'A' && first[0] <= b'Z') ||
        (first[0] >= b'a' && first[0] <= b'z'))) {
        return false
    }
    true
}

public class ModuleDoc {
    public let id: String
    public let name: String
    public let role: String
    public let sourcePrefix: String
    public let organization: ?String
    private let packageNamesStorage: ArrayList<String>
    private let dependencyIdsStorage: ArrayList<String>

    public init(id: String, name: String, role: String, sourcePrefix: String,
        packageNames!: Array<String> = [], dependencyIds!: Array<String> = [],
        organization!: ?String = None) {
        if (!portableModuleSourcePrefix(sourcePrefix)) {
            throw IllegalArgumentException(
                "module sourcePrefix must be empty or a portable relative logical path")
        }
        this.id = id
        this.name = name
        this.role = role
        this.sourcePrefix = sourcePrefix
        this.organization = organization
        this.packageNamesStorage = ArrayList<String>(packageNames)
        this.dependencyIdsStorage = ArrayList<String>(dependencyIds)
    }

    public prop packageNames: ReadOnlyList<String> { get() { packageNamesStorage } }
    public prop dependencyIds: ReadOnlyList<String> { get() { dependencyIdsStorage } }
}
