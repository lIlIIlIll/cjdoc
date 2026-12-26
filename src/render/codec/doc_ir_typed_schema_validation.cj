protected package cjdoc.render.codec

import cjdoc.model.*
import cjdoc.render.routes.safeRelativePath
import std.collection.*

private func isAsciiLowerHex(byte: Byte): Bool {
    (byte >= b'0' && byte <= b'9') || (byte >= b'a' && byte <= b'f')
}

private func isLowerHexOfLength(value: String, expected: Int64): Bool {
    if (value.size != expected) { return false }
    for (index in 0..value.size) {
        if (!isAsciiLowerHex(value[index])) { return false }
    }
    true
}

private func isValidGithubSegment(segment: String): Bool {
    if (segment.isEmpty()) { return false }
    for (index in 0..segment.size) {
        let byte = segment[index]
        let ok = (byte >= b'A' && byte <= b'Z') || (byte >= b'a' && byte <= b'z') ||
            (byte >= b'0' && byte <= b'9') || byte == b'.' || byte == b'_' || byte == b'-'
        if (!ok) { return false }
    }
    true
}

private func isValidRepositoryUrl(url: String): Bool {
    let prefix = "https://github.com/"
    if (!url.startsWith(prefix)) { return false }
    let rest = url[prefix.size..]
    let parts = rest.split("/")
    parts.size == 2 && isValidGithubSegment(parts[0]) && isValidGithubSegment(parts[1])
}

private func validateRepositoryInfo(repository: RepositoryInfo, path: String): Unit {
    if (!isValidRepositoryUrl(repository.url)) {
        domainFail("${path}.url", "repository url must match https://github.com/<owner>/<repo>")
    }
    if (repository.revision.isEmpty()) {
        domainFail("${path}.revision", "repository revision must not be empty")
    }
}

private func isValidSemanticState(state: String): Bool {
    state == "resolved" || state == "partial" || state == "unavailable" || state == "ambiguous"
}

internal func isValidSymbolId(id: String): Bool {
    id.startsWith("cjdoc:v2:") && id.size > 9
}

internal func isValidModuleId(id: String): Bool {
    id.startsWith("cjdoc:module:v1:") && id.size > 16
}

private func isAdmonitionDocumentShape(markdown: MarkdownNode): Bool {
    markdown.kind == "document" && markdown.children.size == 1 && markdown.children[0].kind == "admonition"
}

private func isValidDocLanguage(language: String): Bool {
    language == "zh-CN" || language == "en"
}

private func isValidSourceRepositoryPath(value: String): Bool {
    if (!safeRelativePath(value)) { return false }
    for (index in 0..value.size) {
        let byte = value[index]
        if (byte < 0x20u8 || byte == 0x7fu8) { return false }
    }
    true
}

private func isValidSourceDigest(value: String): Bool {
    value.startsWith("sha256:") && isLowerHexOfLength(value[7..], 64)
}

private func isValidSourceProvenanceReason(reason: String): Bool {
    match (reason) {
        case "receipt_matched" | "legacy_project_repository" | "no_registration" |
            "no_project_repository" | "missing_receipt" | "unpinned_receipt" |
            "receipt_unavailable" | "invalid_receipt" | "receipt_pin_mismatch" |
            "receipt_repository_mismatch" | "missing_file_record" | "digest_mismatch" |
            "conflicting_registration" | "path_escape" | "invalid_range" |
            "capture_unavailable" | "resource_limit" => true
        case _ => false
    }
}

