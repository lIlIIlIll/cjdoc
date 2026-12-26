protected package cjdoc.render.reading

import cjdoc.model.{SourceRange, SymbolDoc}
import cjdoc.render.routes.label
import std.collection.*
import std.sort.sort

// Presentation-only reading order. Symbols keep their identity, routes and
// visibility; only the section a reader sees them under changes.
public class ApiOrderGroup {
    public let id: String
    public let kinds: Array<String>
    public let title: String

    public init(id: String, kinds: Array<String>, title: String) {
        this.id = id
        this.kinds = kinds
        this.title = title
    }
}

public class ApiOrderScope {
    public let scope: String
    public let order: Array<String>
    public let within: String
    public let groups: Array<ApiOrderGroup>

    public init(scope: String, order!: Array<String> = [], within!: String = "",
        groups!: Array<ApiOrderGroup> = []) {
        this.scope = scope
        this.order = order
        this.within = within
        this.groups = groups
    }
}

protected let API_ORDER_SCOPES = ["package", "members.class", "members.struct",
    "members.interface", "members.enum"]

public class ApiOrderOptions {
    private let plans = HashMap<String, ApiSectionPlan>()
    private let stdlibBase: Bool
    protected let cacheKey: String

    public init(base!: String = "default", scopes!: Array<ApiOrderScope> = []) {
        if (base != "default" && base != "stdlib") { throw apiOrderError("unknown base '${base}'") }
        let stdlib = base == "stdlib"
        stdlibBase = stdlib
        let keyBuilder = StringBuilder()
        keyBuilder.append("base=${base};")
        for (scope in scopes) {
            if (plans.contains(scope.scope)) { throw apiOrderError("duplicate scope '${scope.scope}'") }
            plans[scope.scope] = ApiSectionPlan(scope, stdlib)
            keyBuilder.append("scope=${scope.scope}|within=${scope.within}|order=")
            for (item in scope.order) { keyBuilder.append("${item},") }
            keyBuilder.append("|groups=")
            for (group in scope.groups) {
                keyBuilder.append("${group.id}:${group.title}:")
                for (kind in group.kinds) { keyBuilder.append("${kind},") }
                keyBuilder.append(";")
            }
            keyBuilder.append(";")
        }
        cacheKey = keyBuilder.toString()
        if (stdlib) {
            for (name in API_ORDER_SCOPES) {
                if (!plans.contains(name)) { plans[name] = ApiSectionPlan(ApiOrderScope(name), true) }
            }
        }
    }

    /**
     * Deterministic public predicate: the base preset or any explicit scope
     * installs presentation plans; without either, output is unchanged.
     */
    public func isConfigured(): Bool { plans.size > 0 }

    /** True when this exact scope has an installed plan. */
    public func has(scope: String): Bool { plans.contains(scope) }

    /**
     * Whether the standard-library reading profile is selected. The document
     * order rules (declaration blocks, parameter order, example placement) are
     * part of that profile rather than of any single section's order.
     */
    public func usesStandardLibraryProfile(): Bool { stdlibBase }

    /** Ordered plan for one scope; empty when the base leaves it unconfigured. */
    internal func plan(scope: String): ?ApiSectionPlan { plans.get(scope) }
}

public func apiOrderPlan(options: ApiOrderOptions, scope: String): ?ApiSectionPlan {
    options.plan(scope)
}

private func apiOrderError(message: String): IllegalArgumentException {
    IllegalArgumentException("api-order: " + message)
}

private func section(id: String): ApiOrderGroup { ApiOrderGroup(id, [id], "") }

private func section(id: String, kinds: Array<String>): ApiOrderGroup {
    ApiOrderGroup(id, kinds, "")
}

protected func apiOrderAtoms(scope: String): Array<String> {
    if (scope == "package") {
        return ["class", "exception-class", "error-class", "struct", "interface", "enum",
            "type-alias", "function", "operator", "macro", "property", "const", "let", "var",
            "unknown-variable", "extension", "other"]
    }
    let result = ArrayList<String>(["static-field", "instance-field", "static-property",
        "instance-property", "primary-constructor", "const-constructor", "constructor",
        "static-method", "instance-method", "operator", "enum-case", "expression"])
    result.add(all: ["nested-class", "nested-struct", "nested-interface", "nested-enum",
        "extension", "other"])
    result.toArray()
}

