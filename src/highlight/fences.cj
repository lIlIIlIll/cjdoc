protected package cjdoc.highlight

import std.collection.ArrayList

internal func fenceHighlightSpans(source: String, language: String): (Array<CodeSpan>, CodeHighlightState, ?String) {
    try {
        let spans = FenceLexer(source, language).scan()
        (spans, CodeHighlightState.Complete, None)
    } catch (error: IllegalArgumentException) {
        let reason = match (error.message) {
            case "unterminated-token" | "resource-limit" => error.message
            case _ => "lexer-failed"
        }
        ([], CodeHighlightState.Plain, Some(reason))
    }
}

private func fenceDigit(value: Byte): Bool { value >= b'0' && value <= b'9' }

private func fenceName(value: Byte): Bool {
    value == b'_' || (value >= b'a' && value <= b'z') || (value >= b'A' && value <= b'Z')
}

private func fenceDigitValue(value: Byte): Int64 {
    if (fenceDigit(value)) { return Int64(value - b'0') }
    if (value >= b'a' && value <= b'f') { return 10 + Int64(value - b'a') }
    if (value >= b'A' && value <= b'F') { return 10 + Int64(value - b'A') }
    16
}

// Delimiters are ASCII. Only emit at a delimiter or the end of a complete token;
// the renderer slices the original UTF-8, including every escape and quote.
private class FenceLexer {
    private let source: String
    private let toml: Bool
    private let bash: Bool
    private var pos: Int64 = 0
    private let spans = ArrayList<CodeSpan>()

    init(source: String, language: String) {
        this.source = source
        toml = language == "toml"
        bash = language == "bash"
    }

    func scan(): Array<CodeSpan> {
        if (source.contains("\u{0}")) { throw IllegalArgumentException("invalid control") }
        if (bash) { shell() } else { document() }
        spans.toArray()
    }

    private func peek(): Byte { if (pos < source.size) { source[pos] } else { 0u8 } }

    private func take(marker: Byte): Bool {
        if (peek() != marker) { return false }
        pos++
        true
    }

    private func emit(start: Int64, kind: CodeKind): Unit {
        if (spans.size >= MAX_HIGHLIGHT_SPANS_PER_BLOCK) { throw IllegalArgumentException("resource-limit") }
        spans.add(CodeSpan(start, pos, kind))
    }

    private func mark(kind: CodeKind): Unit { pos++; emit(pos - 1, kind) }

    private func comment(): Unit {
        let start = pos
        while (pos < source.size && peek() != b'\n' && peek() != b'\r') { pos++ }
        emit(start, CodeKind.Comment)
    }

    private func spaces(): Unit {
        while (peek() == b' ' || peek() == b'\t') { pos++ }
    }

    private func trivia(): Unit {
        while (pos < source.size) {
            if (toml && peek() == b'#') { comment() }
            else if (peek() == b' ' || peek() == b'\t' || peek() == b'\r' || peek() == b'\n') { pos++ }
            else { break }
        }
    }

    private func escape(multiline: Bool): Unit {
        pos++
        if (pos == source.size) { throw IllegalArgumentException("unterminated-token") }
        let escaped = peek()
        pos++
        if (bash) {
            while (!highlightByteBoundary(source, pos)) { pos++ }
            return
        }
        match (escaped) {
            case b'"' | b'\\' | b'b' | b't' | b'n' | b'f' | b'r' => return
            case b'/' => if (!toml) { return }
            case b'u' | b'U' =>
                if (escaped == b'u' || toml) {
                    let count: Int64 = if (escaped == b'u') { 4 } else { 8 }
                    for (_ in 0..count) {
                        if (fenceDigitValue(peek()) >= 16) { throw IllegalArgumentException("invalid escape") }
                        pos++
                    }
                    return
                }
            case b' ' | b'\t' | b'\r' | b'\n' =>
                if (multiline) {
                    pos--; spaces()
                    if (peek() == b'\r' || peek() == b'\n') { return }
                }
            case _ => ()
        }
        throw IllegalArgumentException("invalid escape")
    }

    private func quoted(kind: CodeKind, allowTriple!: Bool = false, ansi!: Bool = false): Unit {
        let start = pos
        let marker = peek()
        pos++
        let triple = allowTriple && pos + 1 < source.size && peek() == marker && source[pos + 1] == marker
        if (triple) { pos += 2 }
        while (pos < source.size) {
            let byte = peek()
            if (take(marker)) {
                if (triple) {
                    if (!take(marker) || !take(marker)) { continue }
                    // Up to two literal quotes may precede the closing triple.
                    if (take(marker)) { let _ = take(marker) }
                }
                emit(start, kind)
                return
            }
            if (byte == b'\\' && (marker != b'\'' || ansi)) { escape(triple); continue }
            if (!bash && byte < 0x20 && !(toml && byte == b'\t')) {
                if (byte != b'\r' && byte != b'\n') { throw IllegalArgumentException("invalid control") }
                if (!triple) { break }
            }
            pos++
        }
        throw IllegalArgumentException("unterminated-token")
    }