private func validateSourceProvenanceFields(value: SourceProvenance, path: String): Unit {
    if (value.state != "verified" && value.state != "declared" &&
        value.state != "unavailable" && value.state != "ambiguous") {
        domainFail("${path}.state", "invalid source provenance state")
    }
    if (!isValidSourceProvenanceReason(value.reason)) {
        domainFail("${path}.reason", "invalid source provenance reason")
    }
    if (value.evidenceKind != "caller_pinned_receipt" && value.evidenceKind != "none") {
        domainFail("${path}.evidenceKind", "invalid source provenance evidenceKind")
    }
    if (let Some(repo) <- value.repository) { validateRepositoryInfo(repo, "${path}.repository") }
    if (let Some(repoPath) <- value.repositoryPath) {
        if (!isValidSourceRepositoryPath(repoPath)) {
            domainFail("${path}.repositoryPath", "invalid source repository path")
        }
    }
    if (let Some(digest) <- value.sourceDigest) {
        if (!isValidSourceDigest(digest)) { domainFail("${path}.sourceDigest", "invalid sha256 digest") }
    }
    if (let Some(digest) <- value.normalizedDigest) {
        if (!isValidSourceDigest(digest)) { domainFail("${path}.normalizedDigest", "invalid sha256 digest") }
    }
    if (let Some(digest) <- value.evidenceIdentity) {
        if (!isValidSourceDigest(digest)) { domainFail("${path}.evidenceIdentity", "invalid sha256 digest") }
    }
    match (value.state) {
        case "verified" =>
            let repo = match (value.repository) {
                case Some(r) => r
                case None => domainFail("${path}.repository", "verified provenance requires repository")
            }
            if (value.reason != "receipt_matched" || !isLowerHexOfLength(repo.revision, 40) ||
                value.repositoryPath.isNone() || value.sourceDigest.isNone() ||
                value.normalizedDigest.isNone() || value.evidenceIdentity.isNone() ||
                value.evidenceKind != "caller_pinned_receipt") {
                domainFail(path, "verified provenance violates schema invariants")
            }
        case "declared" =>
            if (value.reason != "legacy_project_repository" || value.repository.isNone() ||
                value.repositoryPath.isNone() || value.sourceDigest.isSome() ||
                value.normalizedDigest.isSome() || value.evidenceIdentity.isSome() ||
                value.evidenceKind != "none") {
                domainFail(path, "declared provenance violates schema invariants")
            }
        case "ambiguous" =>
            if (value.reason != "conflicting_registration" || value.repository.isSome() ||
                value.repositoryPath.isSome() || value.evidenceIdentity.isSome() ||
                value.evidenceKind != "none") {
                domainFail(path, "ambiguous provenance violates schema invariants")
            }
        case _ =>
            if (value.reason == "receipt_matched" || value.reason == "legacy_project_repository" ||
                value.reason == "conflicting_registration" || value.repository.isSome() ||
                value.repositoryPath.isSome() || value.evidenceIdentity.isSome() ||
                value.evidenceKind != "none") {
                domainFail(path, "unavailable provenance violates schema invariants")
            }
    }
}

private func isValidDiagnosticCode(code: String): Bool {
    if (code.size != 9 || !code.startsWith("CJDOC")) { return false }
    for (index in 5..9) {
        if (code[index] < b'0' || code[index] > b'9') { return false }
    }
    true
}

private func isValidTranslationState(state: String): Bool {
    match (state) {
        case "complete" | "fallback" | "empty-fallback" | "conflict-fallback" |
            "empty" | "conflict" | "missing" | "unknown" | "unpaired" => true
        case _ => false
    }
}

