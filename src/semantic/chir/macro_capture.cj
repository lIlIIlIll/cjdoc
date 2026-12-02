protected package cjdoc.semantic.chir

import cjdoc.source.SourceLocation
import cjdoc.source.frontend.{makeSourceDeclarationKey, parseSourceTextWithAst}
import cjdoc.source.lexing.IndexedSourceBuffer
import cjdoc.source.model.{
    DeclarationOrigin, MacroInvocation, ParsedSourceFile, SourceDeclaration, SourceFileOrigin,
    SourceInputFile, SourceModule, SourceParameter, SourceSnapshot, SourceSymbolRelationship,
    SourceTypeRelationship}
import std.collection.*

// cjc --debug-macro writes a companion `<staged>.macrocall` file that reproduces
// the authored text verbatim except for each expanded invocation, which it
// replaces with a marker-delimited region. These literals are the compiler's own
// emitted text; they are matched byte for byte and never reconstructed.
private let CHIR_MACRO_MARKER_PREFIX: String = "/* ===== Emitted by MacroCall @"
private let CHIR_MACRO_MARKER_SUFFIX: String = " ===== */"
private let CHIR_MACRO_END_MARKER: String = "/* ===== End of the Emit ===== */"
private let CHIR_MACRO_MAX_REGIONS: Int64 = 4096
private let CHIR_MACRO_MAX_DECLARATIONS: Int64 = 4096

// One marker-delimited compiler expansion. Offsets are absolute byte offsets in
// the emitted text; bodyStart/bodyEnd bound the generated declarations.
private struct ChirMacroRegion {
    let emittedStart: Int64
    let bodyStart: Int64
    let bodyEnd: Int64
    let emittedEnd: Int64
    let name: String
    let line: Int64
    let column: Int64

    init(emittedStart: Int64, bodyStart: Int64, bodyEnd: Int64, emittedEnd: Int64,
        name: String, line: Int64, column: Int64) {
        this.emittedStart = emittedStart
        this.bodyStart = bodyStart
        this.bodyEnd = bodyEnd
        this.emittedEnd = emittedEnd
        this.name = name
        this.line = line
        this.column = column
    }
}

// A region already proven to belong to one invocation of this origin, with the
// declarations the shared source frontend recovered from its generated text.
private struct ChirMacroParsedRegion {
    let invocation: MacroInvocation
    let declarations: ArrayList<SourceDeclaration>

    init(invocation: MacroInvocation, declarations: ArrayList<SourceDeclaration>) {
        this.invocation = invocation
        this.declarations = declarations
    }
}

private func chirMacroFind(haystack: Array<UInt8>, needle: Array<UInt8>, from: Int64): Int64 {
    if (needle.size == 0 || from < 0) { return -1 }
    let last = haystack.size - needle.size
    var index = from
    while (index <= last) {
        var offset: Int64 = 0
        var matched = true
        while (offset < needle.size) {
            if (haystack[index + offset] != needle[offset]) {
                matched = false
                break
            }
            offset++
        }
        if (matched) { return index }
        index++
    }
    -1
}

private func chirMacroSameBytes(left: Array<UInt8>, leftStart: Int64, leftEnd: Int64,
    right: Array<UInt8>, rightStart: Int64, rightEnd: Int64): Bool {
    if (leftStart < 0 || rightStart < 0 || leftEnd > left.size || rightEnd > right.size) {
        return false
    }
    if (leftEnd < leftStart || rightEnd < rightStart) { return false }
    if (leftEnd - leftStart != rightEnd - rightStart) { return false }
    var index: Int64 = 0
    while (index < leftEnd - leftStart) {
        if (left[leftStart + index] != right[rightStart + index]) { return false }
        index++
    }
    true
}

// The compiler drops the file's trailing line terminators when it re-emits the
// authored text, so the final comparison drops them on both sides. Interior
// whitespace and comments must still match exactly.
private func chirMacroTrimTrailingLines(bytes: Array<UInt8>, start: Int64, end: Int64): Int64 {
    var result = end
    while (result > start && (bytes[result - 1] == b'\n' || bytes[result - 1] == b'\r')) { result-- }
    result
}

