protected package cjdoc.semantic.chir

import cjdoc.dependency.navigation.{DependencyTypeShape, dependencyTypeShape}
import cjdoc.provider.SourceDeclarationView
import cjdoc.source.model.{SourceDeclaration, SourceImportFacts}
import cjdoc_chir_protocol.*
import std.collection.*

// Compare AST type roles with the worker's structured tree. This is not a type
// checker: if the written spelling and source imports do not identify one
// compiler record, the caller must continue to report ambiguity.
internal func chirOverloadTypeShapes(view: SourceDeclarationView,
    sourceByKey: HashMap<String, SourceDeclaration>): ?Array<DependencyTypeShape> {
    let shapes = ArrayList<DependencyTypeShape>()
    for (parameter in view.parameters) {
        match (dependencyTypeShape(parameter.typeSpelling)) {
            case Some(shape) => shapes.add(shape)
            case None => return None
        }
    }
    // The worker records names, not generic binder identities. Do not use a
    // generic parameter's spelling as evidence for a concrete overload.
    var scopeKey = view.id.serialize()
    while (true) {
        let declaration = match (sourceByKey.get(scopeKey)) {
            case Some(value) => value
            case None => return None
        }
        if (!declaration.genericParameters.isEmpty()) {
            for (shape in shapes) {
                if (chirShapeUsesGenericParameter(shape, declaration.genericParameters)) { return None }
            }
        }
        match (declaration.ownerSourceKey) {
            case Some(ownerKey) => scopeKey = ownerKey
            case None => break
        }
    }
    Some(shapes.toArray())
}

private func chirTypeHeadComponent(head: String): String {
    match (head.indexOf(".")) {
        case Some(index) => head[..index]
        case None => head
    }
}

private func chirShapeUsesGenericParameter(shape: DependencyTypeShape,
    parameters: ArrayList<String>): Bool {
    if ((shape.kind == "named" || shape.kind == "generic") &&
        parameters.contains(chirTypeHeadComponent(shape.head))) { return true }
    for (child in shape.children) {
        if (chirShapeUsesGenericParameter(child, parameters)) { return true }
    }
    false
}

internal func chirOverloadParametersMatch(record: ChirWorkerSignatureRecord, shapes: Array<DependencyTypeShape>, packageName: String, imports: Array<SourceImportFacts>, localTypeNames: Array<String>): Bool {
    var cursor: Int64 = 0
    for (shape in shapes) {
        cursor = chirMatchTypeSubtree(record.types, cursor, 0, shape, packageName, imports, localTypeNames)
        if (cursor < 0) { return false }
    }
    true
}

internal func chirLocalTypeNames(declarations: ReadOnlyList<SourceDeclarationView>, packageName: String): Array<String> {
    let names = ArrayList<String>()
    for (candidate in declarations where candidate.packageName == packageName) {
        if (candidate.kind == "typeAlias" || candidate.kind == "class" ||
            candidate.kind == "interface" || candidate.kind == "struct" || candidate.kind == "enum") {
            names.add(candidate.name)
        }
    }
    names.toArray()
}

internal func chirMatchTypeSubtree(nodes: ArrayList<ChirTypeNode>, index: Int64, depth: Int64,
    shape: DependencyTypeShape, packageName: String, imports: Array<SourceImportFacts>,
    localTypeNames: Array<String>): Int64 {
    if (index >= nodes.size || nodes[index].depth != depth) { return -1 }
    let canonical = nodes[index].qualifiedName
    let matches = match (shape.kind) {
        case "optional" => canonical == "std.core.Option"
        case "function" => canonical == "function"
        case "tuple" => canonical == "tuple"
        case "primitive" => canonical == shape.head || canonical == "std.core." + shape.head
        case "named" | "generic" =>
            chirNamedTypeMatches(shape.head, canonical, packageName, imports, localTypeNames)
        case _ => false
    }
    if (!matches) { return -1 }
    var cursor = index + 1
    for (child in shape.children) {
        cursor = chirMatchTypeSubtree(nodes, cursor, depth + 1, child, packageName, imports,
            localTypeNames)
        if (cursor < 0) { return -1 }
    }
    if (cursor < nodes.size && nodes[cursor].depth > depth) { return -1 }
    cursor
}

// A local declaration takes precedence over implicit core and imported names.
// Without a same-package compiler identity, do not guess the target of an alias.
private func chirNamedTypeMatches(head: String, canonical: String, packageName: String,
    imports: Array<SourceImportFacts>, localTypeNames: Array<String>): Bool {
    if (canonical == packageName + "." + head) { return true }
    let firstComponent = chirTypeHeadComponent(head)
    for (name in localTypeNames) {
        if (name == firstComponent) { return false }
    }
    if (canonical == head || canonical == "std.core." + head) { return true }
    for (fact in imports) {
        let prefix = fact.packagePath()
        let base = if (prefix.isEmpty()) { "" } else { prefix + "." }
        match (fact.kind) {
            case "all" =>
                if (canonical == base + head) { return true }
            case "single" | "alias" =>
                let localName = fact.alias.getOrDefault({ => fact.member })
                if (chirImportNamesType(localName, base + fact.member, head, canonical)) { return true }
            case "multi" =>
                for (item in fact.items) {
                    let components = item.name.split(".")
                    let localName = item.alias.getOrDefault({ => components[components.size - 1] })
                    if (chirImportNamesType(localName, base + item.name, head, canonical)) { return true }
                }
            case _ => ()
        }
    }
    let primitive = match (head) {
        case "Byte" | "std.core.Byte" => "UInt8"
        case "Int" | "std.core.Int" => "Int64"
        case "UInt" | "std.core.UInt" => "UInt64"
        case _ => return false
    }
    canonical == primitive || canonical == "std.core." + primitive
}

private func chirImportNamesType(localName: String, imported: String, head: String, canonical: String): Bool {
    if (head == localName) { return canonical == imported }
    head.startsWith(localName + ".") && canonical == imported + head[localName.size..]
}
