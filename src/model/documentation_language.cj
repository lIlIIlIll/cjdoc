package cjdoc.model

import std.collection.*
import std.sort.*

// Keep publication paths and query scope (1..64 bytes) interoperable.
protected let MAX_DOCUMENTATION_LANGUAGE_BYTES: Int64 = 64
protected let MAX_PUBLICATION_LANGUAGES: Int64 = 2

private func languageLetters(value: String): Bool {
    for (index in 0..value.size) {
        if (value[index] < b'a' || value[index] > b'z') { return false }
    }
    true
}

private func languageDigit(value: Byte): Bool { value >= b'0' && value <= b'9' }

// RFC 5646 syntax, not a registry lookup. Only the irregular grandfathered
// productions need special handling; regular ones follow the same casing.
protected func parsedDocumentationLanguage(value: String): ?String {
    if (value.size < 2 || value.size > MAX_DOCUMENTATION_LANGUAGE_BYTES) { return None }
    if (value == "en" || value == "zh-CN") { return Some(value) }
    let lower = value.toAsciiLower()
    match (lower) {
        case "en-gb-oed" => return Some("en-GB-oed")
        case "sgn-be-fr" | "sgn-be-nl" | "sgn-ch-de" => return Some("sgn-" + lower[4..].toAsciiUpper())
        case "i-ami" | "i-bnn" | "i-default" | "i-enochian" | "i-hak" | "i-klingon" |
            "i-lux" | "i-mingo" | "i-navajo" | "i-pwn" | "i-tao" | "i-tay" | "i-tsu" => return Some(lower)
        case _ => ()
    }
    if (lower.size <= 8 && languageLetters(lower)) { return Some(lower) }
    let parts = lower.split("-", removeEmpty: false)
    for (part in parts) {
        if (part.isEmpty() || part.size > 8) { return None }
        for (index in 0..part.size) {
            let byte = part[index]
            if (!(byte >= b'a' && byte <= b'z') && !languageDigit(byte)) { return None }
        }
    }
    if (parts[0] == "x" && parts.size > 1) { return Some(lower) }
    if (parts[0].size < 2 || !languageLetters(parts[0])) { return None }
    var index: Int64 = 1
    if (parts[0].size <= 3) {
        while (index < parts.size && index <= 3 && parts[index].size == 3 &&
            languageLetters(parts[index])) { index++ }
    }
    if (index < parts.size && parts[index].size == 4 && languageLetters(parts[index])) {
        parts[index] = parts[index][..1].toAsciiUpper() + parts[index][1..]
        index++
    }
    if (index < parts.size) {
        let region = parts[index]
        if (region.size == 2 && languageLetters(region)) {
            parts[index] = region.toAsciiUpper()
            index++
        } else if (region.size == 3 && languageDigit(region[0]) && languageDigit(region[1]) &&
            languageDigit(region[2])) { index++ }
    }
    if (index < parts.size && !validLanguageSuffix(parts, index)) { return None }
    Some(String.join(parts, delimiter: "-"))
}

private func validLanguageSuffix(parts: Array<String>, start: Int64): Bool {
    var index = start
    let seen = HashSet<String>()
    while (index < parts.size && (parts[index].size >= 5 ||
        (parts[index].size == 4 && languageDigit(parts[index][0])))) {
        if (!seen.add(parts[index])) { return false }
        index++
    }
    while (index < parts.size && parts[index].size == 1 && parts[index] != "x") {
        if (!seen.add(parts[index])) { return false }
        index++
        if (index == parts.size || parts[index].size < 2) { return false }
        while (index < parts.size && parts[index].size >= 2) { index++ }
    }
    index == parts.size || (parts[index] == "x" && index + 1 < parts.size)
}

/** Normalize BCP 47 casing without inferring aliases or translating author text. */
public func documentationLanguage(value: String): String {
    match (parsedDocumentationLanguage(value)) {
        case Some(language) => language
        case None => throw IllegalArgumentException("unsupported documentation language '" + value + "'")
    }
}