private func chirMacroParseUnsigned(text: String): ?Int64 {
    if (text.isEmpty() || text.size > 9) { return None }
    let bytes = text.toArray()
    var value: Int64 = 0
    for (index in 0..bytes.size) {
        let byte = bytes[index]
        if (byte < b'0' || byte > b'9') { return None }
        value = value * 10 + Int64(byte - b'0')
    }
    Some(value)
}

// Marker payload: `<macro name> in <staged source>:<line>:<column>`.
private func chirMacroMarkerPayload(text: String): ?(String, String, Int64, Int64) {
    let separator = match (text.indexOf(" in ")) {
        case Some(value) => value
        case None => return None
    }
    let name = text[..separator].trimAscii()
    let location = text[separator + 4..].trimAscii()
    let parts = location.split(":")
    if (parts.size != 3 || name.isEmpty() || parts[0].isEmpty()) { return None }
    let line = match (chirMacroParseUnsigned(parts[1].trimAscii())) {
        case Some(value) => value
        case None => return None
    }
    let column = match (chirMacroParseUnsigned(parts[2].trimAscii())) {
        case Some(value) => value
        case None => return None
    }
    if (line < 1 || column < 1) { return None }
    Some((name, parts[0], line, column))
}

// Every compiler marker must have the established shape, name the staged source
// we asked about, and close with the established end marker. Anything else is
// unknown evidence and the whole capture is abandoned.
private func chirMacroRegions(emitted: Array<UInt8>, stagedName: String):
    ?ArrayList<ChirMacroRegion> {
    let prefix = CHIR_MACRO_MARKER_PREFIX.toArray()
    let suffix = CHIR_MACRO_MARKER_SUFFIX.toArray()
    let endMarker = CHIR_MACRO_END_MARKER.toArray()
    let regions = ArrayList<ChirMacroRegion>()
    var cursor: Int64 = 0
    while (true) {
        let marker = chirMacroFind(emitted, prefix, cursor)
        if (marker < 0) { break }
        if (regions.size >= CHIR_MACRO_MAX_REGIONS) { return None }
        let nameStart = marker + prefix.size
        let suffixStart = chirMacroFind(emitted, suffix, nameStart)
        if (suffixStart < 0) { return None }
        let bodyStart = suffixStart + suffix.size
        let endMarkerStart = chirMacroFind(emitted, endMarker, bodyStart)
        if (endMarkerStart < bodyStart) { return None }
        let emittedEnd = endMarkerStart + endMarker.size
        let (name, staged, line, column) =
            match (chirMacroMarkerPayload(String.fromUtf8(emitted[nameStart..suffixStart]))) {
                case Some(value) => value
                case None => return None
            }
        if (staged != stagedName) { return None }
        regions.add(
            ChirMacroRegion(marker, bodyStart, endMarkerStart, emittedEnd, name, line, column))
        cursor = emittedEnd
    }
    if (regions.isEmpty()) { return None }
    regions
}

// The staged name is the worker's own generated basename; a foreign value is not
// evidence about this origin.
private func chirMacroStagedNameValid(stagedName: String): Bool {
    if (!stagedName.startsWith("source-") || !stagedName.endsWith(".cj")) { return false }
    if (stagedName.contains("/") || stagedName.contains("\\")) { return false }
    chirMacroParseUnsigned(stagedName[7..stagedName.size - 3]).isSome()
}

private func chirMacroNameMatches(invocationName: String, emittedName: String): Bool {
    if (invocationName == emittedName) { return true }
    if (emittedName.endsWith("." + invocationName)) { return true }
    invocationName.endsWith("." + emittedName)
}

private func chirMacroSameLocation(left: SourceLocation, right: SourceLocation): Bool {
    left.path == right.path && left.startLine == right.startLine &&
        left.startColumn == right.startColumn && left.endLine == right.endLine &&
        left.endColumn == right.endColumn
}

private func chirMacroContainsInvocation(invocations: ArrayList<MacroInvocation>,
    location: SourceLocation, name: String): Bool {
    for (invocation in invocations) {
        if (invocation.name == name && chirMacroSameLocation(invocation.source, location)) {
            return true
        }
    }
    false
}

