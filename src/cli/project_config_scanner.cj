protected package cjdoc.cli

import cjdoc.dependency.validateDependencySourceName
import cjdoc.manifest.{commentsHeaderCandidate, metadataHeaderCandidate}
import cjdoc.manifest.{
    TomlLineScanner, TomlStringArrayState, collectTomlStrings, tomlAssignmentEquals}
import cjdoc.render as public_render
import cjdoc.render.reading.{ApiOrderGroup, ApiOrderOptions, ApiOrderScope}
import std.collection.*

private class ProjectPendingArray {
    let kind: String
    let key: String
    let values = ArrayList<String>()
    let state = TomlStringArrayState()

    init(kind: String, key: String) {
        this.kind = kind
        this.key = key
    }
}

internal class ProjectConfigScanner {
    let config = ProjectCliConfig()
    let seen = HashSet<String>()
    let parser = TomlLineScanner()
    var kind = "root"
    var identity = ""
    var pageCount: Int64 = 0
    var repositoryCount: Int64 = 0
    let apiOrderSectionCounts = HashMap<String, Int64>()
    let apiOrderDeclaredScopes = HashSet<String>()
    var apiOrderOnly = false
    var currentPage: ?String = None
    private var pending: ?ProjectPendingArray = None
    // Consumer-owned tables may spell an array across lines; those values are
    // their reader's business, so the scanner only skips to the closing line.
    var skippingArrayValue = false

    private func instance(prefix: String, count: Int64): String {
        prefix + "#" + count.toString()
    }

    private func header(inner: String, array: Bool): (String, String) {
        if (inner == "docs") {
            if (array) { throw projectConfigFailure("[[docs]] must be a single table") }
            return ("docs", "")
        }
        if (inner == "docs.pages") {
            if (!array) { throw projectConfigFailure("[[docs.pages]] must be an array of tables") }
            pageCount++
            currentPage = Some(instance("docs.pages", pageCount))
            return ("docs.pages", currentPage.getOrThrow())
        }
        if (inner == "docs.pages.sections") {
            if (array) { throw projectConfigFailure("[docs.pages.sections] must be a single table") }
            let page = match (currentPage) {
                case Some(value) => value
                case None => throw projectConfigFailure(
                    "[docs.pages.sections] requires a preceding [[docs.pages]] entry")
            }
            return ("docs.pages.sections", page)
        }
        if (inner == "docs.packages") {
            if (array) { throw projectConfigFailure("[[docs.packages]] must be a single table") }
            return ("docs.packages", "")
        }
        if (inner.startsWith("docs.packages.")) {
            let name = inner.removePrefix("docs.packages.")
            if (array || name.trimAscii().isEmpty()) {
                throw projectConfigFailure("[docs.packages.<name>] requires a package name")
            }
            return ("docs.packages.package", name)
        }
        if (inner.startsWith("docs.") || inner.startsWith("docs[")) {
            throw projectConfigFailure("unknown table '[" + inner + "]'")
        }
        if (metadataHeaderCandidate(inner)) {
            // Its owning reader validates quoted/dotted paths, table shape,
            // record scope and duplicate definitions without a second grammar.
            return ("metadata", "")
        }
        if (commentsHeaderCandidate(inner)) {
            // `[comments]` has one owning reader too: aliases, field records,
            // translated titles and rules are validated there, so this scanner
            // only refuses the table names it does not recognize.
            return ("comments", "")
        }
        if (inner == "i18n" || inner == "lint" || inner == "highlight" ||
            inner == "coverage" || inner == "coverage.translation") {
            if (array) { throw projectConfigFailure("[[" + inner + "]] must be a single table") }
            return (inner, "")
        }
        if (inner.startsWith("coverage.package.")) {
            let name = inner.removePrefix("coverage.package.")
            if (array || name.trimAscii().isEmpty()) {
                throw projectConfigFailure("[coverage.package.<name>] requires a package name")
            }
            return ("coverage.package", name)
        }
        if (inner.startsWith("coverage")) {
            throw projectConfigFailure("unknown table '[" + inner + "]'")
        }
        if (inner == "limits") {
            if (array) { throw projectConfigFailure("[[limits]] must be a single table") }
            return ("limits", "")
        }
        if (inner.startsWith("limits")) {
            throw projectConfigFailure("[limits] must be a single table without subtables")
        }
        if (inner == "source.repositories") {
            if (!array) {
                throw projectConfigFailure("source.repositories must be an array of tables")
            }
            repositoryCount++
            return ("source.repositories", instance("source.repositories", repositoryCount))
        }
        if (inner == "source" || inner.startsWith("source.") || inner == "sources") {
            throw projectConfigFailure("configure source repositories with [[source.repositories]]")
        }
        if (inner.startsWith("external-docs")) {
            if (array) { throw projectConfigFailure("[external-docs.<name>] must be a single table") }
            if (!inner.startsWith("external-docs.")) {
                throw projectConfigFailure("[external-docs] requires a name: [external-docs.<name>]")
            }
            let name = inner.removePrefix("external-docs.")
            if (name.trimAscii().isEmpty()) {
                throw projectConfigFailure("[external-docs.<name>] requires a name")
            }
            return ("external-docs", name)
        }
        if (inner == "output" || inner == "analysis" || inner == "semantic") {
            if (array) { throw projectConfigFailure("[[" + inner + "]] must be a single table") }
            return (inner, "")
        }
        if (inner == "api-order") {
            if (array) { throw projectConfigFailure("[[api-order]] must be a single table") }
            return ("api-order", "")
        }
        if (inner.startsWith("api-order.")) {
            let rest = inner.removePrefix("api-order.")
            let sections = rest.endsWith(".sections")
            let scopeName = if (sections) { rest[..rest.size - ".sections".size] } else { rest }
            if (!apiOrderScopeAllowed(scopeName)) {
                throw projectConfigFailure("unknown table '[" + inner + "]'")
            }
            if (sections) {
                if (!array) {
                    throw projectConfigFailure("[api-order." + scopeName +
                        ".sections] must be an array of tables")
                }
                if (apiOrderScope(scopeName).isNone()) {
                    config.apiOrderScopes.add(ProjectApiOrderScope(scopeName))
                }
                let ordinal = apiOrderSectionCounts.get(scopeName).getOrDefault({ => 0 }) + 1
                apiOrderSectionCounts[scopeName] = ordinal
                return ("api-order." + scopeName + ".sections", "#" + ordinal.toString())
            }
            if (array) {
                throw projectConfigFailure("[[api-order." + scopeName + "]] must be a single table")
            }
            if (!apiOrderDeclaredScopes.add(scopeName)) {
                throw projectConfigFailure("duplicate table '[api-order." + scopeName + "]'")
            }
            if (apiOrderScope(scopeName).isNone()) {
                config.apiOrderScopes.add(ProjectApiOrderScope(scopeName))
            }
            return ("api-order." + scopeName, scopeName)
        }
        if (inner == "doctest" || inner.startsWith("doctest.")) {
            throw projectConfigFailure(
                "[doctest] is no longer supported; use --check-examples and @example {run}")
        }
        throw projectConfigFailure("unknown table '[" + inner + "]'")
    }

