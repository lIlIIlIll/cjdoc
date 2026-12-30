protected package cjdoc.documentation.i18n

import cjdoc.documentation.comments.{localizedCommentFeatures, parseAdmonitionsOnlyComment, parseLocalizedComment}
import cjdoc.binding.reportCommentStructures
import cjdoc.binding.{DocumentationSet, SymbolDoc}
import cjdoc.documentation.comments.isAdmonitionKind

import cjdoc.source.Diagnostic
import cjdoc.documentation.comments.{DocComment, LocalizedCommentItem}
import cjdoc.model as public_model
import cjdoc.model.{parameterMatchesSubject, parameterSubjectDisplay}
import std.collection.*
import std.fs.*

private func localizedParameterExists(symbol: SymbolDoc, name: String): Bool {
    for (parameter in symbol.parameters) {
        if (parameterMatchesSubject(symbol.kind, parameter.name, name)) { return true }
    }
    false
}

internal func localizedSingleField(kind: String): Bool {
    match (kind) {
        case "summary" | "description" | "param" | "return" | "deprecated" => true
        case _ => false
    }
}

internal func validateLocalizedItems(documentation: DocumentationSet, symbol: SymbolDoc,
    comment: DocComment): Unit {
    let fields = HashMap<String, LocalizedCommentItem>()
    for (item in comment.languageItems) {
        let tag = item.tag
        if (isAdmonitionKind(tag.name)) {
            item.fieldId = match (item.entryId) {
                case Some(id) => symbol.id + ":doc:" + tag.name + ":author-" + id
                case None => ""
            }
            tag.entryId = item.entryId
            tag.source = item.source
        } else {
            item.fieldId = symbol.id + ":doc:" + tag.name + ":" + tag.subject
        }
        if (tag.name == "param" && !localizedParameterExists(symbol, tag.subject)) {
            item.state = "invalid"
            documentation.diagnostics.add(Diagnostic("error", "CJDOC3109",
                "language " + item.language.getOrDefault({ => "unknown" }) + ": unknown parameter '" + tag.subject + "'",
                source: item.source, symbolId: Some(symbol.id)))
        }
        if (localizedSingleField(tag.name)) {
            // Keep the authored field ID on the wire, but count aliases as one slot.
            let subject = if (tag.name == "param") { parameterSubjectDisplay(symbol.kind, tag.subject) }
                else { tag.subject }
            let key = tag.name + ":" + subject + ":" + item.language.getOrDefault({ => "" })
            match (fields.get(key)) {
                case Some(first) =>
                    first.state = "conflict"; item.state = "conflict"
                    documentation.diagnostics.add(Diagnostic("error", "CJDOC3106",
                        "duplicate documentation field " + tag.name + " '" + subject +
                        "' for language " + item.language.getOrDefault({ => "unknown" }),
                        source: item.source, symbolId: Some(symbol.id)))
                case None => fields[key] = item
            }
        }
        if (tag.description.trimAscii().isEmpty() && item.state == "valid") {
            if (isAdmonitionKind(tag.name)) {
                item.state = if (item.entryId.isSome()) { "empty" } else { "invalid" }
                documentation.diagnostics.add(Diagnostic("error", "CJDOC3117",
                    "@" + tag.name + " requires non-empty documentation",
                    source: item.source, symbolId: Some(symbol.id)))
            } else {
                item.state = "empty"
            }
        }
    }
    // The compatibility view describes only the owning input's default language.
    // All other definitions remain available to the public IR and validation.
    for (item in comment.languageItems) {
        let tag = item.tag
        if (tag.name == "deprecated") { comment.deprecated = Some("") }
        if (item.language != comment.defaultLanguage || item.state != "valid") { continue }
        match (tag.name) {
            case "param" => comment.params.add(tag)
            case "return" => comment.returns = Some(tag); comment.returnTagCount++
            case "throws" => comment.throwsTags.add(tag)
            case "see" => comment.see.add(tag)
            case "example" => comment.examples.add(tag)
            case "deprecated" => comment.deprecated = Some(tag.description)
            case "summary" | "description" | "note" | "warning" | "danger" => ()
            case _ => comment.contracts.add(tag)
        }
    }
}