// A declaration generated into a new public API surface. Extensions are admitted
// only when they own such a declaration, so compiler-internal helper extensions
// (private deriving checks) never enter the documentation.
private func chirMacroPubliclyAdmissible(declaration: SourceDeclaration): Bool {
    declaration.kind != "extend" &&
        (declaration.visibility == "public" || declaration.visibility == "protected")
}

// Structural identity of a declaration for the authored-duplicate test: kind,
// name, declared parameter type spellings, generic arity, visibility, and the
// owning declaration's own identity. Generated text repeats the annotated
// declaration, so an exact match means "already authored"; anything else (a new
// overload sharing kind/name/arity, or a different owner) is a new declaration
// that must be preserved.
private func chirMacroForms(declarations: ArrayList<SourceDeclaration>): HashMap<String, String> {
    let forms = HashMap<String, String>()
    for (declaration in declarations) {
        let ownerForm = match (declaration.ownerSourceKey) {
            case Some(ownerKey) => forms.get(ownerKey).getOrDefault({ => "" })
            case None => ""
        }
        let builder = StringBuilder()
        builder.append(declaration.kind)
        builder.append("|")
        builder.append(declaration.visibility)
        builder.append("|")
        builder.append(declaration.name)
        builder.append("|<")
        builder.append(declaration.genericParameters.size.toString())
        builder.append(">(")
        for (parameter in declaration.parameters) {
            let spelling = parameter.typeSpelling.trimAscii()
            builder.append("${spelling.size}:${spelling}")
        }
        if (declaration.kind == "extend") {
            for (relationship in declaration.relationships) {
                let spelling = relationship.targetSpelling
                builder.append("${relationship.kind}:${spelling.size}:${spelling}")
            }
        }
        builder.append(")@")
        builder.append(ownerForm)
        forms[declaration.sourceKey] = builder.toString()
    }
    forms
}

private func chirMacroDeclarationKey(invocation: MacroInvocation,
    declaration: SourceDeclaration, regionOrdinal: Int64): String {
    makeSourceDeclarationKey(invocation.source, declaration.kind, declaration.name) +
        "#macro:${regionOrdinal}:${declaration.source.startLine}:${declaration.source.startColumn}"
}

// Copies only the facts the frontend recovered from the compiler-emitted text.
// The range is the real authored invocation span; documentation is deliberately
// not carried over, because generated documentation must be authored, not
// invented from an expansion.
private func chirMacroAdmittedDeclaration(parsed: SourceDeclaration, key: String,
    location: SourceLocation, packageName: String, moduleId: String,
    ownerKey: ?String, ownerIndex: Int64): SourceDeclaration {
    let created = SourceDeclaration(key, parsed.kind, parsed.name, packageName, moduleId,
        parsed.visibility, location, parsed.sourceSignature, isContainer: parsed.isContainer,
        enumNonExhaustive: parsed.enumNonExhaustive,
        sourceApiSignatureTokens: parsed.sourceApiSignatureTokens.toArray())
    created.genericParameters.add(all: parsed.genericParameters.toArray())
    created.modifiers.add(all: parsed.modifiers.toArray())
    created.annotations.add(all: parsed.annotations.toArray())
    for (parameter in parsed.parameters) {
        created.parameters.add(
            SourceParameter(parameter.name, parameter.typeSpelling,
                defaultExpression: parameter.defaultExpression))
    }
    created.returnTypeSpelling = parsed.returnTypeSpelling
    for (relationship in parsed.relationships) {
        created.relationships.add(
            SourceTypeRelationship(relationship.kind, relationship.targetSpelling))
    }
    for (relationship in parsed.symbolRelationships) {
        created.symbolRelationships.add(
            SourceSymbolRelationship(relationship.kind, relationship.targetDisplay))
    }
    created.ownerSourceKey = ownerKey
    created.ownerIndex = ownerIndex
    created.origin = DeclarationOrigin("macro")
    created
}

private func chirMacroParseFailed(parsed: ParsedSourceFile): Bool {
    for (diagnostic in parsed.diagnostics) {
        if (diagnostic.code == "CJDOC1011" || diagnostic.code == "CJDOC1012") { return true }
    }
    false
}