    private func mark(key: String): Unit {
        if (!seen.add(kind + "#" + identity + "|" + key)) {
            throw projectConfigFailure("duplicate setting '" + key + "' in [" + kind + "]")
        }
    }

    private func assignOutput(code: String, equals: Int64, key: String,
        projectRoot: String): Unit {
        let setting = "[output]." + key
        match (key) {
            case "formats" =>
                throw projectConfigFailure(setting + " must be written as an array literal")
            case "directory" =>
                config.output.directory = Some(
                    projectConfigPathSetting(code, equals, setting, projectRoot))
            case "agent-full" =>
                config.output.agentFull = Some(projectConfigBoolean(code, equals, setting))
            case "html-font-sans" =>
                let value = projectConfigString(code, equals, setting)
                if (!public_render.isValidHtmlFontFamilyList(value)) {
                    throw projectConfigFailure(setting + " is not a valid font family list")
                }
                config.output.htmlFontSans = Some(value)
            case "html-font-mono" =>
                let value = projectConfigString(code, equals, setting)
                if (!public_render.isValidHtmlFontFamilyList(value)) {
                    throw projectConfigFailure(setting + " is not a valid font family list")
                }
                config.output.htmlFontMono = Some(value)
            case _ => throw projectConfigFailure("unknown [output] setting '" + key + "'")
        }
    }