private func validateCommentSchemaFields(comment: DocComment, path: String): Unit {
    if (comment.localizationScope != "all" && comment.localizationScope != "admonitions") {
        domainFail("${path}.localizationScope", "invalid localizationScope")
    }
    if (let Some(lang) <- comment.defaultLanguage) {
        if (!isValidDocLanguage(lang)) { domainFail("${path}.defaultLanguage", "invalid language") }
    }
    if (comment.localizationScope == "admonitions" && comment.defaultLanguage.isSome()) {
        domainFail("${path}.defaultLanguage", "admonitions scope requires null defaultLanguage")
    }
    var tagIndex: Int64 = 0
    for (tag in comment.tags) {
        let tagPath = "${path}.tags[${tagIndex}]"
        if (tag.name.isEmpty()) { domainFail("${tagPath}.name", "tag name must not be empty") }
        if (!isValidSemanticState(tag.referenceState)) {
            domainFail("${tagPath}.referenceState", "invalid semantic state")
        }
        if (let Some(lang) <- tag.contentLanguage) {
            if (!isValidDocLanguage(lang)) { domainFail("${tagPath}.contentLanguage", "invalid language") }
        }
        if (!tag.translationState.isEmpty() && !isValidTranslationState(tag.translationState)) {
            domainFail("${tagPath}.translationState", "invalid translation state")
        }
        if (let Some(entryId) <- tag.entryId) {
            if (!validReplayAuthorEntryId(entryId)) { domainFail("${tagPath}.entryId", "invalid author entry id") }
        }
        if (let Some(targetId) <- tag.targetSymbolId) {
            if (!isValidSymbolId(targetId)) { domainFail("${tagPath}.targetSymbolId", "invalid SymbolId") }
        }
        if (let Some(descMd) <- tag.descriptionMarkdown) {
            if (descMd.kind != "document") {
                domainFail("${tagPath}.descriptionMarkdown", "tag descriptionMarkdown root must be a document")
            }
        }
        if (tag.name == "note" || tag.name == "warning" || tag.name == "danger") {
            let descMd = match (tag.descriptionMarkdown) {
                case Some(md) => md
                case None => domainFail("${tagPath}.descriptionMarkdown", "admonition tag requires descriptionMarkdown")
            }
            if (!isAdmonitionDocumentShape(descMd)) {
                domainFail("${tagPath}.descriptionMarkdown", "admonition tag requires single admonition child")
            }
            if (tag.translationState.isEmpty()) {
                domainFail("${tagPath}.translationState", "admonition tag requires translationState")
            }
            if (tag.fieldId.isEmpty()) {
                if (tag.translationState != "unpaired") {
                    domainFail("${tagPath}.translationState", "unpaired admonition tag requires translationState 'unpaired'")
                }
            } else if (tag.entryId.isNone()) {
                domainFail("${tagPath}.entryId", "paired admonition tag requires entryId")
            }
        }
        tagIndex++
    }
    var textIndex: Int64 = 0
    for (text in comment.localizedTexts) {
        let textPath = "${path}.localizedTexts[${textIndex}]"
        if (text.markdown.kind != "document") {
            domainFail("${textPath}.markdown", "localized text Markdown root must be a document")
        }
        if (comment.localizationScope == "admonitions" &&
            text.kind != "note" && text.kind != "warning" && text.kind != "danger") {
            domainFail("${textPath}.kind", "admonitions scope permits only admonition kinds")
        }
        if (let Some(lang) <- text.language) {
            if (!isValidDocLanguage(lang)) { domainFail("${textPath}.language", "invalid language") }
        }
        if (text.state != "valid" && text.state != "empty" && text.state != "conflict" &&
            text.state != "unpaired" && text.state != "invalid") {
            domainFail("${textPath}.state", "invalid localized text state")
        }
        if (!isValidSemanticState(text.referenceState)) {
            domainFail("${textPath}.referenceState", "invalid semantic state")
        }
        if (let Some(entryId) <- text.entryId) {
            if (!validReplayAuthorEntryId(entryId)) { domainFail("${textPath}.entryId", "invalid author entry id") }
        }
        if (let Some(targetId) <- text.targetSymbolId) {
            if (!isValidSymbolId(targetId)) { domainFail("${textPath}.targetSymbolId", "invalid SymbolId") }
        }
        if (text.kind == "note" || text.kind == "warning" || text.kind == "danger") {
            if (text.state == "conflict") {
                domainFail("${textPath}.state", "admonition localized text cannot use conflict state")
            }
            if (text.state == "valid" || text.state == "unpaired") {
                if (!isAdmonitionDocumentShape(text.markdown)) {
                    domainFail("${textPath}.markdown", "valid/unpaired admonition requires single admonition child")
                }
            } else if (!text.markdown.children.isEmpty()) {
                domainFail("${textPath}.markdown", "empty/invalid admonition must have empty children")
            }
            if (text.state == "unpaired" || text.state == "invalid") {
                if (!text.fieldId.isEmpty()) {
                    domainFail("${textPath}.fieldId", "unpaired/invalid admonition must have empty fieldId")
                }
            } else if (text.entryId.isNone()) {
                domainFail("${textPath}.entryId", "paired admonition requires entryId")
            }
        }
        if ((text.state == "valid" || text.state == "empty" || text.state == "conflict") &&
            text.fieldId.isEmpty()) {
            domainFail("${textPath}.fieldId", "paired localized text requires non-empty fieldId")
        }
        if (text.referenceState == "resolved" && text.targetSymbolId.isNone()) {
            domainFail("${textPath}.targetSymbolId", "resolved localized text requires targetSymbolId")
        }
        if ((text.kind == "see" || text.kind == "throws") && text.referenceState != "resolved" &&
            text.targetSymbolId.isSome()) {
            domainFail("${textPath}.targetSymbolId", "unresolved see/throws cannot carry targetSymbolId")
        }
        textIndex++
    }
}