// Aggregate shapes of the shipped bases. An aggregate's kind order only matters
// inside a base-defined section, never for a user section.
private func baseSections(scope: String, stdlib: Bool): Array<ApiOrderGroup> {
    let nested = [section("nested-class"), section("nested-struct"),
        section("nested-interface"), section("nested-enum")]
    let tail = [section("extension"), section("other")]
    let variable = section("variable", ["const", "let", "var", "unknown-variable"])
    let field = section("field", ["static-field", "instance-field"])
    let property = section("property", ["static-property", "instance-property"])
    let method = section("method", ["static-method", "instance-method"])
    let constructors = [section("primary-constructor"), section("const-constructor"),
        section("constructor")]
    if (scope == "package") {
        let classSection = if (stdlib) { section("class") }
            else { section("class", ["class", "exception-class", "error-class"]) }
        if (stdlib) {
            return [variable, section("function", ["function", "operator"]),
                section("type-alias"), section("interface"), classSection, section("enum"),
                section("struct"), section("macro"),
                section("exception", ["exception-class", "error-class"]), section("property"),
                section("extension"), section("other")]
        }
        return [classSection, section("struct"), section("interface"), section("enum"),
            section("type-alias"), section("function", ["function", "operator"]),
            section("macro"), section("property"), variable, section("extension"),
            section("other")]
    }
    if (!stdlib) {
        return combine([
            section("constructor", ["primary-constructor", "const-constructor", "constructor"]),
            property, field, section("method", ["static-method", "instance-method", "operator"]),
            section("enum-case", ["enum-case", "expression"])], nested, tail)
    }
    if (scope == "members.enum") {
        return combine([section("enum-case"), section("expression"), property, method,
            section("operator"), field], constructors, combine(nested, tail, []))
    }
    if (scope == "members.interface") {
        return combine([property, method, section("operator"), field, section("enum-case"),
            section("expression")], constructors, combine(nested, tail, []))
    }
    return combine([field, property], constructors,
        combine([method, section("operator"), section("enum-case"), section("expression")],
            nested, tail))
}

private func declaredIndex(values: ArrayList<String>, id: String): ?Int64 {
    var index: Int64 = 0
    for (item in values) {
        if (item == id) { return Some(index) }
        index++
    }
    None
}

private func combine(first: Array<ApiOrderGroup>, second: Array<ApiOrderGroup>,
    third: Array<ApiOrderGroup>): Array<ApiOrderGroup> {
    let result = ArrayList<ApiOrderGroup>(first)
    result.add(all: second)
    result.add(all: third)
    result.toArray()
}

private func validSectionId(id: String): Bool {
    if (id.isEmpty() || id.size > 64 || id.startsWith("-") || id.endsWith("-")) { return false }
    for (byte in id.toArray()) {
        if ((byte < b'a' || byte > b'z') && (byte < b'0' || byte > b'9') && byte != b'-') {
            return false
        }
    }
    true
}

private func validateCustom(item: ApiOrderGroup, atoms: HashSet<String>,
    reserved: HashSet<String>, claimed: HashSet<String>): Unit {
    if (!validSectionId(item.id) || item.kinds.isEmpty() || reserved.contains(item.id)) {
        throw apiOrderError("invalid or reserved section '${item.id}'")
    }
    if (item.title.trimAscii().isEmpty() || item.title.size > 256) {
        throw apiOrderError("section '${item.id}' requires a title")
    }
    for (byte in item.title.toArray()) {
        if (byte < 32 || byte == 127) {
            throw apiOrderError("invalid title for section '${item.id}'")
        }
    }
    for (kind in item.kinds) {
        if (!atoms.contains(kind)) {
            throw apiOrderError("unknown kind '${kind}' in section '${item.id}'")
        }
        if (!claimed.add(kind)) {
            throw apiOrderError("overlapping kind '${kind}' in section '${item.id}'")
        }
    }
}

/**
 * Resolve one scope into ordered sections. Assignment precedence:
 * custom sections, then explicit atomic `order` entries, then the base shape.
 * Anything a user does not mention keeps its base placement, so ordering can
 * never hide a declaration.
 */
public class ApiSectionPlan {
    private let sections = ArrayList<ApiOrderGroup>()
    private let indexByAtom = HashMap<String, Int64>()
    private let idByAtom = HashMap<String, String>()
    private let scope: String
    private let sortBySource: Bool
    // Extension-contributed members read under `extension` only when the
    // preset says so or the reader explicitly ordered that section; otherwise
    // a custom order must not move them out of their natural kind.
    private let extensionSection: Bool

