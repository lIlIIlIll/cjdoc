package oros.text

import std.unicode.*

/// Immutable case-insensitive substring query.
/// Matches exactly like text.toLower().contains(needle.toLower()); no normalization.
public struct CaseInsensitiveQuery {
    private let needle: String
    private let ascii: Bool

    public init(needle: String) {
        this.needle = needle.toLower()
        this.ascii = isAscii(this.needle)
    }

    public func matches(text: String): Bool {
        if (needle.isEmpty()) { return true }
        if (isAscii(text)) {
            if (!ascii) { return false }
            if (text.size < needle.size) { return false }
            let last = text.size - needle.size
            var start: Int64 = 0
            while (start <= last) {
                if (asciiCaseEquals(text, start, start + needle.size, needle)) { return true }
                start++
            }
            false
        } else {
            text.toLower().contains(needle)
        }
    }
}