private func validateDeclarationSchemaFields(declaration: SymbolDoc, path: String): Unit {
    if (!isValidSymbolId(declaration.id)) { domainFail("${path}.id", "invalid SymbolId") }
    if (!isValidModuleId(declaration.moduleId)) { domainFail("${path}.moduleId", "invalid moduleId") }
    if (let Some(ownerId) <- declaration.ownerId) {
        if (!isValidSymbolId(ownerId)) { domainFail("${path}.ownerId", "invalid ownerId") }
    }
    if (declaration.kind.isEmpty()) { domainFail("${path}.kind", "must not be empty") }
    if (declaration.qualifiedName.isEmpty()) { domainFail("${path}.qualifiedName", "must not be empty") }
    if (declaration.packageName.isEmpty()) { domainFail("${path}.packageName", "must not be empty") }
    if (declaration.visibility != "public" && declaration.visibility != "protected" &&
        declaration.visibility != "internal" && declaration.visibility != "private") {
        domainFail("${path}.visibility", "invalid visibility")
    }
    if (!isValidSemanticState(declaration.semantic.state)) {
        domainFail("${path}.semantic.state", "invalid semantic state")
    }
    if (declaration.semantic.provider.isEmpty()) {
        domainFail("${path}.semantic.provider", "provider must not be empty")
    }
    if (let Some(sig) <- declaration.semantic.canonicalSignature) {
        if (sig.trimAscii().isEmpty()) {
            domainFail("${path}.semantic.canonicalSignature", "canonicalSignature must not be blank")
        }
    }
    if (declaration.origin.kind.isEmpty()) { domainFail("${path}.origin.kind", "must not be empty") }
    if (let Some(macroId) <- declaration.origin.macroSymbolId) {
        if (!isValidSymbolId(macroId)) { domainFail("${path}.origin.macroSymbolId", "invalid SymbolId") }
    }
    for (param in declaration.parameters) {
        if (param.name.isEmpty()) { domainFail("${path}.parameters.name", "parameter name must not be empty") }
    }
    if (let Some(highlight) <- declaration.signatureHighlight) {
        if (!isLowerHexOfLength(highlight.sourceHash, 64)) {
            domainFail("${path}.signatureHighlight.sourceHash", "sourceHash must be 64 lowercase hex characters")
        }
    }
    let sigState = declaration.sourceApiSignature.state
    if (sigState == "available") {
        if (declaration.sourceApiSignature.tokens.isEmpty()) {
            domainFail("${path}.sourceApiSignature.tokens", "available signature requires tokens")
        }
        for (token in declaration.sourceApiSignature.tokens) {
            if (token.isEmpty()) { domainFail("${path}.sourceApiSignature.tokens", "token must not be empty") }
        }
    } else if (sigState == "unavailable") {
        if (!declaration.sourceApiSignature.tokens.isEmpty()) {
            domainFail("${path}.sourceApiSignature.tokens", "unavailable signature must have no tokens")
        }
    } else {
        domainFail("${path}.sourceApiSignature.state", "invalid sourceApiSignature state")
    }
    for (annotation in declaration.annotations) {
        if (annotation.spelling.isEmpty()) { domainFail("${path}.annotations.spelling", "must not be empty") }
        if (annotation.provenance == "source") {
            if (annotation.provider.isSome()) { domainFail("${path}.annotations.provider", "source annotation must have null provider") }
        } else if (annotation.provenance == "provider") {
            if (annotation.provider.getOrDefault({ => "" }).isEmpty()) {
                domainFail("${path}.annotations.provider", "provider annotation requires provider")
            }
        } else {
            domainFail("${path}.annotations.provenance", "invalid annotation provenance")
        }
    }
    for (rel in declaration.typeRelationships) {
        if (rel.kind.isEmpty()) { domainFail("${path}.typeRelationships.kind", "must not be empty") }
    }
    for (rel in declaration.symbolRelationships) {
        if (rel.kind.isEmpty()) { domainFail("${path}.symbolRelationships.kind", "must not be empty") }
        if (!isValidSemanticState(rel.state)) { domainFail("${path}.symbolRelationships.state", "invalid state") }
        if (let Some(targetId) <- rel.targetSymbolId) {
            if (!isValidSymbolId(targetId)) {
                domainFail("${path}.symbolRelationships.targetSymbolId", "invalid SymbolId")
            }
        }
    }
    if (let Some(comment) <- declaration.documentation) {
        validateCommentSchemaFields(comment, "${path}.documentation")
    }
}