    init(input: ApiOrderScope, stdlib: Bool) {
        scope = input.scope
        if (!API_ORDER_SCOPES.contains(scope)) { throw apiOrderError("unknown scope '${scope}'") }
        if (!["", "name", "source"].contains(input.within)) {
            throw apiOrderError("invalid within '${input.within}'")
        }
        sortBySource = input.within == "source"
        extensionSection = stdlib || input.order.contains("extension")
        let atoms = HashSet<String>()
        let atomList = apiOrderAtoms(scope)
        for (atom in atomList) { let _ = atoms.add(atom) }
        let base = baseSections(scope, stdlib)
        let reserved = HashSet<String>()
        for (atom in atomList) { let _ = reserved.add(atom) }
        let shapes = HashMap<String, ApiOrderGroup>()
        for (item in base) {
            shapes[item.id] = item
            let _ = reserved.add(item.id)
        }
        let claimed = HashSet<String>()
        for (item in input.groups) {
            validateCustom(item, atoms, reserved, claimed)
            shapes[item.id] = item
        }
        let requested = HashSet<String>()
        for (id in input.order) {
            if (!requested.add(id)) { throw apiOrderError("duplicate order entry '${id}'") }
            if (!shapes.contains(id) && !atoms.contains(id)) {
                throw apiOrderError("unknown order entry '${id}' in '${scope}'")
            }
            if (atoms.contains(id) && claimed.contains(id)) {
                throw apiOrderError("kind '${id}' is assigned to a custom section")
            }
        }
        for (item in base) {
            for (kind in item.kinds where !claimed.contains(kind)) {
                idByAtom[kind] = item.id
            }
        }
        for (item in input.groups) {
            for (kind in item.kinds) { idByAtom[kind] = item.id }
        }
        for (id in input.order where atoms.contains(id)) { idByAtom[id] = id }
        let order = ArrayList<String>()
        for (id in input.order where shapes.contains(id)) {
            if (!order.contains(id)) { order.add(id) }
        }
        for (id in input.order where atoms.contains(id)) {
            if (!order.contains(id)) { order.add(id) }
        }
        for (item in input.groups) { if (!order.contains(item.id)) { order.add(item.id) } }
        for (item in base) { if (!order.contains(item.id)) { order.add(item.id) } }
        // "other" is the fallback bucket, so it always reads last.
        match (declaredIndex(order, "other")) {
            case Some(index) => let _ = order.remove(at: index)
            case None => ()
        }
        order.add("other")
        for (id in order) {
            let kept = ArrayList<String>()
            match (shapes.get(id)) {
                case Some(item) =>
                    for (kind in item.kinds) {
                        if (idByAtom.get(kind).getOrDefault({ => "" }) == id) { kept.add(kind) }
                    }
                case None => kept.add(id)
            }
            if (kept.isEmpty()) { continue }
            let index = sections.size
            let shape = shapes.get(id)
            sections.add(ApiOrderGroup(id, kept.toArray(),
                match (shape) { case Some(item) => item.title case None => "" }))
            for (kind in kept) { indexByAtom[kind] = index }
        }
    }

    /**
     * Partition by classified atom. With `extensionAsSection`, members whose
     * resolved owner is an extend declaration read under `extension` instead of
     * their own kind, matching the authoring template's extension placement.
     * The symbol, its page and its identity are untouched.
     */
    protected func partition(symbols: ArrayList<SymbolDoc>,
        index: HashMap<String, SymbolDoc>,
        extensionAsSection!: Bool = false): ArrayList<ApiReadingSection> {
        let buckets = HashMap<String, ArrayList<SymbolDoc>>()
        for (symbol in symbols) {
            let contributedByExtension = extensionAsSection && extensionSection &&
                match (symbol.ownerId) {
                case Some(ownerId) => match (index.get(ownerId)) {
                    case Some(owner) => owner.kind == "extend"
                    case None => false
                }
                case None => false
            }
            let atom = if (contributedByExtension) { "extension" }
                else { apiReadingKind(symbol, scope, index) }
            let id = idByAtom.get(atom).getOrDefault({ => "other" })
            match (buckets.get(id)) {
                case Some(bucket) => bucket.add(symbol)
                case None => buckets[id] = ArrayList<SymbolDoc>([symbol])
            }
        }
        let result = ArrayList<ApiReadingSection>()
        for (item in sections) {
            match (buckets.get(item.id)) {
                case Some(bucket) =>
                    let stable = ArrayList<SymbolDoc>(bucket)
                    sort(stable, lessThan: { left, right =>
                        apiReadingLess(left, right, sortBySource)
                    }, stable: true)
                    result.add(ApiReadingSection(item.id, item.title, stable))
                case None => ()
            }
        }
        result
    }
}