    private func digits(base: Int64): Unit {
        if (fenceDigitValue(peek()) >= base) { throw IllegalArgumentException("missing digit") }
        while (fenceDigitValue(peek()) < base) {
            pos++
            if (toml && take(b'_') && fenceDigitValue(peek()) >= base) {
                throw IllegalArgumentException("invalid separator")
            }
        }
    }

    private func number(): Unit {
        let start = pos
        if (toml && peek() == b'0' && pos + 1 < source.size) {
            let base: Int64 = match (source[pos + 1]) {
                case b'x' => 16
                case b'o' => 8
                case b'b' => 2
                case _ => 0
            }
            if (base != 0) {
                pos += 2; digits(base); emit(start, CodeKind.Number); return
            }
        }
        if (peek() == b'-' || (toml && peek() == b'+')) { pos++ }
        if (toml && (peek() == b'i' || peek() == b'n')) {
            let word = pos
            while (fenceName(peek())) { pos++ }
            if (source[word..pos] != "inf" && source[word..pos] != "nan") {
                throw IllegalArgumentException("invalid number")
            }
        } else {
            if (!take(b'0')) { digits(10) }
            if (take(b'.')) { digits(10) }
            if (take(b'e') || take(b'E')) {
                if (peek() == b'+' || peek() == b'-') { pos++ }
                digits(10)
            }
        }
        emit(start, CodeKind.Number)
    }

    private func scalar(): Unit {
        let start = pos
        if (peek() == b'"' || (toml && peek() == b'\'')) {
            quoted(CodeKind.StringLiteral, allowTriple: toml)
        } else if (peek() == b't' || peek() == b'f' || (!toml && peek() == b'n')) {
            while (fenceName(peek())) { pos++ }
            let word = source[start..pos]
            if (word != "true" && word != "false" && word != "null") {
                throw IllegalArgumentException("invalid literal")
            }
            emit(start, CodeKind.Literal)
        } else if (toml && fenceDigit(peek()) && ((pos + 4 < source.size && source[pos + 4] == b'-' &&
            fenceDigit(source[pos + 3])) || (pos + 2 < source.size && source[pos + 2] == b':'))) {
            // Date/time spellings are kept whole, without interpreting calendars or offsets.
            while (fenceDigit(peek()) || peek() == b':' || peek() == b'-' || peek() == b'+' || peek() == b'.' ||
                peek() == b'T' || peek() == b't' || peek() == b'Z' || peek() == b'z' ||
                (pos == start + 10 && peek() == b' ' && pos + 1 < source.size && fenceDigit(source[pos + 1]))) { pos++ }
            emit(start, CodeKind.Literal)
        } else { number() }
    }

    private func key(header: Bool): Unit {
        if (!toml) {
            if (peek() != b'"') { throw IllegalArgumentException("missing object key") }
            quoted(CodeKind.Property); trivia()
            if (peek() != b':') { throw IllegalArgumentException("missing colon") }
            mark(CodeKind.Punctuation); trivia()
            return
        }
        let kind = if (header) { CodeKind.Meta } else { CodeKind.Property }
        while (true) {
            spaces()
            let start = pos
            if (peek() == b'"' || peek() == b'\'') { quoted(kind) }
            else {
                while (fenceName(peek()) || fenceDigit(peek()) || peek() == b'-') { pos++ }
                if (start == pos) { throw IllegalArgumentException("missing key") }
                emit(start, kind)
            }
            spaces()
            if (peek() != b'.') { break }
            mark(CodeKind.Punctuation)
        }
        if (!header) {
            if (peek() != b'=') { throw IllegalArgumentException("missing assignment") }
            mark(CodeKind.Operator); spaces()
        }
    }

    // The stack contains only closing delimiters, bounded by the span limit.
    // Neither a deeply nested JSON array nor an inline table recurses on the host stack.
    private func value(closers: ArrayList<Byte>): Unit {
        while (true) {
            if (peek() == b'{' || peek() == b'[') {
                let close = if (peek() == b'{') { b'}' } else { b']' }
                mark(CodeKind.Punctuation); trivia()
                if (peek() != close) {
                    closers.add(close)
                    if (close == b'}') { key(false) }
                    continue
                }
                mark(CodeKind.Punctuation)
            } else { scalar() }
            while (true) {
                if (closers.isEmpty()) { return }
                let close = closers[closers.size - 1]
                trivia()
                if (peek() == b',') {
                    mark(CodeKind.Punctuation); trivia()
                    if (!toml || close != b']' || peek() != close) {
                        if (close == b'}') { key(false) }
                        break
                    }
                }
                if (peek() != close) { throw IllegalArgumentException("missing delimiter") }
                mark(CodeKind.Punctuation); closers.remove(at: closers.size - 1)
            }
        }
    }