/** Input language metadata and the independent publication set. */
public class DocumentationLanguageOptions {
    public let defaultLanguage: String
    public let missingTranslation: String
    private let languagesStorage: ArrayList<String>

    public init(defaultLanguage: String, languages!: Array<String> = [],
        missingTranslation!: String = "warn") {
        this.defaultLanguage = documentationLanguage(defaultLanguage)
        if (missingTranslation != "warn" && missingTranslation != "deny") {
            throw IllegalArgumentException("missing-translation must be warn or deny")
        }
        this.missingTranslation = missingTranslation
        this.languagesStorage = ArrayList<String>()
        let configured = if (languages.isEmpty()) { [this.defaultLanguage] } else { languages }
        if (configured.size > MAX_PUBLICATION_LANGUAGES) {
            throw IllegalArgumentException("at most two publication languages are supported")
        }
        for (value in configured) {
            let language = documentationLanguage(value)
            if (languagesStorage.contains(language)) {
                throw IllegalArgumentException("duplicate publication language '" + language + "'")
            }
            languagesStorage.add(language)
        }
        sort(languagesStorage)
    }

    public prop languages: ReadOnlyList<String> { get() { languagesStorage } }
}

/** A renderer selects one language or all explicitly configured publications. */
public class LanguageRenderOptions {
    public let locale: String
    public let allLanguages: Bool

    public init(locale!: String = "zh-CN", allLanguages!: Bool = false) {
        this.locale = documentationLanguage(locale)
        this.allLanguages = allLanguages
    }
}

/**
 * One author-provided field, retaining its language and captured source.
 * Valid, empty and conflicting paired fields require a field identity.
 * Independent and invalid entries may retain an empty identity.
 */
public class DocumentationText {
    public let fieldId: String
    public let kind: String
    public let subject: String
    public let language: ?String
    public let text: String
    public let markdown: MarkdownNode
    public let source: ?SourceRange
    public let state: String
    public let referenceState: String
    public let targetSymbolId: ?String
    public let directives: String
    public let navigation: ?TypeNavigation
    /** Explicit admonition author ID; absent entries are never paired by position or prose. */
    public let entryId: ?String

    public init(fieldId: String, kind: String, subject: String, language: ?String,
        text: String, markdown: MarkdownNode, source!: ?SourceRange = None,
        state!: String = "valid", referenceState!: String = "unavailable",
        targetSymbolId!: ?String = None, directives!: String = "", navigation!: ?TypeNavigation = None,
        entryId!: ?String = None) {
        if (let Some(value) <- language) {
            if (documentationLanguage(value) != value) {
                throw IllegalArgumentException("documentation language must be normalized")
            }
        }
        if (markdown.kind != "document" || !["valid", "empty", "conflict", "unpaired", "invalid"].contains(state)) {
            throw IllegalArgumentException("invalid localized documentation field")
        }
        if (fieldId.isEmpty() && ["valid", "empty", "conflict"].contains(state)) {
            throw IllegalArgumentException("paired localized documentation requires a field identity")
        }
        if (!["summary", "description", "param", "return", "throws", "see", "deprecated", "example",
            "requires", "guarantees", "invariant", "performance", "state", "concurrency", "platform", "compatibility", "error",
            "note", "warning", "danger"].contains(kind)) {
            throw IllegalArgumentException("invalid localized documentation kind")
        }
        if (!isSemanticState(referenceState)) {
            throw IllegalArgumentException("invalid localized reference state")
        }
        if (referenceState == "resolved" && targetSymbolId.isNone()) {
            throw IllegalArgumentException("resolved localized reference requires a target")
        }
        if (["see", "throws"].contains(kind) && referenceState != "resolved" && targetSymbolId.isSome()) {
            throw IllegalArgumentException("unresolved localized reference cannot carry a target")
        }
        this.fieldId = fieldId; this.kind = kind; this.subject = subject
        this.language = language; this.text = text; this.markdown = markdown
        this.source = source; this.state = state; this.referenceState = referenceState
        this.targetSymbolId = targetSymbolId; this.directives = directives
        this.navigation = navigation
        this.entryId = entryId
    }
}