protected class ApiReadingSection {
    public let id: String
    private let customTitle: String
    protected let symbols: ArrayList<SymbolDoc>

    init(id: String, customTitle: String, symbols: ArrayList<SymbolDoc>) {
        this.id = id
        this.customTitle = customTitle
        this.symbols = symbols
    }

    protected func title(locale: String): String {
        if (!customTitle.isEmpty()) { return customTitle }
        apiOrderSectionTitle(id, locale)
    }
}

protected func apiOrderSectionTitle(id: String, locale: String): String {
    let (english, chinese) = match (id) {
        case "class" => ("Classes", "类")
        case "struct" => ("Structs", "结构体")
        case "interface" => ("Interfaces", "接口")
        case "enum" => ("Enums", "枚举")
        case "type-alias" => ("Type aliases", "类型别名")
        case "function" | "method" => ("Functions", "函数")
        case "static-method" => ("Static functions", "静态函数")
        case "instance-method" => ("Instance functions", "实例函数")
        case "variable" => ("Constants and variables", "常量与变量")
        case "const" => ("Constants", "常量")
        case "let" => ("Immutable variables", "不可变变量")
        case "var" => ("Mutable variables", "可变变量")
        case "unknown-variable" => ("Other variables", "其他变量")
        case "field" => ("Member variables", "成员变量")
        case "static-field" => ("Static variables", "静态变量")
        case "instance-field" => ("Instance variables", "实例变量")
        case "property" => ("Properties", "属性")
        case "static-property" => ("Static properties", "静态属性")
        case "instance-property" => ("Instance properties", "实例属性")
        case "primary-constructor" => ("Primary constructors", "主构造函数")
        case "const-constructor" => ("Constant constructors", "const 构造函数")
        case "constructor" => ("Constructors", "构造器")
        case "operator" => ("Operator functions", "操作符函数")
        case "extension" => ("Extensions", "扩展")
        case "enum-case" => ("Enum cases", "枚举项")
        case "expression" => ("Expressions", "表达式")
        case "macro" => ("Macros", "宏")
        case "exception" => ("Exceptions and errors", "异常类")
        case "exception-class" => ("Exceptions", "异常")
        case "error-class" => ("Errors", "错误")
        case "nested-class" => ("Nested classes", "嵌套类")
        case "nested-struct" => ("Nested structs", "嵌套结构体")
        case "nested-interface" => ("Nested interfaces", "嵌套接口")
        case "nested-enum" => ("Nested enums", "嵌套枚举")
        case _ => ("Other declarations", "其他声明")
    }
    label(locale, english, chinese)
}

protected func apiOrderMemberScope(owner: SymbolDoc): String {
    match (owner.kind) {
        case "class" | "struct" | "interface" | "enum" => "members." + owner.kind
        // An extension declaration page has the member layout of a class body.
        case "extend" => "members.class"
        case _ => ""
    }
}

protected func apiReadingLess(left: SymbolDoc, right: SymbolDoc, source: Bool): Bool {
    if (source) {
        if (left.source.path != right.source.path) { return left.source.path < right.source.path }
        if (left.source.start.line != right.source.start.line) {
            return left.source.start.line < right.source.start.line
        }
        if (left.source.start.column != right.source.start.column) {
            return left.source.start.column < right.source.start.column
        }
    }
    if (left.name != right.name) { return left.name < right.name }
    if (left.headerSpelling != right.headerSpelling) {
        return left.headerSpelling < right.headerSpelling
    }
    left.id < right.id
}

private func tokenSpelling(token: String): ?String {
    let parts = token.split(":", 3)
    if (parts.size != 3) { return None }
    Some(parts[2])
}

// Whether `word` appears before the first `stop` token. Signatures are captured
// token witnesses, so this reads what the source declared instead of guessing
// from a rendered name.
private func declaredBefore(symbol: SymbolDoc, word: String, stop: Array<String>): Bool {
    if (symbol.sourceApiSignature.state != "available") { return false }
    for (token in symbol.sourceApiSignature.tokens) {
        match (tokenSpelling(token)) {
            case Some(spelling) =>
                if (spelling == word) { return true }
                if (stop.contains(spelling)) { return false }
            case None => ()
        }
    }
    false
}

