protected package cjdoc.cli

import cjdoc.filesystem.readTextBounded
import cjdoc.manifest.{decodeTomlString, tomlAssignmentString}
import cjdoc.render.reading.ApiOrderOptions
import std.collection.*
import std.convert.Parsable
import std.fs.*

// One project-root `cjdoc.toml` feeds both the documented per-table policies
// and the common CLI defaults. The file is validated as a whole so a misspelled
// table or key fails before generation, even when a CLI flag overrides the value
// that could not be read. Tables that already have an owning reader keep their
// own key-level rules and error text; this scanner only checks that the table
// itself exists and that its key names are spelled as that reader expects.
internal let PROJECT_CONFIG_MAX_BYTES: Int64 = 256 * 1024
internal let PROJECT_CONFIG_LIST_MAX_VALUES: Int64 = 256

internal class ProjectOutputPolicy {
    let formats = ArrayList<String>()
    var directory: ?String = None
    var agentFull: ?Bool = None
    var htmlFontSans: ?String = None
    var htmlFontMono: ?String = None
}

internal class ProjectAnalysisPolicy {
    var audience: ?String = None
    var jobs: ?Int64 = None
    var lintProfile: ?String = None
    var includePathDependencies: ?Bool = None
    var includeCachedDependencies: ?Bool = None
    var cjpmCache: ?String = None
    var cacheDirectory: ?String = None
    var noCache: ?Bool = None
    let cfg = ArrayList<(String, String)>()
    let dependencySources = ArrayList<(String, String)>()
}

internal class ProjectApiOrderGroup {
    var id: ?String = None
    var title: ?String = None
    let kinds = ArrayList<String>()
}

internal class ProjectApiOrderScope {
    let scope: String
    let order = ArrayList<String>()
    var within: ?String = None
    let groups = ArrayList<ProjectApiOrderGroup>()

    init(scope: String) { this.scope = scope }
}

internal class ProjectCliConfig {
    let output = ProjectOutputPolicy()
    let analysis = ProjectAnalysisPolicy()
    var semanticMode: ?String = None
    var apiOrderBase: ?String = None
    let apiOrderScopes = ArrayList<ProjectApiOrderScope>()
    var apiOrder: ?ApiOrderOptions = None
    var apiOrderAnySetting = false
}

internal func apiOrderScopeAllowed(scope: String): Bool {
    scope == "package" || scope == "members.class" || scope == "members.struct" ||
        scope == "members.interface" || scope == "members.enum"
}

internal func apiOrderTableScope(kind: String): String {
    let rest = kind.removePrefix("api-order.")
    if (rest.endsWith(".sections")) { return rest[..rest.size - ".sections".size] }
    rest
}

internal func projectConfigFailure(detail: String): IllegalArgumentException {
    IllegalArgumentException("cjdoc.toml: " + detail)
}

private func projectConfigValues(allowed: Array<String>): String {
    let joined = StringBuilder()
    var first = true
    for (candidate in allowed) {
        if (!first) { joined.append(", ") }
        joined.append(candidate)
        first = false
    }
    joined.toString()
}

internal func projectConfigScalar(code: String, equals: Int64): String {
    code[equals + 1..].trimAscii()
}

internal func projectConfigString(code: String, equals: Int64, setting: String): String {
    let decoded = tomlAssignmentString(code, equals)
    if (decoded.invalid || decoded.value.isNone()) {
        throw projectConfigFailure(setting + " requires a quoted string")
    }
    decoded.value.getOrThrow()
}

internal func projectConfigNonEmptyString(code: String, equals: Int64, setting: String): String {
    let value = projectConfigString(code, equals, setting)
    if (value.trimAscii().isEmpty()) {
        throw projectConfigFailure(setting + " requires a non-empty value")
    }
    value
}

internal func projectConfigBoolean(code: String, equals: Int64, setting: String): Bool {
    let value = projectConfigScalar(code, equals)
    if (value == "true") { return true }
    if (value == "false") { return false }
    throw projectConfigFailure(setting + " must be true or false")
}

internal func projectConfigInteger(code: String, equals: Int64, setting: String,
    minimum: Int64, maximum: Int64): Int64 {
    let value = projectConfigScalar(code, equals)
    if (value.isEmpty()) { throw projectConfigFailure(setting + " requires an integer") }
    for (byte in value.toArray()) {
        if (byte < b'0' || byte > b'9') { throw projectConfigFailure(setting + " requires an integer") }
    }
    let parsed = try {
        Int64.parse(value)
    } catch (_: Exception) {
        throw projectConfigFailure(setting + " is out of range")
    }
    if (parsed < minimum || parsed > maximum) {
        throw projectConfigFailure(setting + " must be in " + minimum.toString() + ".." +
            maximum.toString())
    }
    parsed
}