private func chirMacroRegionIndex(regions: ArrayList<ChirMacroRegion>, offset: Int64): Int64 {
    var low: Int64 = 0
    var high = regions.size
    while (low < high) {
        let middle = low + (high - low) / 2
        let candidate = regions[middle]
        if (offset < candidate.bodyStart) {
            high = middle
        } else if (offset >= candidate.bodyEnd) {
            low = middle + 1
        } else {
            return middle
        }
    }
    -1
}

// Parse the complete emitted file, not an isolated fragment. The frontend
// can then identify a member's real enclosing declaration, even when its
// header precedes the expansion marker.
private func chirMacroParsedRegions(parsed: ParsedSourceFile, buffer: IndexedSourceBuffer,
    regions: ArrayList<ChirMacroRegion>, matched: ArrayList<MacroInvocation>): ?ArrayList<ChirMacroParsedRegion> {
    let result = ArrayList<ChirMacroParsedRegion>()
    for (invocation in matched) { result.add(ChirMacroParsedRegion(invocation, ArrayList<SourceDeclaration>())) }
    for (invocation in parsed.macroInvocations) {
        let start = buffer.byteOffset(invocation.source.startLine, invocation.source.startColumn)
        if (chirMacroRegionIndex(regions, start) >= 0) { return None }
    }
    for (unsupported in parsed.unsupportedDeclarations) {
        let start = buffer.byteOffset(unsupported.source.startLine, unsupported.source.startColumn)
        if (chirMacroRegionIndex(regions, start) >= 0) { return None }
    }
    var count: Int64 = 0
    for (declaration in parsed.declarations) {
        let start = buffer.byteOffset(declaration.source.startLine, declaration.source.startColumn)
        let region = chirMacroRegionIndex(regions, start)
        if (region < 0) { continue }
        let end = buffer.byteOffset(declaration.source.endLine, declaration.source.endColumn)
        if (end <= start || end > regions[region].bodyEnd) { return None }
        count++
        if (count > CHIR_MACRO_MAX_DECLARATIONS) { return None }
        result[region].declarations.add(declaration)
    }
    Some(result)
}

// A logical path can be captured for more than one module. Macro declarations
// carry a single module, so only an unambiguous origin is attributable.
private func chirMacroUniqueOrigin(source: SourceSnapshot, origin: SourceFileOrigin): Bool {
    var count: Int64 = 0
    for (candidate in source.sourceFileOrigins) {
        if (candidate.logicalPath == origin.logicalPath && candidate.moduleId == origin.moduleId) {
            count++
        }
    }
    count == 1
}

private func chirMacroModule(source: SourceSnapshot, moduleId: String): ?SourceModule {
    for (module in source.modules) {
        if (module.id == moduleId) { return Some(module) }
    }
    None
}

// Proof that every marker belongs to an invocation of this origin at its own
// start position, with authored text preserved byte for byte between expansions.
private func chirMacroAnchoredInvocations(source: SourceSnapshot, origin: SourceFileOrigin,
    authored: Array<UInt8>, emitted: Array<UInt8>, regions: ArrayList<ChirMacroRegion>):
    ?ArrayList<MacroInvocation> {
    let authoredText = String.fromUtf8(authored)
    let indices = IndexedSourceBuffer(authoredText)
    let matched = ArrayList<MacroInvocation>()
    let used = HashSet<Int64>()
    var authoredCursor: Int64 = 0
    var emittedCursor: Int64 = 0
    for (region in regions) {
        var found: Int64 = -1
        var index: Int64 = 0
        while (index < source.macroInvocations.size) {
            let candidate = source.macroInvocations[index]
            if (!used.contains(index) && candidate.source.path == origin.logicalPath &&
                candidate.source.startLine == region.line &&
                candidate.source.startColumn == region.column &&
                chirMacroNameMatches(candidate.name, region.name)) {
                found = index
                break
            }
            index++
        }
        if (found < 0) { return None }
        let invocation = source.macroInvocations[found]
        let start = indices.byteOffset(invocation.source.startLine, invocation.source.startColumn)
        let end = indices.byteOffset(invocation.source.endLine, invocation.source.endColumn)
        if (start < 0 || end <= start || start < authoredCursor) { return None }
        // Everything between two expansions is authored text. It must survive the
        // compiler re-emission byte for byte, including comments and blank lines.
        if (!chirMacroSameBytes(authored, authoredCursor, start,
            emitted, emittedCursor, region.emittedStart)) { return None }
        let _ = used.add(found)
        matched.add(invocation)
        authoredCursor = end
        emittedCursor = region.emittedEnd
    }
    let authoredTail = chirMacroTrimTrailingLines(authored, authoredCursor, authored.size)
    let emittedTail = chirMacroTrimTrailingLines(emitted, emittedCursor, emitted.size)
    if (!chirMacroSameBytes(authored, authoredCursor, authoredTail,
        emitted, emittedCursor, emittedTail)) { return None }
    matched
}

