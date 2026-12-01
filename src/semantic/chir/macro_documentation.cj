protected package cjdoc.semantic.chir

import cjdoc.documentation.comments.parseDocCommentAt
import cjdoc.filesystem.readTextBounded
import cjdoc.source.model.{SourceFileOrigin, SourceSnapshot}
import std.fs.*
import std.collection.*

private let GENERATED_DOCUMENTATION_SUFFIX = ".generated.md"
private let GENERATED_DOCUMENTATION_LIMIT: Int64 = 65536

// Authored documentation is optional and cannot add a declaration. Section
// names bind only to declarations already identified in this file's expansion.
internal func bindChirMacroDocumentation(source: SourceSnapshot, origin: SourceFileOrigin,
    firstGenerated: Int64): Unit {
    if (firstGenerated == source.declarations.size) { return }
    let text = try {
        let input = Path(origin.actualPath)
        let path = Path(origin.actualPath + GENERATED_DOCUMENTATION_SUFFIX)
        let info = FileInfo(path)
        if (info.isSymbolicLink() || !info.isRegular() ||
            canonicalize(path).parent != canonicalize(input).parent) { return }
        readTextBounded(path, GENERATED_DOCUMENTATION_LIMIT)
    } catch (_: Exception) { return }

    let generatedNames = HashMap<String, String>()
    for (i in firstGenerated..source.declarations.size) {
        let declaration = source.declarations[i]
        generatedNames[declaration.sourceKey] = declaration.name
    }
    let targets = HashMap<String, Int64>()
    for (i in firstGenerated..source.declarations.size) {
        let declaration = source.declarations[i]
        let name = match (declaration.ownerSourceKey) {
            case Some(key) =>
                match (generatedNames.get(key)) {
                    case Some(owner) => owner + "." + declaration.name
                    case None => continue
                }
            case None => declaration.name
        }
        targets[name] = if (targets.contains(name)) { -1 } else { i }
    }
    let sections = HashMap<String, String>()
    let duplicated = HashSet<String>()
    var name = ""
    let body = ArrayList<String>()
    for (line in text.split("\n")) {
        if (line.startsWith("## ")) {
            recordGeneratedDocSection(sections, duplicated, name, body)
            name = line[3..].trimAscii()
            body.clear()
        } else {
            body.add(line.trimEnd("\r"))
        }
    }
    recordGeneratedDocSection(sections, duplicated, name, body)

    let spec = source.commentSpecs.get(origin.moduleId)
    for ((selector, content) in sections where !duplicated.contains(selector)) {
        if (let Some(i) <- targets.get(selector) && i >= 0 && !content.trimAscii().isEmpty()) {
            source.declarations[i].documentation = Some(parseDocCommentAt(
                "/**\n" + content + "\n*/", None, spec: spec))
        }
    }
}

private func recordGeneratedDocSection(sections: HashMap<String, String>, duplicates: HashSet<String>,
    name: String, body: ArrayList<String>): Unit {
    if (name.isEmpty()) { return }
    if (sections.contains(name)) {
        let _ = duplicates.add(name)
    } else {
        sections[name] = String.join(body.toArray(), delimiter: "\n")
    }
}