internal func projectConfigEnum(code: String, equals: Int64, setting: String,
    allowed: Array<String>): String {
    let value = projectConfigString(code, equals, setting)
    for (candidate in allowed) {
        if (candidate == value) { return value }
    }
    throw projectConfigFailure(setting + " must be " + projectConfigValues(allowed))
}

// Paths in the project configuration are project-root relative; the invocation
// directory never changes what they select.
internal func projectConfigPath(projectRoot: String, value: String): String {
    if (Path(value).isAbsolute()) { return value }
    Path(projectRoot).join(value).toString()
}

internal func projectConfigPathSetting(code: String, equals: Int64, setting: String,
    projectRoot: String): String {
    projectConfigPath(projectRoot, projectConfigNonEmptyString(code, equals, setting))
}

// Only the tables this scanner owns decide CLI defaults. `[i18n]`, `[lint]`,
// `[coverage]`, `[highlight]`, `[limits]`, metadata and source registrations
// keep their existing readers, including their own unknown-key diagnostics.
internal func projectConfigOwnsKeys(kind: String): Bool {
    kind == "docs" || kind == "docs.pages" || kind == "docs.pages.sections" ||
        kind == "docs.packages" || kind == "docs.packages.package" ||
        kind == "external-docs" || kind == "output" || kind == "analysis" ||
        kind == "semantic" || kind == "api-order" || kind.startsWith("api-order.")
}

internal func projectConfigKeyAllowed(kind: String, key: String): Bool {
    if (kind == "analysis" || kind == "output" || kind == "semantic") { return true }
    if (kind == "api-order") { return key == "base" }
    if (kind.startsWith("api-order.") && kind.endsWith(".sections")) {
        return key == "id" || key == "title" || key == "kinds"
    }
    if (kind.startsWith("api-order.")) { return key == "order" || key == "within" }
    if (key.isEmpty()) { return false }
    match (kind) {
        case "docs" => key == "index" || key == "index-source"
        case "docs.pages" => key == "source" || key == "path" || key == "route" ||
            key == "title" || key == "id" || key == "language" || key == "kind" ||
            key == "package"
        case "docs.packages.package" => key == "source" || key == "path" || key == "overview"
        case "external-docs" => key == "index" || key == "base-url" || key == "version"
        // Package names and stable section identifiers are the keys themselves.
        case "docs.packages" | "docs.pages.sections" => true
        case _ => true
    }
}

// Decode only the first key component: a quoted dot stays part of the name.
internal func projectConfigRootKey(key: String): String {
    let text = key.trimAscii()
    if (text.startsWith("\"") || text.startsWith("'")) {
        let decoded = decodeTomlString(text, 0)
        if (decoded.invalid) { return "" }
        if (decoded.value.isSome()) { return decoded.value.getOrThrow() }
        return ""
    }
    text.split(".", 2)[0].trimAscii()
}

internal func loadProjectCliConfig(projectRoot: String): ProjectCliConfig {
    let path = Path(projectRoot).join("cjdoc.toml")
    if (!exists(path)) { return ProjectCliConfig() }
    configFromFile(path, projectRoot, apiOrderOnly: false)
}

internal func loadApiOrderConfig(path: String): ProjectCliConfig {
    let file = Path(path)
    if (!exists(file)) {
        throw IllegalArgumentException("--api-order-config file is unavailable")
    }
    try {
        configFromFile(file, Path(".").toString(), apiOrderOnly: true)
    } catch (error: IllegalArgumentException) {
        throw IllegalArgumentException("--api-order-config: " +
            error.message.removePrefix("cjdoc.toml: "))
    }
}

private func configFromFile(path: Path, projectRoot: String, apiOrderOnly!: Bool): ProjectCliConfig {
    let text = try {
        readTextBounded(path, PROJECT_CONFIG_MAX_BYTES)
    } catch (_: Exception) {
        throw projectConfigFailure("configuration is unavailable or exceeds 256 KiB")
    }
    let scanner = ProjectConfigScanner()
    scanner.apiOrderOnly = apiOrderOnly
    scanner.scan(text, projectRoot)
    let config = scanner.finish()
    if (apiOrderOnly && config.apiOrder.isNone()) {
        throw projectConfigFailure("the file must contain [api-order] settings")
    }
    config
}