protected func prepareDocumentationLanguages(documentation: DocumentationSet, projectRoot: String,
    configured: ?public_model.DocumentationLanguageOptions): Unit {
    let root = canonicalize(projectRoot).toString()
    let rootOptions = if (configured.isSome()) { configured } else { loadDocumentationLanguages(root) }
    let profiles = HashMap<String, ?public_model.DocumentationLanguageOptions>()
    let roots = HashMap<String, String>()
    for (origin in documentation.sourceFileOrigins) { roots[origin.moduleId] = origin.actualRoot }
    for (module in documentation.modules) {
        let inputRoot = roots.get(module.id).getOrDefault({ => root })
        var profile = if (inputRoot == root) { rootOptions } else { loadDocumentationLanguages(inputRoot) }
        if (profile.isNone() && module.role == "workspace") { profile = rootOptions }
        profiles[module.id] = profile
    }
    reportCommentStructures(documentation)
    for (symbol in documentation.symbols) {
        if (let Some(comment) <- symbol.documentation) {
            validateDeclarationGroup(documentation, symbol, comment)
            validateDeclarationTags(documentation, symbol, comment)
            let noOptions: ?public_model.DocumentationLanguageOptions = None
            let options = profiles.get(symbol.moduleId).getOrDefault({ => noOptions })
            var admonitionsOnly = false
            if (options.isNone()) {
                let (hasAdmonitions, hasOtherLocalizedFields) = localizedCommentFeatures(comment)
                if (!hasAdmonitions && !hasOtherLocalizedFields) { continue }
                admonitionsOnly = hasAdmonitions && !hasOtherLocalizedFields
            }
            let language = options.map({ profile => profile.defaultLanguage })
            let localized = if (admonitionsOnly) {
                parseAdmonitionsOnlyComment(comment, documentation.diagnostics, symbol.id)
            } else {
                parseLocalizedComment(comment, language, documentation.diagnostics, symbol.id)
            }
            if (let Some(profile) <- options) {
                for (item in localized.languageItems) {
                    if (let Some(selected) <- item.language) {
                        if (!profile.languages.toArray().contains(selected)) {
                            item.highlightEligible = false
                            documentation.diagnostics.add(Diagnostic("warning", "CJDOC3104",
                                "language " + selected + " is not configured for this input; author text retained",
                                source: item.source, symbolId: Some(symbol.id)))
                        }
                    }
                }
            }
            if (language.isNone() && localized.localizationScope != "admonitions") {
                for (item in localized.languageItems) {
                    if (item.language.isNone() && !item.tag.description.isEmpty()) {
                        documentation.diagnostics.add(Diagnostic("error", "CJDOC3105",
                            "unqualified documentation requires an explicit default-language",
                            source: item.source, symbolId: Some(symbol.id)))
                        break
                    }
                }
            }
            validateLocalizedItems(documentation, symbol, localized)
            symbol.documentation = Some(localizedDefaultView(localized))
        }
    }
    validateDeclarationGroupTitles(documentation)
}
private func localizedDefaultView(value: DocComment): DocComment {
    var summary = ""
    var description = ""
    if (value.localizationScope == "admonitions") {
        // Prompt-only localization leaves the original body outside language
        // selection; preserve it when rebuilding the compatibility view.
        summary = value.summaryMarkdown
        description = value.descriptionMarkdown
    } else {
        for (item in value.languageItems) {
            if (item.language != value.defaultLanguage || item.state != "valid") { continue }
            if (item.tag.name == "summary") { summary = item.tag.description }
            if (item.tag.name == "description") { description = item.tag.description }
        }
    }
    if (summary == value.summaryMarkdown && description == value.descriptionMarkdown) { return value }
    let result = DocComment(value.raw, summary, description)
    result.defaultLanguage = value.defaultLanguage; result.commentSource = value.commentSource
    result.localizationScope = value.localizationScope
    result.languageItems.add(all: value.languageItems)
    result.params.add(all: value.params); result.examples.add(all: value.examples)
    result.admonitions.add(all: value.admonitions)
    result.returns = value.returns; result.returnTagCount = value.returnTagCount
    result.throwsTags.add(all: value.throwsTags); result.see.add(all: value.see)
    result.replacements.add(all: value.replacements)
    result.contracts.add(all: value.contracts)
    result.since = value.since; result.version = value.version; result.deprecated = value.deprecated
    result.authors.add(all: value.authors)
    // Policy facts must survive the compatibility view, or a rule would see an
    // author tag that no longer exists in the tree being evaluated.
    result.occurrences = value.occurrences
    result.fieldValues.add(all: value.fieldValues)
    result.problems.add(all: value.problems)
    result
}