// Admit only declarations the compiler provably generated for invocations in
// this origin: anchored targets, real invocation ranges, authored duplicates
// folded into the authored declaration, private compiler helpers excluded. Any
// unverifiable evidence leaves the invocation and its CJDOC1009 fallback intact.
internal func captureChirMacroExpansion(source: SourceSnapshot, origin: SourceFileOrigin,
    stagedName: String, expanded: String): Unit {
    if (origin.capturedSource.isEmpty() || expanded.isEmpty()) { return }
    if (origin.packageName.isEmpty() || !chirMacroStagedNameValid(stagedName)) { return }
    if (!chirMacroUniqueOrigin(source, origin)) { return }
    let moduleOption = chirMacroModule(source, origin.moduleId)
    if (moduleOption.isNone()) { return }
    let module = moduleOption.getOrThrow()
    let authoredBytes = origin.capturedSource.toArray()
    let emitted = expanded.toArray()
    let regionOption = chirMacroRegions(emitted, stagedName)
    if (regionOption.isNone()) { return }
    let regions = regionOption.getOrThrow()
    let matchedOption = chirMacroAnchoredInvocations(source, origin, authoredBytes, emitted,
        regions)
    if (matchedOption.isNone()) { return }
    let matched = matchedOption.getOrThrow()

    let input = SourceInputFile(origin.actualPath, origin.actualRoot,
        origin.logicalPath + "#macro-expansion", module, expanded.size)
    let parsed = parseSourceTextWithAst(input, origin.packageName, expanded)
    if (chirMacroParseFailed(parsed)) { return }
    let buffer = IndexedSourceBuffer(expanded)
    let parsedRegions = match (chirMacroParsedRegions(parsed, buffer, regions, matched)) {
        case Some(value) => value
        case None => return
    }
    let generatedFormByKey = chirMacroForms(parsed.declarations)

    // Authored identity in this origin, captured before any admission so two
    // expansions of the same target cannot mask each other. Forms include the
    // parameter type vector and owner, so a generated overload that only shares
    // kind/name/arity with an authored one is still treated as new.
    let authoredDeclarations = ArrayList<SourceDeclaration>()
    for (declaration in source.declarations) {
        if (declaration.source.path == origin.logicalPath &&
            declaration.moduleId == origin.moduleId && declaration.origin.kind == "source") {
            authoredDeclarations.add(declaration)
        }
    }
    let authoredFormByKey = chirMacroForms(authoredDeclarations)
    let authoredKeyByForm = HashMap<String, String>()
    for (declaration in authoredDeclarations) {
        let form = authoredFormByKey[declaration.sourceKey]
        authoredKeyByForm[form] = if (authoredKeyByForm.contains(form)) { "" } else { declaration.sourceKey }
    }

    // An extension block is admitted only when it owns at least one admissible
    // new declaration. Everything private stays out of the documented surface.
    let admissibleChildrenByOwner = HashMap<String, Int64>()
    let generatedKeysInRegions = HashSet<String>()
    for (parsedRegion in parsedRegions) {
        for (declaration in parsedRegion.declarations) {
            let _ = generatedKeysInRegions.add(declaration.sourceKey)
            if (!chirMacroPubliclyAdmissible(declaration)) { continue }
            if (authoredKeyByForm.contains(generatedFormByKey[declaration.sourceKey])) {
                continue
            }
            if (let Some(ownerKey) <- declaration.ownerSourceKey) {
                let previous = match (admissibleChildrenByOwner.get(ownerKey)) {
                    case Some(value) => value
                    case None => 0
                }
                admissibleChildrenByOwner[ownerKey] = previous + 1
            }
        }
    }

    let finalKeyByParsedKey = HashMap<String, String>()
    for (declaration in parsed.declarations) {
        let form = generatedFormByKey[declaration.sourceKey]
        if (let Some(key) <- authoredKeyByForm.get(form)) {
            if (key.isEmpty()) { return }
            finalKeyByParsedKey[declaration.sourceKey] = key
        }
    }
    let indexByFinalKey = HashMap<String, Int64>()
    var authoredIndex: Int64 = 0
    for (declaration in source.declarations) {
        indexByFinalKey[declaration.sourceKey] = authoredIndex
        authoredIndex++
    }
    let created = ArrayList<SourceDeclaration>()
    var regionOrdinal: Int64 = 0
    for (parsedRegion in parsedRegions) {
        let admittedGeneratedForm = HashSet<String>()
        for (declaration in parsedRegion.declarations) {
            let form = generatedFormByKey[declaration.sourceKey]
            if (finalKeyByParsedKey.contains(declaration.sourceKey)) { continue }
            var ownerFinalKey: ?String = None
            if (let Some(ownerKey) <- declaration.ownerSourceKey) {
                match (finalKeyByParsedKey.get(ownerKey)) {
                    case Some(value) => ownerFinalKey = Some(value)
                    case None =>
                        if (!generatedKeysInRegions.contains(ownerKey)) { return }
                        continue
                }
            }
            let admitted = if (declaration.kind == "extend") {
                match (admissibleChildrenByOwner.get(declaration.sourceKey)) {
                    case Some(value) => value > 0
                    case None => false
                }
            } else {
                chirMacroPubliclyAdmissible(declaration)
            }
            if (!admitted) { continue }
            if (!admittedGeneratedForm.add(form)) { continue }
            var ownerIndex: Int64 = -1
            if (let Some(value) <- ownerFinalKey) {
                match (indexByFinalKey.get(value)) {
                    case Some(found) => ownerIndex = found
                    case None => ()
                }
            }
            let key = chirMacroDeclarationKey(parsedRegion.invocation, declaration,
                regionOrdinal)
            finalKeyByParsedKey[declaration.sourceKey] = key
            indexByFinalKey[key] = source.declarations.size + created.size
            created.add(chirMacroAdmittedDeclaration(declaration, key,
                parsedRegion.invocation.source, origin.packageName, origin.moduleId,
                ownerFinalKey, ownerIndex))
        }
        regionOrdinal++
    }

    for (declaration in created) { source.declarations.add(declaration) }

    retireChirMacroFallback(source, matched)
}