    private func assignAnalysis(code: String, equals: Int64, key: String,
        projectRoot: String): Unit {
        let setting = "[analysis]." + key
        match (key) {
            case "cfg" | "dependency-sources" =>
                throw projectConfigFailure(setting + " must be written as an array literal")
            case "audience" =>
                config.analysis.audience = Some(projectConfigEnum(code, equals, setting,
                    ["external", "package", "all"]))
            case "jobs" =>
                config.analysis.jobs = Some(projectConfigInteger(code, equals, setting, 1, 64))
            case "lint-profile" =>
                config.analysis.lintProfile = Some(projectConfigEnum(code, equals, setting,
                    ["off", "standard", "strict"]))
            case "include-path-dependencies" =>
                config.analysis.includePathDependencies = Some(
                    projectConfigBoolean(code, equals, setting))
            case "include-cached-dependencies" =>
                config.analysis.includeCachedDependencies = Some(
                    projectConfigBoolean(code, equals, setting))
            case "cjpm-cache" =>
                config.analysis.cjpmCache = Some(
                    projectConfigPathSetting(code, equals, setting, projectRoot))
            case "cache-dir" =>
                config.analysis.cacheDirectory = Some(
                    projectConfigPathSetting(code, equals, setting, projectRoot))
            case "no-cache" =>
                config.analysis.noCache = Some(projectConfigBoolean(code, equals, setting))
            case _ => throw projectConfigFailure("unknown [analysis] setting '" + key + "'")
        }
    }

    private func assignSemantic(code: String, equals: Int64, key: String): Unit {
        if (key != "mode") {
            throw projectConfigFailure("unknown [semantic] setting '" + key + "'")
        }
        config.semanticMode = Some(projectConfigEnum(code, equals, "[semantic].mode",
            ["source", "chir"]))
    }

    private func apiOrderScope(scope: String): ?ProjectApiOrderScope {
        for (item in config.apiOrderScopes where item.scope == scope) { return Some(item) }
        None<ProjectApiOrderScope>
    }

    private func apiOrderSection(scope: ProjectApiOrderScope,
        identity: String): ?ProjectApiOrderGroup {
        var index: Int64 = 0
        while (index < scope.groups.size) {
            if ("#" + (index + 1).toString() == identity) { return Some(scope.groups[index]) }
            index++
        }
        None<ProjectApiOrderGroup>
    }

    private func assignApiOrder(code: String, equals: Int64, key: String): Unit {
        if (kind == "api-order") {
            if (key != "base") {
                throw projectConfigFailure("unknown [api-order] setting '" + key + "'")
            }
            config.apiOrderBase = Some(projectConfigEnum(code, equals, "[api-order].base",
                ["default", "stdlib"]))
            config.apiOrderAnySetting = true
            return
        }
        let scopeName = apiOrderTableScope(kind)
        let sections = kind.endsWith(".sections")
        if (sections) {
            config.apiOrderAnySetting = true
            let current = apiOrderScope(scopeName).getOrThrow()
            let item = match (apiOrderSection(current, identity)) {
                case Some(value) => value
                case None =>
                    let group = ProjectApiOrderGroup()
                    current.groups.add(group)
                    group
            }
            let setting = "[api-order." + scopeName + ".sections]." + key
            match (key) {
                case "id" => item.id = Some(projectConfigNonEmptyString(code, equals, setting))
                case "title" => item.title = Some(projectConfigNonEmptyString(code, equals, setting))
                case "kinds" =>
                    throw projectConfigFailure(setting + " must be written as an array literal")
                case _ => throw projectConfigFailure("unknown setting in " + setting)
            }
            return
        }
        let current = apiOrderScope(scopeName).getOrThrow()
        let setting = "[api-order." + scopeName + "]." + key
        match (key) {
            case "order" =>
                throw projectConfigFailure(setting + " must be written as an array literal")
            case "within" =>
                current.within = Some(projectConfigEnum(code, equals, setting, ["name", "source"]))
            case _ => throw projectConfigFailure("unknown " + setting)
        }
        config.apiOrderAnySetting = true
    }

    private func assignOwned(code: String, equals: Int64, key: String,
        projectRoot: String): Unit {
        if (!projectConfigKeyAllowed(kind, key)) {
            throw projectConfigFailure("unknown [" + kind + "] setting '" + key + "'")
        }
        match (kind) {
            case "output" => assignOutput(code, equals, key, projectRoot)
            case "analysis" => assignAnalysis(code, equals, key, projectRoot)
            case "semantic" => assignSemantic(code, equals, key)
            case _ => if (kind == "api-order" || kind.startsWith("api-order.")) {
                assignApiOrder(code, equals, key)
            }
        }
    }