private func validateRootAndLanguageFields(documentation: DocumentationSet): Unit {
    if (documentation.generator.name != "cjdoc" || documentation.generator.version.isEmpty()) {
        domainFail("$.generator", "generator name must be 'cjdoc' with non-empty version")
    }
    if (documentation.project.name.isEmpty() || documentation.project.kind.isEmpty()) {
        domainFail("$.project", "project name and kind must not be empty")
    }
    if (let Some(repo) <- documentation.project.repository) {
        validateRepositoryInfo(repo, "$.project.repository")
    }
    let audience = documentation.configuration.audience
    if (audience != "external" && audience != "package" && audience != "all") {
        domainFail("$.configuration.audience", "invalid audience")
    }
    let lintProfile = documentation.configuration.lintProfile
    if (lintProfile != "off" && lintProfile != "standard" && lintProfile != "strict") {
        domainFail("$.configuration.lintProfile", "invalid lintProfile")
    }
    if (documentation.configuration.cfgProfile.isEmpty()) {
        domainFail("$.configuration.cfgProfile", "cfgProfile must not be empty")
    }
    if (let Some(lang) <- documentation.readingLanguage) {
        if (!isValidDocLanguage(lang)) { domainFail("$.readingLanguage", "invalid readingLanguage") }
    }
    if (let Some(options) <- documentation.languageOptions) {
        if (!isValidDocLanguage(options.defaultLanguage)) {
            domainFail("$.languageOptions.defaultLanguage", "invalid defaultLanguage")
        }
        if (options.languages.isEmpty() || options.languages.size > 2) {
            domainFail("$.languageOptions.languages", "languages must contain 1 or 2 items")
        }
        let seen = HashSet<String>()
        for (lang in options.languages) {
            if (!isValidDocLanguage(lang) || !seen.add(lang)) {
                domainFail("$.languageOptions.languages", "invalid or duplicate language")
            }
        }
        if (options.missingTranslation != "warn" && options.missingTranslation != "deny") {
            domainFail("$.languageOptions.missingTranslation", "invalid missingTranslation policy")
        }
    }
}