private func declaredConstant(symbol: SymbolDoc, word: String, last: Array<String>): Bool {
    if (symbol.sourceApiSignature.state != "available") { return false }
    for (token in symbol.sourceApiSignature.tokens) {
        match (tokenSpelling(token)) {
            case Some(spelling) =>
                if (spelling == word) { return true }
                if (last.contains(spelling)) { return false }
            case None => ()
        }
    }
    false
}

private func variableKeyword(symbol: SymbolDoc): String {
    if (symbol.sourceApiSignature.state != "available") { return "unknown-variable" }
    for (token in symbol.sourceApiSignature.tokens) {
        match (tokenSpelling(token)) {
            case Some(spelling) =>
                if (spelling == "const" || spelling == "let" || spelling == "var") { return spelling }
                if (spelling == "func" || spelling == "init" || spelling == "prop" ||
                    spelling == "class" || spelling == "struct") { break }
            case None => ()
        }
    }
    "unknown-variable"
}

private func lastSegment(value: String): String {
    let head = typeHeadSpelling(value)
    match (head.lastIndexOf(".")) {
        case Some(index) => head[index + 1..].trimAscii()
        case None => head
    }
}

private func exceptionFamily(symbol: SymbolDoc): String {
    if (symbol.kind != "class") { return "" }
    for (relationship in symbol.typeRelationships) {
        if (relationship.kind != "superType") { continue }
        let name = lastSegment(relationship.target.spelling)
        if (name == "Error") { return "error-class" }
        if (name == "Exception") { return "exception-class" }
    }
    ""
}

protected func apiReadingKind(symbol: SymbolDoc, scope: String,
    index: HashMap<String, SymbolDoc>): String {
    if (scope == "package") {
        match (symbol.kind) {
            case "variable" => return variableKeyword(symbol)
            case "function" =>
                return if (declaredBefore(symbol, "operator", ["func"])) { "operator" } else { "function" }
            case "typeAlias" => return "type-alias"
            case "extend" => return "extension"
            case "class" =>
                let family = exceptionFamily(symbol)
                if (!family.isEmpty()) { return family }
                return "class"
            case "struct" | "interface" | "enum" | "macro" | "property" => return symbol.kind
            case _ => return "other"
        }
    }
    let _ = index
    if (isNestedKind(symbol.kind)) { return "nested-" + symbol.kind }
    match (symbol.kind) {
        case "variable" =>
            if (declaredBefore(symbol, "static", ["let", "var"])) { "static-field" } else { "instance-field" }
        case "property" =>
            if (declaredBefore(symbol, "static", ["prop"])) { "static-property" } else { "instance-property" }
        case "constructor" =>
            if (symbol.name != "init") { "primary-constructor" }
            else if (declaredConstant(symbol, "const", ["init"])) { "const-constructor" }
            else { "constructor" }
        case "function" =>
            if (declaredBefore(symbol, "operator", ["func"])) { "operator" }
            else if (declaredBefore(symbol, "static", ["func"])) { "static-method" }
            else { "instance-method" }
        case "enumCase" => "enum-case"
        case "extend" => "extension"
        case _ => "other"
    }
}

private func isNestedKind(kind: String): Bool {
    kind == "class" || kind == "struct" || kind == "interface" || kind == "enum"
}

/**
 * Source-faithful enum declaration block: the enum header plus every captured
 * enum case fragment, sorted by case name. Each fragment is the exact sliced
 * source text (payload types, annotations and `|` all preserved), so rebuilding
 * the block never invents or erases declaration data.
 *
 * Returns an empty list when any case spelling is unavailable; callers then
 * keep the captured header unchanged.
 */
