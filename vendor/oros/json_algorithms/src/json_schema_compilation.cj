/* Adapted for Oros from yjson 419990fa8978f45ae2537c06b598bccb61e960e0.
 * Apache-2.0: see third_party/yjson/LICENSE in the source distribution. */
package oros_json_algorithms

import oros.json.*

import std.collection.*

func compileJsonSchemaResourceGraph(root: JsonNode,
    resolver: Option<UriResolver>, limits: JsonSchemaLimits,
    externalRoots: ArrayList<(String, JsonNode)>): HashMap<String, JsonSchemaResource> {
    let resources = HashMap<String, JsonSchemaResource>()
    let pending = ArrayList<String>()
    let scheduled = HashSet<String>()
    indexJsonSchemaCompiledResources(root, "", resources)
    collectJsonSchemaResourceDependencies(root, "", resources, pending, scheduled)
    var cursor: Int64 = 0
    var resolutions: Int64 = 0
    while (cursor < pending.size) {
        let uri = pending[cursor]
        cursor++
        if (resources.get(uri).isSome()) { continue }
        match (resolver) {
            case Some(source) =>
                resolutions++
                enforceWorkLimit(resolutions, limits.maxRefResolutions,
                    "compile-time reference resolutions")
                match (source.resolve(uri)) {
                    case Some(resolved) =>
                        let detached = resolved.deepCopy()
                        validateJsonSchemaDocument(detached, "#")
                        let base = stripJsonSchemaFragment(jsonSchemaResourceBase(detached, uri))
                        resources[uri] = JsonSchemaResource(detached, base)
                        externalRoots.add((uri, detached))
                        indexJsonSchemaCompiledResources(detached, uri, resources)
                        collectJsonSchemaResourceDependencies(detached, uri, resources, pending, scheduled)
                    case None => ()
                }
            case None => ()
        }
    }
    resources
}

private func collectJsonSchemaResourceDependencies(node: JsonNode,
    inheritedBase: String, resources: HashMap<String, JsonSchemaResource>,
    pending: ArrayList<String>, scheduled: HashSet<String>): Unit {
    match (node) {
        case objectValue: JsonObject =>
            var base = inheritedBase
            match (objectValue.get("$id")) {
                case Some(idValue) => base = stripJsonSchemaFragment(
                    resolveJsonSchemaUri(inheritedBase, idValue.asString()))
                case None => ()
            }
            for (keyword in ["$ref", "$dynamicRef", "$schema"]) {
                match (objectValue.get(keyword)) {
                    case Some(referenceValue) => if (referenceValue.kind() == JsonKind.String) {
                        let absolute = resolveJsonSchemaUri(base, referenceValue.asString())
                        let uri = stripJsonSchemaFragment(absolute)
                        if (!uri.isEmpty() && uri != stripJsonSchemaFragment(base) &&
                            !jsonSchemaKnownMetaResource(uri) &&
                            resources.get(uri).isNone() &&
                            !scheduled.contains(uri)) {
                            scheduled.add(uri)
                            pending.add(uri)
                        }
                    }
                    case None => ()
                }
            }
            for (child in jsonSchemaChildSchemas(objectValue)) {
                collectJsonSchemaResourceDependencies(child, base, resources, pending, scheduled)
            }
        case _ => ()
    }
}

private func indexJsonSchemaCompiledResources(node: JsonNode,
    inheritedBase: String, resources: HashMap<String, JsonSchemaResource>): Unit {
    match (node) {
        case objectValue: JsonObject =>
            var base = inheritedBase
            match (objectValue.get("$id")) {
                case Some(idValue) =>
                    base = stripJsonSchemaFragment(resolveJsonSchemaUri(
                        inheritedBase, idValue.asString()))
                    if (!base.isEmpty() && resources.get(base).isNone()) {
                        resources[base] = JsonSchemaResource(node, base)
                    }
                case None => ()
            }
            for (child in jsonSchemaChildSchemas(objectValue)) {
                indexJsonSchemaCompiledResources(child, base, resources)
            }
        case _ => ()
    }
}