    private func assignArray(values: Array<String>, created: ProjectPendingArray,
        projectRoot: String): Unit {
        if (created.kind == "output" && created.key == "formats") {
            if (values.size == 0) {
                throw projectConfigFailure("[output].formats must list at least one format")
            }
            let seenFormats = HashSet<String>()
            for (value in values) {
                if (!isCliDocumentationFormat(value)) {
                    throw projectConfigFailure("[output].formats does not support '" + value + "'")
                }
                if (!seenFormats.add(value)) {
                    throw projectConfigFailure("[output].formats repeats '" + value + "'")
                }
                config.output.formats.add(value)
            }
            return
        }
        if (created.kind == "analysis" && created.key == "cfg") {
            for (value in values) {
                let (name, cfgValue) = splitNamedValue(value, "[analysis].cfg")
                config.analysis.cfg.add((name, cfgValue))
            }
            return
        }
        if (created.kind.startsWith("api-order.")) {
            assignApiOrderArray(values, created)
            return
        }
        if (created.kind == "analysis" && created.key == "dependency-sources") {
            for (value in values) {
                let (name, path) = splitNamedValue(value, "[analysis].dependency-sources")
                if (path.trimAscii().isEmpty()) {
                    throw projectConfigFailure(
                        "[analysis].dependency-sources requires NAME=PATH")
                }
                let input = try {
                    let resolved = projectConfigPath(projectRoot, path)
                    validateDependencySourceName(name)
                    (name, resolved)
                } catch (error: IllegalArgumentException) {
                    throw projectConfigFailure(
                        "[analysis].dependency-sources: " + error.message)
                }
                for ((existingName, _) in config.analysis.dependencySources) {
                    if (existingName == name) {
                        throw projectConfigFailure(
                            "[analysis].dependency-sources repeats '" + name + "'")
                    }
                }
                config.analysis.dependencySources.add(input)
            }
            return
        }
    }

    private func assignApiOrderArray(values: Array<String>, created: ProjectPendingArray): Unit {
        let scopeName = apiOrderTableScope(created.kind)
        let setting = "[" + created.kind + "]." + created.key
        let seen = HashSet<String>()
        for (value in values) {
            if (value.trimAscii().isEmpty() || !seen.add(value)) {
                throw projectConfigFailure(setting + " repeats '" + value + "'")
            }
        }
        config.apiOrderAnySetting = true
        if (created.kind.endsWith(".sections")) {
            if (created.key != "kinds") {
                throw projectConfigFailure(setting + " must be written as an array literal")
            }
            let current = apiOrderScope(scopeName).getOrThrow()
            let item = match (apiOrderSection(current, identity)) {
                case Some(value) => value
                case None =>
                    let group = ProjectApiOrderGroup()
                    current.groups.add(group)
                    group
            }
            if (values.size == 0) {
                throw projectConfigFailure(setting + " must list at least one kind")
            }
            for (value in values) { item.kinds.add(value) }
            return
        }
        if (created.key != "order") {
            throw projectConfigFailure(setting + " must be written as an array literal")
        }
        let current = apiOrderScope(scopeName).getOrThrow()
        for (value in values) { current.order.add(value) }
    }

    private func collectArray(created: ProjectPendingArray, value: String,
        projectRoot: String): Bool {
        let (complete, exceeded, invalid) = collectTomlStrings(value, created.values,
            PROJECT_CONFIG_LIST_MAX_VALUES, created.state)
        let setting = "[" + created.kind + "]." + created.key
        if (invalid) {
            throw projectConfigFailure(setting + " must be an array of quoted strings")
        }
        if (exceeded) { throw projectConfigFailure(setting + " exceeds 256 entries") }
        if (!complete) { return false }
        assignArray(created.values.toArray(), created, projectRoot)
        true
    }

    private func isOwnedArrayKey(key: String): Bool {
        (kind == "output" && key == "formats") ||
            (kind == "analysis" && (key == "cfg" || key == "dependency-sources")) ||
            (kind.startsWith("api-order.") &&
                (key == "order" || (key == "kinds" && kind.endsWith(".sections"))))
    }