    private func document(): Unit {
        let closers = ArrayList<Byte>()
        trivia()
        if (!toml) {
            value(closers); trivia()
            if (pos != source.size) { throw IllegalArgumentException("trailing data") }
            return
        }
        while (pos < source.size) {
            if (peek() == b'[') {
                mark(CodeKind.Punctuation)
                let array = peek() == b'['
                if (array) { mark(CodeKind.Punctuation) }
                key(true)
                if (peek() != b']') { throw IllegalArgumentException("missing table delimiter") }
                mark(CodeKind.Punctuation)
                if (array) {
                    if (peek() != b']') { throw IllegalArgumentException("missing table delimiter") }
                    mark(CodeKind.Punctuation)
                }
            } else { key(false); value(closers) }
            spaces()
            if (pos < source.size && peek() != b'#' && peek() != b'\r' && peek() != b'\n') {
                throw IllegalArgumentException("trailing data")
            }
            trivia()
        }
    }

    private func parameter(): Unit {
        let start = pos
        pos++
        if (take(b'{')) {
            if (peek() == b'}') { throw IllegalArgumentException("empty parameter") }
            var depth: Int64 = 1
            while (pos < source.size && depth > 0) {
                if (take(b'{')) { depth++ }
                else if (take(b'}')) { depth-- }
                else if (peek() == b'\\') { escape(false) }
                else { pos++ }
            }
            if (depth != 0) { throw IllegalArgumentException("unterminated-token") }
        } else if (fenceName(peek())) {
            while (fenceName(peek()) || fenceDigit(peek())) { pos++ }
        } else if (fenceDigit(peek()) || peek() == b'?' || peek() == b'#' || peek() == b'$' ||
            peek() == b'@' || peek() == b'*' || peek() == b'!' || peek() == b'-') { pos++ }
        else { return }
        emit(start, CodeKind.Property)
    }

    private func shell(): Unit {
        var boundary = true
        var command = true
        var substitutionDepth: Int64 = 0
        while (pos < source.size) {
            let start = pos
            match (peek()) {
                case b' ' | b'\t' => spaces(); boundary = true; continue
                case b'\r' | b'\n' => pos++; boundary = true; command = true; continue
                case b';' | b'|' | b'&' | b'(' | b')' =>
                    if (substitutionDepth > 0) {
                        if (peek() == b'(') { substitutionDepth++ }
                        else if (peek() == b')') { substitutionDepth-- }
                    }
                    mark(CodeKind.Operator); boundary = true; command = true; continue
                case b'<' | b'>' => mark(CodeKind.Operator); boundary = true; continue
                case b'#' => if (boundary) { comment(); continue } else { pos++ }
                case b'\\' => escape(false)
                case b'"' | b'\'' | b'`' => quoted(CodeKind.StringLiteral)
                case b'$' =>
                    if (pos + 1 < source.size && source[pos + 1] == b'(') {
                        pos += 2; substitutionDepth++
                        emit(start, CodeKind.Operator); boundary = true; command = true; continue
                    }
                    if (pos + 1 < source.size && source[pos + 1] == b'\'') {
                        pos++; quoted(CodeKind.StringLiteral, ansi: true)
                    } else { parameter() }
                case b'=' => mark(CodeKind.Operator)
                case _ =>
                    if (fenceName(peek())) {
                        while (fenceName(peek()) || fenceDigit(peek()) || peek() == b'-') { pos++ }
                        if (boundary) {
                            match (source[start..pos]) {
                                case "if" | "then" | "elif" | "else" | "fi" | "case" | "esac" | "for" |
                                    "select" | "while" | "until" | "do" | "done" | "in" | "function" |
                                    "export" | "local" | "declare" | "return" | "break" | "continue" =>
                                    emit(start, CodeKind.Keyword); command = true; boundary = false; continue
                                case _ =>
                                    if (peek() == b'=') { emit(start, CodeKind.Property) }
                                    else if (command) { emit(start, CodeKind.Function) }
                            }
                        }
                    } else if (fenceDigit(peek())) {
                        while (fenceDigit(peek())) { pos++ }
                        if (boundary || (start > 0 && source[start - 1] == b'=')) { emit(start, CodeKind.Number) }
                    } else { pos++ }
            }
            boundary = false
            command = false
        }
        if (substitutionDepth != 0) { throw IllegalArgumentException("unterminated-token") }
    }
}