private func jsonSchemaKnownMetaResource(uri: String): Bool {
    uri == "https://json-schema.org/draft/2020-12/schema"
}

// The three groups below are the single source of truth for recognized
// child-schema locations. Compilation, regex collection, anchor lookup and
// construction-time document validation all traverse these same groups.
// They are package-level constants so traversal allocates nothing per schema.
let JSON_SCHEMA_SINGLE_CHILD_KEYWORDS: Array<String> = [
    "additionalProperties", "contains", "contentSchema", "else", "if", "items",
    "not", "propertyNames", "then", "unevaluatedItems", "unevaluatedProperties"]

let JSON_SCHEMA_ARRAY_CHILD_KEYWORDS: Array<String> = ["allOf", "anyOf", "oneOf", "prefixItems"]

let JSON_SCHEMA_MAP_CHILD_KEYWORDS: Array<String> = [
    "$defs", "definitions", "dependentSchemas", "patternProperties", "properties"]

func jsonSchemaChildSchemas(objectValue: JsonObject): ArrayList<JsonNode> {
    let result = ArrayList<JsonNode>()
    for (keyword in JSON_SCHEMA_SINGLE_CHILD_KEYWORDS) {
        match (objectValue.get(keyword)) { case Some(child) => result.add(child); case None => () }
    }
    for (keyword in JSON_SCHEMA_ARRAY_CHILD_KEYWORDS) {
        match (objectValue.get(keyword)) {
            case Some(children) =>
                let array = children.asArray()
                for (index in 0..array.size()) { result.add(array[index]) }
            case None => ()
        }
    }
    for (keyword in JSON_SCHEMA_MAP_CHILD_KEYWORDS) {
        match (objectValue.get(keyword)) {
            case Some(children) =>
                let object = children.asObject()
                for (index in 0..object.size()) { result.add(object.valueAt(index)) }
            case None => ()
        }
    }
    result
}

private const MaxSchemaTables: Int64 = 64

func compileJsonSchemaRegexes(document: JsonNode,
    externalRoots: ArrayList<(String, JsonNode)>, limits: JsonSchemaLimits): HashMap<String, LinearRegex> {
    let result = HashMap<String, LinearRegex>()
    let budget = LinearRegexBudget(limits.maxRegexSteps, "JSON Schema regex compilation steps")
    collectJsonSchemaRegexes(document, result, budget)
    for ((_, resource) in externalRoots) { collectJsonSchemaRegexes(resource, result, budget) }
    // Mandatory compilation goes first. Equal shares make selection independent of hash iteration order.
    if (result.size > 0 && result.size <= MaxSchemaTables) {
        let allowance = budget.remaining / result.size
        for (pattern in result.keys().toArray()) {
            result[pattern] = result[pattern].forSchema(allowance)
        }
    }
    result
}

private func collectJsonSchemaRegexes(node: JsonNode,
    result: HashMap<String, LinearRegex>, budget: LinearRegexBudget): Unit {
    match (node) {
        case objectValue: JsonObject =>
            match (objectValue.get("pattern")) {
                case Some(patternValue) => compileJsonSchemaRegex(patternValue.asString(), result, budget)
                case None => ()
            }
            match (objectValue.get("patternProperties")) {
                case Some(patternProperties) =>
                    let patterns = patternProperties.asObject()
                    for (index in 0..patterns.size()) {
                        compileJsonSchemaRegex(patterns.nameAt(index), result, budget)
                    }
                case None => ()
            }
            for (child in jsonSchemaChildSchemas(objectValue)) {
                collectJsonSchemaRegexes(child, result, budget)
            }
        case _ => ()
    }
}

private func compileJsonSchemaRegex(pattern: String,
    result: HashMap<String, LinearRegex>, budget: LinearRegexBudget): Unit {
    if (result.get(pattern).isNone()) { result[pattern] = LinearRegex.compile(pattern, budget) }
}