    func scan(text: String, projectRoot: String): Unit {
        for (rawLine in text.split("\n")) {
            match (pending) {
                case Some(created) =>
                    let visible = match (parser.code(rawLine)) {
                        case Some(value) => value
                        case None => throw projectConfigFailure(
                            "array values in cjdoc.toml must use single-line strings")
                    }
                    if (collectArray(created, visible, projectRoot)) { pending = None }
                    continue
                case None => ()
            }
            if (skippingArrayValue) {
                match (parser.code(rawLine)) {
                    case Some(value) =>
                        if (value.trimAscii().endsWith("]")) { skippingArrayValue = false }
                    case None => ()
                }
                continue
            }
            let code = match (parser.code(rawLine)) {
                case Some(value) => value
                case None =>
                    if (kind == "root" || projectConfigOwnsKeys(kind)) {
                        throw projectConfigFailure(
                            "settings in [" + kind + "] must use single-line strings")
                    }
                    continue
            }
            if (code.isEmpty()) { continue }
            if (code.startsWith("[")) {
                let (array, inner) = projectConfigTableHeader(code)
                let (nextKind, nextIdentity) = header(inner, array)
                if (apiOrderOnly && nextKind != "api-order" &&
                    !nextKind.startsWith("api-order.")) {
                    throw projectConfigFailure("only [api-order] tables are allowed")
                }
                kind = nextKind
                identity = nextIdentity
                continue
            }
            let equals = tomlAssignmentEquals(code)
            if (equals.isNone()) {
                if (projectConfigOwnsKeys(kind)) {
                    throw projectConfigFailure("expected a key/value assignment in [" + kind + "]")
                }
                continue
            }
            let position = equals.getOrThrow()
            let key = code[..position].trimAscii()
            if (kind == "root") {
                // Every setting belongs to a table; a stray key is a typo. The
                // two reserved roots keep their documented actionable message.
                let root = projectConfigRootKey(key)
                if (root == "limits") {
                    throw projectConfigFailure(
                        "configure Doc IR limits with [limits]; dotted keys and inline tables are unsupported")
                }
                if (root == "source") {
                    throw projectConfigFailure(
                        "configure source repositories with [[source.repositories]]")
                }
                if (root == "metadata") {
                    throw projectConfigFailure(
                        "metadata definitions must use the supported metadata tables")
                }
                throw projectConfigFailure("unknown top-level setting '" + key + "'")
            }
            if (!projectConfigOwnsKeys(kind)) {
                if (projectConfigScalar(code, position).startsWith("[") &&
                    !projectConfigScalar(code, position).endsWith("]")) {
                    skippingArrayValue = true
                }
                continue
            }
            mark(key)
            if (isOwnedArrayKey(key) && projectConfigScalar(code, position).startsWith("[")) {
                let created = ProjectPendingArray(kind, key)
                if (!collectArray(created, projectConfigScalar(code, position), projectRoot)) {
                    pending = Some(created)
                }
                continue
            }
            assignOwned(code, position, key, projectRoot)
        }
    }

    func finish(): ProjectCliConfig {
        match (pending) {
            case Some(created) => throw projectConfigFailure("[" + created.kind + "]." +
                created.key + " array is not terminated")
            case None => ()
        }
        match ((config.analysis.cacheDirectory, config.analysis.noCache)) {
            case (Some(_), Some(true)) =>
                throw projectConfigFailure(
                    "[analysis] cache-dir and no-cache are mutually exclusive")
            case _ => ()
        }
        resolveApiOrder()
        config
    }

    private func resolveApiOrder(): Unit {
        if (!config.apiOrderAnySetting) { return }
        let scopes = ArrayList<ApiOrderScope>()
        for (scope in config.apiOrderScopes) {
            if (scope.order.isEmpty() && scope.within.isNone() && scope.groups.isEmpty()) {
                continue
            }
            let groups = ArrayList<ApiOrderGroup>()
            for (item in scope.groups) {
                let setting = "[api-order." + scope.scope + ".sections]"
                let id = match (item.id) {
                    case Some(value) => value
                    case None => throw projectConfigFailure(setting + " requires id")
                }
                let title = match (item.title) {
                    case Some(value) => value
                    case None => throw projectConfigFailure(setting + " requires title")
                }
                if (item.kinds.isEmpty()) {
                    throw projectConfigFailure(setting + " requires kinds")
                }
                groups.add(ApiOrderGroup(id, item.kinds.toArray(), title))
            }
            scopes.add(ApiOrderScope(scope.scope, order: scope.order.toArray(),
                within: scope.within.getOrDefault({ => "" }), groups: groups.toArray()))
        }
        let resolved = try {
            ApiOrderOptions(base: config.apiOrderBase.getOrDefault({ => "default" }),
                scopes: scopes.toArray())
        } catch (error: IllegalArgumentException) {
            throw projectConfigFailure(error.message)
        }
        config.apiOrder = Some(resolved)
    }
}

private func projectConfigTableHeader(code: String): (Bool, String) {
    let trimmed = code.trimAscii()
    if (trimmed.startsWith("[[") && trimmed.endsWith("]]") && trimmed.size >= 4) {
        return (true, trimmed[2..trimmed.size - 2].trimAscii())
    }
    if (trimmed.startsWith("[") && trimmed.endsWith("]") && trimmed.size >= 2) {
        return (false, trimmed[1..trimmed.size - 1].trimAscii())
    }
    if (trimmed.startsWith("[[")) {
        throw projectConfigFailure("malformed table header '" + trimmed + "'")
    }
    let inner = if (trimmed.startsWith("[")) { trimmed[1..] } else { trimmed }
    throw projectConfigFailure("malformed table header '" + inner + "'")
}