protected func enumDeclarationBlockLines(enumSymbol: SymbolDoc,
    children: ArrayList<SymbolDoc>): ArrayList<String> {
    let cases = ArrayList<SymbolDoc>()
    for (candidate in children) {
        if (candidate.kind == "enumCase") { cases.add(candidate) }
    }
    let lines = ArrayList<String>()
    if (cases.isEmpty()) { return lines }
    for (candidate in cases) {
        if (candidate.headerSpelling.trimAscii().isEmpty()) { return ArrayList<String>() }
    }
    sort(cases, lessThan: { left, right =>
        if (left.name != right.name) { return left.name < right.name }
        left.id < right.id
    }, stable: true)
    lines.add(enumSymbol.headerSpelling.trimAscii() + " {")
    for (candidate in cases) {
        let fragment = candidate.headerSpelling.trimAscii()
        let text = if (fragment.startsWith("|")) { fragment[1..].trimAscii() } else { fragment }
        lines.add("    | " + text)
    }
    match (enumSymbol.enumNonExhaustive) {
        case Some(true) => lines.add("    | ...")
        case _ => ()
    }
    lines.add("}")
    lines
}

// Concrete atoms in the template's declaration order: member variables, then
// properties, then the constructor families, then functions and operators.
// Aggregate section ids ("field", "method") never appear here because
// `apiReadingKind` always returns a concrete atom.
private let DECLARATION_BLOCK_ATOMS = ["static-field", "instance-field",
    "static-property", "instance-property", "primary-constructor", "const-constructor",
    "constructor", "static-method", "instance-method", "operator"]

private func declarationBlockRank(atom: String): Int64 {
    var rank: Int64 = 0
    for (candidate in DECLARATION_BLOCK_ATOMS) {
        if (candidate == atom) { return rank }
        rank++
    }
    rank
}

private func containsRange(outer: SourceRange, inner: SourceRange): Bool {
    if (outer.path != inner.path) { return false }
    let startsAfter = inner.start.line > outer.start.line ||
        (inner.start.line == outer.start.line && inner.start.column >= outer.start.column)
    let endsBefore = inner.end.line < outer.end.line ||
        (inner.end.line == outer.end.line && inner.end.column <= outer.end.column)
    startsAfter && endsBefore
}

/**
 * Source-faithful class or interface declaration block: the captured header plus
 * every declared member fragment in the template's category order. Members the
 * primary constructor declares inline are skipped because the constructor's own
 * signature already contains them; inherited and extension-contributed members
 * are not part of the declaration. Each line keeps the exact captured spelling,
 * so payload types, annotations and modifiers are never rewritten.
 *
 * Returns an empty list when the type cannot be rebuilt faithfully; callers then
 * keep the captured header unchanged.
 */
protected func typeDeclarationBlockLines(typeSymbol: SymbolDoc,
    children: ArrayList<SymbolDoc>, index: HashMap<String, SymbolDoc>): ArrayList<String> {
    let lines = ArrayList<String>()
    // An extension declaration page lists the members the extend block declares,
    // which is the same member layout as a class body.
    if (typeSymbol.kind != "class" && typeSymbol.kind != "interface" &&
        typeSymbol.kind != "extend") { return lines }
    let scope = apiOrderMemberScope(typeSymbol)
    // A primary constructor is a source `constructor` whose name is the type
    // name; only the classifier distinguishes it from init().
    let primaryConstructors = ArrayList<SymbolDoc>()
    for (candidate in children) {
        if (candidate.kind != "constructor") { continue }
        if (apiReadingKind(candidate, scope, index) == "primary-constructor") {
            primaryConstructors.add(candidate)
        }
    }
    let members = ArrayList<(SymbolDoc, String)>()
    for (candidate in children) {
        if (candidate.kind == "enumCase") { continue }
        // Macro-generated members are not source declarations.
        if (candidate.origin.kind != "source") { continue }
        if (candidate.headerSpelling.trimAscii().isEmpty()) { return ArrayList<String>() }
        if (candidate.kind == "variable") {
            var inline = false
            for (constructor in primaryConstructors) {
                if (containsRange(constructor.source, candidate.source)) { inline = true; break }
            }
            if (inline) { continue }
        }
        let atom = apiReadingKind(candidate, scope, index)
        if (!DECLARATION_BLOCK_ATOMS.contains(atom)) { continue }
        members.add((candidate, atom))
    }
    if (members.isEmpty()) { return lines }
    sort(members, lessThan: { left, right =>
        let leftRank = declarationBlockRank(left[1])
        let rightRank = declarationBlockRank(right[1])
        if (leftRank != rightRank) { return leftRank < rightRank }
        apiReadingLess(left[0], right[0], false)
    }, stable: true)
    lines.add(typeSymbol.headerSpelling.trimAscii() + " {")
    for ((member, _) in members) {
        lines.add("    " + member.headerSpelling.trimAscii())
    }
    lines.add("}")
    lines
}