internal func validateDocumentationSchemaFields(documentation: DocumentationSet): Unit {
    validateRootAndLanguageFields(documentation)
    for (provider in documentation.providers) {
        if (!isValidSemanticState(provider.state)) { domainFail("$.providers.state", "invalid semantic state") }
    }
    for (module in documentation.modules) {
        if (!isValidModuleId(module.id)) { domainFail("$.modules.id", "invalid module id") }
        if (module.name.isEmpty()) { domainFail("$.modules.name", "must not be empty") }
        if (module.role != "root" && module.role != "workspace" &&
            module.role != "pathDependency" && module.role != "externalDependency") {
            domainFail("$.modules.role", "invalid module role")
        }
    }
    for (pkg in documentation.packages) {
        if (!isValidModuleId(pkg.moduleId)) { domainFail("$.packages.moduleId", "invalid moduleId") }
        if (pkg.name.isEmpty()) { domainFail("$.packages.name", "must not be empty") }
        if (pkg.reExports.size > 100000) { domainFail("$.packages.reExports", "reExports exceeds 100000") }
        for (reExport in pkg.reExports) {
            if (reExport.kind != "single" && reExport.kind != "alias" && reExport.kind != "all" &&
                reExport.kind != "multi" && reExport.kind != "packageAlias") {
                domainFail("$.packages.reExports.kind", "invalid reExport kind")
            }
            if (!isValidSemanticState(reExport.state) || reExport.targetPackageName.isEmpty()) {
                domainFail("$.packages.reExports", "invalid reExport state or targetPackageName")
            }
            if (let Some(targetModuleId) <- reExport.targetModuleId) {
                if (!isValidModuleId(targetModuleId)) {
                    domainFail("$.packages.reExports.targetModuleId", "invalid targetModuleId")
                }
            }
            for (binding in reExport.bindings) {
                if (binding.exposedName.isEmpty() || binding.importedName.isEmpty() ||
                    binding.targetSymbolIds.isEmpty()) {
                    domainFail("$.packages.reExports.bindings", "invalid reExport binding")
                }
                for (targetId in binding.targetSymbolIds) {
                    if (!isValidSymbolId(targetId)) {
                        domainFail("$.packages.reExports.bindings.targetSymbolIds", "invalid SymbolId")
                    }
                }
            }
        }
    }
    for (file in documentation.files) {
        if (file.packageName.isEmpty()) { domainFail("$.files.packageName", "must not be empty") }
        validateSourceProvenanceFields(file.provenance, "$.files.provenance")
    }
    var declIndex: Int64 = 0
    for (declaration in documentation.declarations) {
        validateDeclarationSchemaFields(declaration, "$.declarations[${declIndex}]")
        declIndex++
    }
    if (documentation.assets.size > 100000) { domainFail("$.assets", "assets exceeds 100000") }
    for (invocation in documentation.macroInvocations) {
        if (invocation.name.isEmpty()) { domainFail("$.macroInvocations.name", "must not be empty") }
    }
    for (item in documentation.unsupportedDeclarations) {
        if (item.reason.isEmpty()) { domainFail("$.unsupportedDeclarations.reason", "must not be empty") }
    }
    for (item in documentation.unboundSemanticDeclarations) {
        if (item.provider.isEmpty() || item.reason.isEmpty()) {
            domainFail("$.unboundSemanticDeclarations", "provider and reason must not be empty")
        }
    }
    for (diagnostic in documentation.diagnostics) {
        if (diagnostic.severity != "warning" && diagnostic.severity != "error") {
            domainFail("$.diagnostics.severity", "invalid diagnostic severity")
        }
        if (!isValidDiagnosticCode(diagnostic.code) || diagnostic.message.isEmpty()) {
            domainFail("$.diagnostics", "invalid diagnostic code or empty message")
        }
    }
    for (reference in documentation.externalDocumentation) {
        if (!isValidSymbolId(reference.symbolId) || reference.name.isEmpty() ||
            (reference.state != "available" && reference.state != "unavailable" &&
                reference.state != "ambiguous") ||
            (reference.state == "available" && reference.url.isEmpty())) {
            domainFail("$.externalDocumentation", "invalid external documentation reference")
        }
    }
    for (page in documentation.pages) {
        if (page.markdown.kind != "document") {
            domainFail("$.pages.markdown", "page Markdown root must be a document")
        }
        if (page.id.isEmpty() || (page.kind != "project" && page.kind != "package" &&
            page.kind != "module" && page.kind != "guide")) {
            domainFail("$.pages", "invalid documentation page id or kind")
        }
        if (let Some(lang) <- page.language) {
            if (!isValidDocLanguage(lang)) { domainFail("$.pages.language", "invalid page language") }
        }
        if (let Some(lang) <- page.defaultLanguage) {
            if (!isValidDocLanguage(lang)) { domainFail("$.pages.defaultLanguage", "invalid page defaultLanguage") }
        }
        let targetIds = HashSet<String>()
        for (id in page.targetSymbolIds) {
            if (!isValidSymbolId(id) || !targetIds.add(id)) {
                domainFail("$.pages.targetSymbolIds", "invalid or duplicate targetSymbolId")
            }
        }
        for (binding in page.bindings) {
            if (binding.sourceLine < 1) { domainFail("$.pages.bindings.sourceLine", "sourceLine must be >= 1") }
            if (binding.state != "resolved" && binding.state != "unresolved" &&
                binding.state != "ambiguous" && binding.state != "unavailable" && binding.state != "conflict") {
                domainFail("$.pages.bindings.state", "invalid page binding state")
            }
            if (let Some(id) <- binding.targetSymbolId) {
                if (!isValidSymbolId(id)) { domainFail("$.pages.bindings.targetSymbolId", "invalid SymbolId") }
            }
        }
    }
}