// Retire only frontend fallback for the captured call; an unrelated
// unsupported declaration or unexpanded invocation still affects collection.
private func retireChirMacroFallback(source: SourceSnapshot, matched: ArrayList<MacroInvocation>): Unit {
    var invocationIndex = source.macroInvocations.size - 1
    while (invocationIndex >= 0) {
        let invocation = source.macroInvocations[invocationIndex]
        if (chirMacroContainsInvocation(matched, invocation.source, invocation.name)) {
            source.macroInvocations.remove(at: invocationIndex)
        }
        invocationIndex--
    }
    var unsupportedIndex = source.unsupportedDeclarations.size - 1
    while (unsupportedIndex >= 0) {
        let unsupported = source.unsupportedDeclarations[unsupportedIndex]
        if (unsupported.kind == "macroInvocation" &&
            chirMacroContainsInvocation(matched, unsupported.source, unsupported.name)) {
            source.unsupportedDeclarations.remove(at: unsupportedIndex)
        }
        unsupportedIndex--
    }
    var diagnosticIndex = source.diagnostics.size - 1
    while (diagnosticIndex >= 0) {
        let diagnostic = source.diagnostics[diagnosticIndex]
        if (diagnostic.code == "CJDOC1009") {
            if (let Some(location) <- diagnostic.source) {
                for (invocation in matched) {
                    if (chirMacroSameLocation(invocation.source, location)) {
                        source.diagnostics.remove(at: diagnosticIndex)
                        break
                    }
                }
            }
        }
        diagnosticIndex--
    }
}
