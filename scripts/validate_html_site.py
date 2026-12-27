#!/usr/bin/env python3
"""Validate every cjdoc HTML page, local link, search target, and script sink."""

from __future__ import annotations

import argparse
import hashlib
import re
import sys
from bisect import bisect_left, bisect_right
from collections.abc import Callable, Iterator, Sequence
from html import unescape
from html.parser import HTMLParser
from operator import itemgetter
from pathlib import Path
from typing import Self
from urllib.parse import quote, unquote, unquote_plus, urlsplit
from xml.etree import ElementTree

try:
    from .strict_json import strict_loads
except ImportError:  # Direct script execution.
    from strict_json import strict_loads

EXPECTED_CSP = (
    "default-src 'none'; script-src 'self' file:; style-src 'self' file:; img-src 'self' file:; "
    "base-uri 'none'; form-action 'none'"
)
VOID_ELEMENTS = {"area", "base", "br", "col", "embed", "hr", "img", "input", "link", "meta", "source", "track", "wbr"}
# Check paths in parsed text flows, not in raw markup. Inline formatting
# and non-rendering elements do not interrupt text; visible controls do.
PATH_TEXT_BREAKS = {
    "br", "embed", "hr", "img", "input",
    "address", "article", "aside", "audio", "blockquote", "body", "canvas", "caption", "dd",
    "details", "dialog", "div", "dl", "dt", "fieldset", "figcaption", "figure", "footer", "form",
    "h1", "h2", "h3", "h4", "h5", "h6", "head", "header", "hgroup", "html", "iframe",
    "legend", "li", "main", "math", "menu", "nav", "object", "ol", "p", "pre",
    "section", "select", "style", "summary", "svg", "table", "tbody", "td", "textarea",
    "tfoot", "th", "thead", "title", "tr", "ul", "video",
}
CANONICAL_SEARCH_JS_SHA256 = "c779299595fce4a241e2842d82f970f9140ee3403813b9ba495bafb56e143768"
CANONICAL_SEARCH_WITH_COMMENT_FIELDS_JS_SHA256 = "809210ed15bc8f57e368538e4f3f4526f6604ffe25d7bc8372fbb408e8475170"
CANONICAL_THEME_BOOTSTRAP_JS_SHA256 = "3dc968472190aab99c8a0db38a612cf95640e5a45b88f759d67480aa9fd115fd"
CANONICAL_SYMBOL_ALIAS_JS_SHA256 = "601425eaed9db6165c2097148280088c6df3c85a001618e27926e90c54c3e2a4"
TAG_ID = re.compile(r"^[A-Za-z0-9_-]{1,64}$")
# Every ARIA/form attribute whose value names another element by ID. The reader
# creates its dialogs on first request, so these references are checked in the
# served markup only for elements that are actually emitted.
IDREF_ATTRIBUTES = {
    "aria-controls", "aria-labelledby", "aria-describedby", "aria-owns",
    "aria-flowto", "aria-activedescendant", "aria-details", "aria-errormessage",
    "for", "headers", "list", "form",
}
CLASSIFICATION_CONTROL = re.compile(r"[\x00-\x1f\x7f]")
CLASSIFICATION_ASCII_WHITESPACE = re.compile(r"[ \t\n\r\f\v]*")
POSIX_LOCAL_ROOTS = r"(?:home|tmp|Users|root|var)"
INLINE_REFERENCE_TAGS = {"a", "code", "kbd", "samp", "tt", "var"}
# The reader stores the same relative destinations in links, copy buttons
# and sidebar state. Only package tree keys are URLs; other keys are IDs.
URI_ATTRIBUTES = {
    "href", "src", "action", "formaction", "poster", "cite",
    "data-cjdoc-copy-link", "data-cjdoc-current-page", "data-cjdoc-root-prefix", "data-cjdoc-api-prefix",
}
# A plain relative reference has a nonempty first segment without a colon
# before its first slash. A drive path does not qualify as such a reference.
# Unlike an explicit HTTP URL, a relative reference cannot absorb the
# delimiter introducing another value. In particular, the opening bracket
# in "source=[/home/...]" is not a directory name.
PROSE_QUOTE_PAIRS = {"“": "”", "‘": "’", "«": "»", "‹": "›", "「": "」", "『": "』"}
PROSE_BRACKETS = {
    "[": "]", "(": ")", "{": "}", "（": "）", "［": "］", "｛": "｝", "【": "】",
    "〈": "〉", "《": "》", "〔": "〕", "〖": "〗", "〘": "〙", "〚": "〛",
}
PROSE_BRACKET_OPEN = re.escape("".join(PROSE_BRACKETS))
PROSE_BRACKET_TOKEN = re.compile(f"[{PROSE_BRACKET_OPEN}{re.escape(''.join(PROSE_BRACKETS.values()))}]")
PROSE_OPEN = f"'{''.join(PROSE_QUOTE_PAIRS)}{PROSE_BRACKET_OPEN}"
# Preserve punctuation even at the end of a Windows component. A space
# can join words in one name, but not an independent quoted path or drive.
DRIVE_WORD = r"""(?:(?![A-Za-z]:|[;,&#][\w.-]+=)[^:?*|\s<>"`])+"""
# A quoted argument is one path. Outside quotes, only an attached path
# makes a hyphenated word a switch rather than part of a directory name.
DRIVE_ARGUMENT = rf"""[\w.-]+=|(?:-[A-Za-z]+)?[{PROSE_OPEN}]*(?:[A-Za-z]:)?[\\/]"""
WINDOWS_DRIVE_PATH = re.compile(
    r"""(?P<windows>(?<=")[A-Za-z]:[\\/][^:?*|<>"\r\n]*(?=")"""
    r"""|(?<=')[A-Za-z]:[\\/][^:?*|<>"\r\n]*?(?='(?!\w))"""
    rf"""|[A-Za-z]:[\\/]+(?:{DRIVE_WORD}(?: +(?!(?:{DRIVE_ARGUMENT}))(?=\S){DRIVE_WORD})*)?)"""
)
LOCAL_FILESYSTEM_PATH = re.compile(
    # A one-letter directory before ':' in ./x:/home is not a drive.
    # A backslash cannot belong to an interior URL segment.
    r"""(?:(?<![A-Za-z0-9_/])|(?<=/)(?=[A-Za-z]:[^:?\s<>"`]*\\)|(?<![A-Za-z0-9_./-])/+"""
    # A separate switch token can be joined to a drive (/IC:\Users, -LD:\Users).
    rf"""|(?P<switch>(?<![^\s"`{PROSE_OPEN}])[/-][A-Za-z]+)"""
    r"|(?P<file_url>(?<![A-Za-z0-9_])(?i:file):(?://(?i:localhost)/|/{1,3})))"
    rf"{WINDOWS_DRIVE_PATH.pattern}|(?P<posix>/{POSIX_LOCAL_ROOTS}/)"
)
CAPTION_OPEN = "\"'" + "".join(PROSE_BRACKETS) + "".join(PROSE_QUOTE_PAIRS)
CAPTION_CLOSE = ".,;:!?，。；：！？、'\"" + "".join(PROSE_BRACKETS.values()) + "".join(PROSE_QUOTE_PAIRS.values())
RELATIVE_DELIMITERS = rf"""\s<>"`=,;&{PROSE_OPEN}"""
RELATIVE_REFERENCE_PATH = rf"""[^?#{RELATIVE_DELIMITERS}\\]*"""
RELATIVE_REFERENCE_BOUNDARY = rf"""(?<![^{RELATIVE_DELIMITERS}])"""
# Bare paths in prose have no href to disambiguate sentence punctuation.
# A bare switch such as -I or -L can introduce an absolute argument.
# Require a directory-like first component, not a switch or a prose prefix.
PROSE_DIRECTORY = re.compile(r"[\w.][\w.~+-]*(?:/[\w.~+-]+)*")
PROSE_FILE = re.compile(r"(?:/[\w.~+-]+)*/[\w~-]+\.\w+")
# Chinese location and direction markers need no space before the path.
PROSE_PATH_MARKER = re.compile(r"[在从到至见]|\w*(?:位于|文件在|保存在|放在|写入|打开|复制到|移至|参见|(?:路径|目录)[为是])")
DRIVE_SEGMENT = re.compile(r"/[A-Za-z]:")
# RFC 3986 permits apostrophes in both user-info and a registered name.
# Prose quotes are delimited separately, rather than excluded from the URI.
HTTP_USER_INFO = r"""(?:(?:[A-Za-z0-9._~!$&'()*+,;=:-]|%[0-9A-Fa-f]{2})*@)?"""
HTTP_AUTHORITY = rf"""{HTTP_USER_INFO}[^/?#\s<>"`\\@]+"""
HTTP_LINK_LABEL = re.compile(rf"""(?i:https?)://{HTTP_AUTHORITY}[^\s<>"`\\]*""")
TRAILING_HTTP_LABEL = re.compile(rf"(?<![A-Za-z0-9+._-]){HTTP_LINK_LABEL.pattern}\Z")
ATTACHED_WEB_SCHEME = re.compile(r"(?<=[A-Za-z0-9+._-])(?i:https?://|file:/)")
ATTACHED_DRIVE = re.compile(r"(?<=[A-Za-z0-9_])[A-Za-z]:[\\/]")
URL_IGNORED_WHITESPACE = str.maketrans("", "", "\t\r\n")
UNC_HOST = r"[A-Za-z0-9_][A-Za-z0-9._-]*"
# Apostrophes belong to share and directory names. As with HTTP, only a
# matching opening quote establishes a quoted reference.
UNC_WORD = r"""[^:/?#\s<>"`\\]+"""
# A space joins words, not a separate (possibly quoted) absolute path.
UNC_COMPONENT = rf"{UNC_WORD}(?: +(?![{PROSE_OPEN}][\\/]){UNC_WORD})*"
WEB_REFERENCE_PATH = re.compile(
    rf"""(?P<http>(?P<quoted>[{PROSE_OPEN}])?"""
    rf"""(?<![A-Za-z0-9+._-])(?i:https?)://"""
    rf"""(?P<authority>{HTTP_AUTHORITY})(?:/|(?=[?#])))"""
    rf"""[^?#\s<>"`\\]*"""
    # Displayed UNC paths may mix slash styles. A colon terminates the
    # share path; it cannot be part of a Windows path component.
    # //home/... can name /home/... on POSIX. Only those ambiguous
    # forward-slash prefixes are excluded, not an explicit UNC spelling.
    rf"""|(?P<unc>(?:(?P<unc_quoted>[{PROSE_OPEN}])|{RELATIVE_REFERENCE_BOUNDARY})"""
    # An explicit authority disambiguates file://home/share from //home/share.
    rf"""(?:(?i:file:)|(?!//{POSIX_LOCAL_ROOTS}/))[\\/]{{2}}(?!(?i:localhost)[\\/]){UNC_HOST}[\\/]"""
    rf"""(?:{UNC_COMPONENT}(?:[\\/]{UNC_COMPONENT})*[\\/]?)?)"""
    # Match file URLs after HTTP and UNC so a file-like web segment or
    # remote share retains its own path boundaries.
    r"""|(?P<file>(?<![A-Za-z0-9+._-])(?i:file):[^?#\s<>"`]+)"""
    # A drive at the root is also a Windows file URL pathname. A drive-like
    # segment after a real web authority or a directory remains a URL segment.
    rf"""|{RELATIVE_REFERENCE_BOUNDARY}(?!/+[A-Za-z]:[\\/])"""
    rf"""(?:/|[^:/?#{RELATIVE_DELIMITERS}\\]+/){RELATIVE_REFERENCE_PATH}"""
)
# Unlike prose and form fields, a URI path has no punctuation delimiters
# before its query or fragment. Its first segment must be relative.
RELATIVE_URI_PATH = re.compile(r"""[^:/?#\s<>"`\\]+/[^?#\s<>"`\\]*""")
URI_COMPONENT_TEXT = r"""[^\s<>"`]*"""
# Code is not necessarily a link. Keep prose and assignment boundaries in
# a command such as ./run;OUT='/root/build'. A separator immediately before
# a slash can still end a directory name, as in ./manual;/home/guide.html.
RELATIVE_PATH_LABEL = re.compile(
    rf"""(?![-+])[^:/?#{RELATIVE_DELIMITERS}\\]+/(?![^?#]*:/)"""
    rf"""(?:[^?#{RELATIVE_DELIMITERS}\\]|[;&](?=/))*(?:[?#]{URI_COMPONENT_TEXT})?""")
WEB_REFERENCE_TAIL = re.compile(rf"[?#]{URI_COMPONENT_TEXT}")
WEB_FIELD_CONTINUATION = re.compile(URI_COMPONENT_TEXT)
# A balanced prose quote takes priority over internal URI characters, even
# when an apostrophe occurs immediately before a path separator.
APOSTROPHE_BOUNDS = {
    # Do not search past a new quoted value, even without whitespace.
    opening: (re.compile(closing + rf"(?=[.,;:!?)}}\]。，、；：！？）】]*(?:\s|$|[{PROSE_OPEN}]))"),
              re.compile(closing + r"(?=[/?#\\)\]},]|\.{1,2}/|[A-Za-z][A-Za-z0-9+.-]*:/|[A-Za-z]:\\)"))
    for opening, closing in (("'", "'"), ("‘", PROSE_QUOTE_PAIRS["‘"]))
}
# A relative URL displayed as text can have a single segment or just a tail.
SHORT_RELATIVE_WEB_TAIL = re.compile(
    rf"""{RELATIVE_REFERENCE_BOUNDARY}[^:/?#=&\s<>"'`\\]*[?#](?P<components>[^\s<>"'`]*)"""
)


def _closing_prose_bracket(text: str, opening: str, start: int, end: int) -> int:
    # IPv6 host literals and parentheses in URL paths can be nested pairs.
    closing = PROSE_BRACKETS[opening]
    depth = 0
    for token in PROSE_BRACKET_TOKEN.finditer(text, start, end):
        if token[0] == opening:
            depth += 1
        elif token[0] == closing:
            if depth == 0:
                return token.start()
            depth -= 1
    return -1


def _web_reference_bounds(text: str, cursor: int = 0, *,
                          uri_spans: Sequence[tuple[int, int]] | None = None) -> Iterator[tuple[re.Match[str], int, int | None]]:
    """Yield each reference, its effective path end, and any closing prose delimiter."""
    while (reference := WEB_REFERENCE_PATH.search(text, cursor)) is not None:
        end = reference.end()
        closing_quote = None
        opening = reference["quoted"] or reference["unc_quoted"]
        if opening:
            tail = WEB_REFERENCE_TAIL.match(text, end)
            start = reference.start("authority") if reference["http"] is not None else reference.start("unc") + 1
            limit = tail.end() if tail else end
            if uri_spans and reference["http"] is not None:
                # An outside delimiter can close after a marked URL, not
                # inside it. Keep the closing boundary even after a query.
                begin = reference.start() + 1
                index = bisect_right(uri_spans, begin, key=itemgetter(0)) - 1
                if index >= 0 and uri_spans[index][0] == begin < uri_spans[index][1]:
                    start = uri_spans[index][1]
            if opening in APOSTROPHE_BOUNDS:
                trailing, adjacent = APOSTROPHE_BOUNDS[opening]
                quote = trailing.search(text, start, limit) or adjacent.search(text, start, limit)
                closing = quote.start() if quote else text.find(PROSE_QUOTE_PAIRS.get(opening, opening), start, limit)
            elif opening in PROSE_BRACKETS:
                closing = _closing_prose_bracket(text, opening, start, limit)
            else:
                closing = text.find(PROSE_QUOTE_PAIRS[opening], start, limit)
            if closing != -1:
                closing_quote = closing
                end = min(end, closing)
        yield reference, end, closing_quote
        cursor = end + 1 if end == closing_quote else end


def has_absolute_filesystem_path(text: str, *, uri: bool = False,
                                 uri_spans: Sequence[tuple[int, int]] | None = ()) -> bool:
    # Metadata and comments are prose without inline link spans.
    if uri:
        # URL parsing ignores these characters even when they appeared in
        # the HTML as character references. Prose still uses its own bounds.
        text = text.translate(URL_IGNORED_WHITESPACE)
        # Split before decoding. An escaped delimiter is path data, and a
        # query value must not receive a second round of percent decoding.
        separator = re.search("[?#]", text)
        end = separator.start() if separator else len(text)
        if text.find("%", 0, end) != -1:
            path = unquote(text[:end]).lstrip()
            if re.match(r"(?i:file:|[a-z]:|[/\\])", path) and _has_literal_filesystem_path(path):
                return True
        if not RELATIVE_URI_PATH.fullmatch(text, 0, end) and _has_literal_filesystem_path(
                text, stop=end, allow_relative_posix=True):
            return True
        return separator is not None and _has_filesystem_path_in_uri_tail(text[separator.end():])

    if "?" not in text and "#" not in text and "%" not in text:
        return ("/" in text or "\\" in text) and _has_literal_filesystem_path(text, uri_spans=uri_spans)
    # Check a displayed URI's tail as URI fields, not a second time as prose.
    # Everything outside those bounds still uses the unrelaxed prose check.
    start = 0
    for reference, end, closing_quote in _web_reference_bounds(text, uri_spans=uri_spans):
        if end < start:
            continue
        file_path = reference["file"]
        if file_path and "%" in file_path and _has_literal_filesystem_path(unquote(file_path)):
            return True
        tail = WEB_REFERENCE_TAIL.match(text, end)
        if tail is None:
            continue
        tail_end = min(tail.end(), closing_quote) if closing_quote is not None else tail.end()
        if (_has_literal_filesystem_path(text, start, end, uri_spans=uri_spans)
                or _has_filesystem_path_in_uri_tail(text[end + 1:tail_end])):
            return True
        start = tail_end
    return (_has_literal_filesystem_path(text, start, uri_spans=uri_spans)
            or "%" in text and any(_has_filesystem_path_in_uri_tail(reference["components"])
                                   for reference in SHORT_RELATIVE_WEB_TAIL.finditer(text)))


DECODED_URI_FIELD_SEPARATOR = re.compile(r"[?#&]|;(?=[^;?#&=]*=)")


def _has_decoded_uri_path(decoded: str) -> bool:
    # The first URL's path can contain literal & and ; assignments. Only
    # after ? or # do sibling fields bound the next URL, at any depth.
    tail = re.search(r"[?#]", decoded)
    start = 0
    for separator in DECODED_URI_FIELD_SEPARATOR.finditer(decoded, tail.start() if tail else len(decoded)):
        if _has_literal_filesystem_path(decoded[start:separator.start()], allow_relative_posix=True):
            return True
        start = separator.end()
    return _has_literal_filesystem_path(decoded[start:], allow_relative_posix=True)


def _has_filesystem_path_in_uri_tail(components: str) -> bool:
    # Split before decoding so a URL in one value cannot absorb a path
    # in the next parameter or fragment.
    # Semicolons can also occur in a nested URL's path. Only a literal
    # semicolon introducing a new assignment separates fields.
    for parameter in re.split(r"[&#]|;(?=[^;&#=]*=)", components):
        name, _, value = parameter.partition("=")
        for field in (name, value):
            if "/" not in field and "\\" not in field and "%" not in field:
                continue
            # A form separator is a space, but %2B is a literal plus. Keep
            # plus signs in a complete nested web URL's pathname as URL data.
            decoded = unquote(field)
            if HTTP_LINK_LABEL.fullmatch(decoded):
                if _has_decoded_uri_path(decoded):
                    return True
            else:
                if "+" in field:
                    decoded = unquote_plus(field)
                # A complete relative path keeps its internal punctuation.
                # Never extend that exemption to a query, fragment or assignment.
                if "?" not in decoded and "#" not in decoded and RELATIVE_PATH_LABEL.fullmatch(decoded):
                    continue
                if _has_literal_filesystem_path(decoded, allow_relative_posix=True):
                    return True
    return False


def _prose_directory(text: str, start: int, end: int) -> bool:
    if start and not text[start - 1].isspace():
        if text[start - 1] != "=" and text[start - 1] not in CAPTION_OPEN:
            return False
        if text[start - 1] in "\"'" and start > 1 and text[start - 2].isalnum():
            return False
    # A filename alone cannot turn an introductory phrase into a directory.
    # Explicit relative paths and URL labels have already been handled.
    if start < end and not text[start].isascii() and text.find("/", start, end) < 0:
        if PROSE_PATH_MARKER.fullmatch(text, start, end) or not PROSE_FILE.match(text, end):
            return False
    return PROSE_DIRECTORY.fullmatch(text, start, end) is not None


def _windows_profile(path: str) -> bool:
    # Parent components can reach a profile, but cannot unpublish a user
    # name already shown. Users/../assets alone names no account.
    depth = 0
    profile = False
    for part in re.split(r"[\\/]+", path[2:]):
        if not part or part == ".":
            continue
        if part == "..":
            depth = max(0, depth - 1)
            continue
        if depth == 0:
            profile = part.rstrip(" .").lower() == "users"
        elif profile:
            return True
        depth += 1
    return depth > 0 and profile


def _path_exceeds_reference(path: re.Match[str], end: int) -> bool:
    # A drive token can consume closing punctuation or following prose.
    # Check that the drive starts inside the URL and uses URL separators.
    return path.end() > end and not (path["windows"] and path.start("windows") + 3 <= end
                                     and "\\" not in path["windows"])


def _has_literal_filesystem_path(text: str, start: int = 0, stop: int | None = None, *,
                                 allow_relative_posix: bool = False,
                                 uri_spans: Sequence[tuple[int, int]] | None = None) -> bool:
    references = _web_reference_bounds(text, start, uri_spans=uri_spans)
    reference = None
    for path in LOCAL_FILESYSTEM_PATH.finditer(text, start, len(text) if stop is None else stop):
        if path["windows"] and not _windows_profile(path["windows"]):
            continue
        # Only exempt candidates fully inside the path. Backslashes, query
        # parameters and fragments can still carry raw local-file values.
        while reference is None or reference[1] <= path.start():
            reference = next(references, None)
            if reference is None:
                return True
        match, end, _ = reference
        if path.start() < match.start() or _path_exceeds_reference(path, end):
            return True
        # Once inside an HTTP path, "file:" is segment text, not a scheme.
        # A separate file URL, including one passed as a query value, is local.
        if match["http"] is not None:
            continue
        # The slash in an attached /I switch is not a relative URL root.
        if match["file"] is not None or path["file_url"] is not None or path["switch"] is not None:
            return True
        if path["posix"] is not None and match["unc"] is None:
            # A surrounding file: URI or absolute path takes precedence
            # over a relative link whose label supplies just its tail.
            if uri_spans:
                index = bisect_right(uri_spans, path.start(), key=itemgetter(0)) - 1
                if index >= 0:
                    begin, limit = uri_spans[index]
                    if (begin < path.start() and path.end() <= limit
                            and (match.start() >= begin or text[match.start()] != "/")):
                        continue
            # Outside a confirmed URL, ./bin:/home/... starts another
            # search-path element, not a child of the relative directory.
            if path.start() > match.start() and text[path.start() - 1] == ":":
                # Like guide/C:/Users, guide/C:/home may display a drive
                # segment. An assignment such as PATH=./x:/home is a list.
                if (path.start() - match.start() > 3
                        and DRIVE_SEGMENT.fullmatch(text, path.start() - 3, path.start())
                        and not text.endswith(("=", "='", '="'), 0, match.start())):
                    continue
                return True
            if text.startswith(("./", "../"), match.start()):
                continue
            # Rendered prose can name a path without a link or code element.
            # Only a relative directory prefix qualifies, never a root, an
            # assignment separator, or text ending in a closing delimiter.
            if uri_spans is not None and _prose_directory(text, match.start(), path.start()):
                continue
            if not allow_relative_posix or text[match.start()] == "/":
                return True
    return False


def valid_classification_title(value: object) -> bool:
    return (
        isinstance(value, str)
        and 1 <= len(value) <= 256
        and len(value.encode("utf-8")) <= 256
        and CLASSIFICATION_CONTROL.search(value) is None
        and CLASSIFICATION_ASCII_WHITESPACE.fullmatch(value) is None
    )


# A browser closes the paragraph before these starts, even through inline
# wrappers. Literal descendants can then escape an inert <p> ancestor.
CLOSES_PARAGRAPH = {
    "address", "article", "aside", "blockquote", "center", "dd", "details", "dialog", "dir", "div",
    "dl", "dt", "fieldset", "figcaption", "figure", "footer", "form", "header", "hgroup", "hr",
    "li", "listing", "main", "menu", "nav", "ol", "p", "pre", "search", "section", "summary",
    "table", "ul", "xmp",
}
P_SCOPE_BOUNDARIES = {
    "html", "template", "object", "button", "td", "th", "caption", "table",
    "marquee", "applet", "svg", "math",
}
FORM_SCOPE_BOUNDARIES = P_SCOPE_BOUNDARIES - {"button"}
TABLE_FORM_PARENTS = {"table", "tbody", "tfoot", "thead", "colgroup", "tr"}
FORMATTING_ELEMENTS = {"a", "b", "big", "code", "em", "font", "i", "nobr", "s", "small", "strike", "strong", "tt", "u"}
IMPLIED_END_TAGS = {"dd", "dt", "li", "optgroup", "option", "p", "rb", "rp", "rt", "rtc"}
HEADINGS = {"h1", "h2", "h3", "h4", "h5", "h6"}


class HeadingParser(HTMLParser):
    # Older 3.12 parsers tokenize apparent tags in title/textarea as elements.
    if not hasattr(HTMLParser, "RCDATA_CONTENT_ELEMENTS"):
        CDATA_CONTENT_ELEMENTS = ("script", "style", "xmp", "iframe", "noembed", "noframes", "title", "textarea")

    def __init__(self, *, scripting: bool = True) -> None:
        super().__init__(convert_charrefs=True)
        self.scripts_enabled = scripting
        self.has_noscript = False
        self.errors: list[str] = []
        self.heading_level = 0
        self.h1_count = 0
        self.inert_depth = 0
        self.foreign_depth = 0
        self._form_open = False
        self._next_uid = 0
        self._literal_tags: list[tuple[str, int]] = []
        self._outline_stack: list[tuple[str, bool, int]] = []

    def _scope_boundary(self, tag: str) -> bool:
        return tag in P_SCOPE_BOUNDARIES or (self.scripts_enabled and tag == "noscript")

    def _pop_outline_to(self, target: int) -> None:
        while len(self._outline_stack) > target:
            _, own_inert, _ = self._outline_stack.pop()
            if own_inert:
                self.inert_depth -= 1

    def parse_page(self, text: str) -> Self | None:
        self.feed(text)
        self.close()
        if not self.has_noscript or not self.scripts_enabled:
            return None
        # The fallback must neither fill gaps in the active outline nor create its own.
        fallback = type(self)(scripting=False)
        fallback.feed(text)
        fallback.close()
        if not self.errors:
            self.errors.extend(fallback.errors)
        return fallback

    def handle_startendtag(self, tag: str, attrs: list[tuple[str, str | None]]) -> None:
        # HTML ignores the closing slash on non-void elements, unlike SVG and MathML.
        in_raw_noscript = (
            self.scripts_enabled and not self.foreign_depth
            and any(item[0] == "noscript" for item in self._outline_stack)
        )
        self.handle_starttag(tag, attrs)
        if tag not in VOID_ELEMENTS:
            if not self.foreign_depth and not in_raw_noscript:
                self.errors.append(f"non-void HTML element <{tag}> cannot self-close")
            self.handle_endtag(tag)

    def handle_starttag(self, tag: str, attrs: list[tuple[str, str | None]]) -> None:
        tag = tag.lower()
        if self.scripts_enabled and not self.foreign_depth and any(item[0] == "noscript" for item in self._outline_stack):
            return
        if tag in ("svg", "math"):
            self.foreign_depth += 1
        if tag == "noscript":
            self.has_noscript = True
        if not self.foreign_depth and tag == "form":
            if not any(item[0] == "template" for item in self._outline_stack):
                if self._form_open:
                    return
                self._form_open = True
                if self._outline_stack and self._outline_stack[-1][0] in TABLE_FORM_PARENTS:
                    return
        if not self.foreign_depth:
            if tag in HEADINGS or tag in CLOSES_PARAGRAPH:
                for index in range(len(self._outline_stack) - 1, -1, -1):
                    ancestor, _, _ = self._outline_stack[index]
                    if ancestor == "p":
                        if not any(outer_inert for _, outer_inert, _ in self._outline_stack[:index]):
                            for closed_tag, closed_inert, _ in self._outline_stack[index + 1:]:
                                if closed_inert and closed_tag in FORMATTING_ELEMENTS:
                                    self.errors.append(
                                        f"<{tag}> implicitly closes <p> across inert <{closed_tag}>"
                                    )
                                    break
                        self._pop_outline_to(index)
                        break
                    if self._scope_boundary(ancestor):
                        break
            if tag in HEADINGS and self._outline_stack and self._outline_stack[-1][0] in HEADINGS:
                self._pop_outline_to(len(self._outline_stack) - 1)
        own_inert = (
            tag in ("template", "datalist")
            or (tag == "noscript" and self.scripts_enabled)
            or any(
                name in ("hidden", "inert") or name == "aria-hidden" and (value or "").strip().lower() == "true"
                for name, value in attrs
            )
        )
        if tag not in VOID_ELEMENTS:
            uid = self._next_uid
            self._next_uid += 1
            self._literal_tags.append((tag, uid))
            self._outline_stack.append((tag, own_inert, uid))
            if own_inert:
                self.inert_depth += 1
        if self.inert_depth or own_inert:
            return
        if tag in HEADINGS:
            level = int(tag[1])
            if level > self.heading_level + 1:
                prior = f"h{self.heading_level}" if self.heading_level else "page start"
                self.errors.append(f"heading level skips from {prior} to h{level}")
            self.heading_level = level
            if level == 1:
                self.h1_count += 1

    def handle_endtag(self, tag: str) -> None:
        tag = tag.lower()
        if self.scripts_enabled and not self.foreign_depth and any(item[0] == "noscript" for item in self._outline_stack):
            if tag != "noscript":
                return
        if self.foreign_depth and tag in ("svg", "math"):
            self.foreign_depth -= 1
        if tag == "form" and not self.foreign_depth:
            if not any(item[0] == "template" for item in self._outline_stack):
                if not self._form_open:
                    return
                self._form_open = False
                for index in range(len(self._outline_stack) - 1, -1, -1):
                    stack_tag, form_inert, form_uid = self._outline_stack[index]
                    if stack_tag == "form":
                        while len(self._outline_stack) > index + 1 and self._outline_stack[-1][0] in IMPLIED_END_TAGS:
                            _, closed_inert, _ = self._outline_stack.pop()
                            if closed_inert:
                                self.inert_depth -= 1
                        if len(self._outline_stack) == index + 1:
                            self._pop_outline_to(index)
                        else:
                            del self._outline_stack[index]
                            if form_inert:
                                child_tag, child_inert, child_uid = self._outline_stack[index]
                                if child_inert:
                                    self.inert_depth -= 1
                                else:
                                    self._outline_stack[index] = (child_tag, True, child_uid)
                        for lit_index in range(len(self._literal_tags) - 1, -1, -1):
                            if self._literal_tags[lit_index][1] == form_uid:
                                del self._literal_tags[lit_index]
                                break
                        return
                    if stack_tag in FORM_SCOPE_BOUNDARIES:
                        return
                return
        if tag not in VOID_ELEMENTS:
            uid = None
            for index in range(len(self._literal_tags) - 1, -1, -1):
                open_tag, tag_uid = self._literal_tags[index]
                if open_tag == tag:
                    uid = tag_uid
                    del self._literal_tags[index:]
                    break
                if self._scope_boundary(open_tag):
                    break
            if uid is not None:
                for index in range(len(self._outline_stack) - 1, -1, -1):
                    if self._outline_stack[index][2] == uid:
                        self._pop_outline_to(index)
                        break

    def close(self) -> None:
        super().close()
        if self.h1_count != 1:
            self.errors.append(f"expected exactly one h1, found {self.h1_count}")


class _PathText:
    def __init__(self) -> None:
        self.parts: list[str] = []
        self.labels: list[tuple[int, str | None]] = []
        self.size = 0
        self.uri_spans: list[tuple[int, int]] = []
        self.token_starts: list[int] = []
        self.inline_roots: list[int] = []
        self.pending_url: tuple[int, int] | None = None

    def copy(self) -> _PathText:
        clone = _PathText()
        clone.parts = self.parts.copy()
        clone.labels = self.labels.copy()
        clone.size = self.size
        clone.uri_spans = self.uri_spans.copy()
        clone.token_starts = self.token_starts.copy()
        clone.inline_roots = self.inline_roots.copy()
        clone.pending_url = self.pending_url
        return clone

    def append(self, data: str, starts_element: bool) -> None:
        if not data:
            return
        if starts_element and self.parts and data.startswith("/"):
            self.inline_roots.append(len(self.parts))
        # Create a boundary only on the first text of a label. Empty or
        # hidden markup must not split a field in the visible text flow.
        index = len(self.parts)
        if self.labels and self.labels[-1][0] == index:
            if self.pending_url is not None:
                self.uri_spans.append(self.pending_url)
            if any(href for start, href in reversed(self.labels) if start == index):
                # A caption is independent of the preceding URL's last
                # field even if it does not display its own destination.
                self.uri_spans.append((self.size, self.size))
            elif index:
                self.token_starts.append(self.size)
        self.pending_url = None
        self.parts.append(data)
        self.size += len(data)

    def open_label(self, href: str | None) -> None:
        self.labels.append((len(self.parts), href))

    def close_label(self) -> None:
        if not self.labels:
            return
        index, href = self.labels.pop()
        if index == len(self.parts):
            return
        self.pending_url = None
        label = self.parts[index] if index + 1 == len(self.parts) else "".join(self.parts[index:])
        trimmed = label.rstrip()
        # Bind an exact displayed destination before looking for an embedded
        # URL: its query value may itself end with another web address.
        offset = self.size - len(label)
        start = trimmed.rfind(href) if href else -1
        end = start + len(href) if href else 0
        if (start >= 0 and (start == 0 or trimmed[start - 1].isspace() or trimmed[start - 1] in CAPTION_OPEN)
                and (not trimmed[end:].strip(CAPTION_CLOSE) or trimmed[end].isspace())):
            # Replace only labels inside the exact destination. A caption
            # after it may contain independent links or a local path.
            begin, limit = offset + start, offset + end
            first = bisect_right(self.uri_spans, begin, key=itemgetter(1))
            last = bisect_left(self.uri_spans, limit, key=itemgetter(0))
            self.uri_spans[first:last] = [(begin, limit)]
            self.uri_spans.append((self.size, self.size))
            return
        trailing = TRAILING_HTTP_LABEL.search(trimmed)
        if not trailing and not PROSE_PATH_MARKER.fullmatch(trimmed, 0, trimmed.find("/")):
            trailing = RELATIVE_PATH_LABEL.fullmatch(trimmed)
        if trailing and (not self.uri_spans or self.uri_spans[-1][1] <= offset + trailing.start()):
            span = (offset + trailing.start(), offset + len(trimmed))
            # A redirect may style just the host of the displayed URL.
            # Ordinary text continues that label, but a separate inline
            # token starts a new value unless the outer href joins them.
            enclosing = next((link for _, link in reversed(self.labels) if link), None)
            if enclosing and enclosing != trailing[0]:
                self.pending_url = span
            else:
                self.uri_spans.append(span)
        if href:
            self.uri_spans.append((self.size, self.size))

    def joined_text(self) -> str:
        if len(self.parts) == 1:
            return self.parts[0]
        text = "".join(self.parts)
        if ":/" not in text and ":\\" not in text:
            return text
        # Decide at text-node starts, after entity and inline assembly:
        # the scheme itself may have been split across several nodes.
        starts = []
        offset = 0
        for index, part in enumerate(self.parts):
            scheme = part.startswith(("h", "H", "f", "F")) and ATTACHED_WEB_SCHEME.match(text, offset)
            # Styling a file: segment inside a web address does not start a
            # file URI. A closed link or the next code token does.
            if (scheme and part.startswith(("f", "F")) and (offset, offset) not in self.uri_spans
                    and offset not in self.token_starts
                    and (TRAILING_HTTP_LABEL.search(text, 0, offset)
                         or starts and HTTP_LINK_LABEL.fullmatch(text, starts[-1], offset))):
                scheme = False
            if scheme or (ATTACHED_DRIVE.match(text, offset) and (offset, offset) in self.uri_spans):
                starts.append(offset)
                self.parts[index - 1] += " "
            offset += len(part)
        if not starts:
            return text
        self.uri_spans = [(lo + bisect_right(starts, min(lo, hi - 1)), hi + bisect_right(starts, hi - 1))
                          for lo, hi in self.uri_spans]
        self.token_starts = [offset + bisect_right(starts, offset) for offset in self.token_starts]
        return "".join(self.parts)

    def contains_local_path(self) -> bool:
        if not self.parts:
            return False
        text = self.joined_text()
        # The same markup can split a single path or separate two tokens.
        # First check the continuous text, including encoded query values.
        if has_absolute_filesystem_path(text, uri_spans=self.uri_spans) or self.contains_inline_local_path(text):
            return True
        if not self.uri_spans:
            return False
        # A URL's path or final query value must not absorb following
        # prose. A query or fragment directly after a styled URL still
        # belongs to that URL, up to the next token or prose boundary.
        start = 0
        references = _web_reference_bounds(text, uri_spans=self.uri_spans)
        enclosing = next(references, None)
        for index, (begin, end) in enumerate(self.uri_spans):
            # A relative-looking token may only style the middle of a longer
            # remote path. Don't rescan that path's suffix as standalone prose.
            while enclosing is not None and enclosing[1] <= begin:
                enclosing = next(references, None)
            if enclosing is not None and start <= enclosing[0].start() < begin < end < enclosing[1]:
                match = enclosing[0]
                sibling = bisect_left(self.token_starts, end)
                if ((match["http"] or match["unc"])
                        and (sibling == len(self.token_starts) or self.token_starts[sibling] != end)):
                    continue
            if begin > start and has_absolute_filesystem_path(text[start:begin], uri_spans=[]):
                return True
            if end > begin:
                # Assemble the complete field before decoding. The next
                # independent label, including an anchor edge, caps the URI.
                limit = self.uri_spans[index + 1][0] if index + 1 < len(self.uri_spans) else len(text)
                if end < limit and (text[end] in "?#" or text.find("?", begin, end) >= 0
                                    or text.find("#", begin, end) >= 0):
                    continuation = WEB_FIELD_CONTINUATION.match(text, end, limit)
                    if continuation:
                        token = bisect_left(self.token_starts, end)
                        end = continuation.end()
                        while token < len(self.token_starts) and self.token_starts[token] < end:
                            offset = self.token_starts[token]
                            if text[offset] not in "?#&;":
                                end = offset
                                break
                            token += 1
                if has_absolute_filesystem_path(text[begin:end], uri=True):
                    return True
            start = end
        return start < len(text) and has_absolute_filesystem_path(text[start:], uri_spans=[])

    def contains_inline_local_path(self, text: str) -> bool:
        if len(self.parts) < 2:
            return False
        # A text node can begin a local path directly after prose. Match it
        # in the joined flow so markup can neither split a local path nor turn
        # a styled segment of an ordinary web reference into a local path.
        references = _web_reference_bounds(text, uri_spans=self.uri_spans)
        reference = None
        start = 0
        roots = iter(self.inline_roots)
        root = next(roots, None)
        drives = (m for m in LOCAL_FILESYSTEM_PATH.finditer(text) if m["windows"])
        drive = None
        for part_index, part in enumerate(self.parts):
            boundary = start
            start += len(part)
            if not boundary:
                continue
            posix = part_index == root
            if posix:
                root = next(roots, None)
            path = (LOCAL_FILESYSTEM_PATH if posix else WINDOWS_DRIVE_PATH).match(text, boundary)
            if path is None or (path["windows"] and not _windows_profile(path["windows"])):
                continue
            if posix and ":" in text:
                # Styling can split a drive path before an interior /var/ etc.
                # A separate code token or link still starts its own argument.
                while drive is None or drive.end() <= boundary:
                    drive = next(drives, None)
                    if drive is None:
                        break
                if (drive and drive.start("windows") < boundary and path.end() <= drive.end()
                        and boundary not in self.token_starts and (boundary, boundary) not in self.uri_spans):
                    continue
            while reference is None or reference[1] <= boundary:
                reference = next(references, None)
                if reference is None:
                    return True
            match, end, _ = reference
            # The match can include an opening prose quote or bracket
            # immediately before an anchor. It is not part of the URI.
            origin = match.start() + int(bool(match["quoted"] or match["unc_quoted"]))
            if posix:
                # Only reconsider a plain word that could be a relative
                # directory. Already parsed URLs and fields keep their bounds.
                if (match["http"] or match["unc"] or text.startswith(("./", "../"), origin)
                        or (origin and text[origin - 1] == "=")
                        or not _prose_directory(text, origin, boundary)):
                    continue
                # Emphasis can start at the slash inside a relative filename.
                # A separate code token or link still starts its own path.
                if (boundary not in self.token_starts and (boundary, boundary) not in self.uri_spans
                        and PROSE_FILE.match(text, boundary, end)):
                    continue
                index = bisect_right(self.uri_spans, boundary, key=itemgetter(0)) - 1
                if index < 0 or not (self.uri_spans[index][0] < boundary < self.uri_spans[index][1]):
                    return True
                continue
            if (boundary < origin or _path_exceeds_reference(path, end)
                    or bisect_right(self.uri_spans, boundary, key=itemgetter(1))
                    > bisect_right(self.uri_spans, origin, key=itemgetter(1))):
                return True
        return False

    def clear(self) -> None:
        self.parts.clear()
        self.labels.clear()
        self.size = 0
        self.uri_spans.clear()
        self.token_starts.clear()
        self.inline_roots.clear()
        self.pending_url = None


class PageParser(HeadingParser):
    def __init__(self, *, scripting: bool = True) -> None:
        super().__init__(scripting=scripting)
        self.ids: set[str] = set()
        self.links: list[str] = []
        self.script_depth = 0
        self.stack: list[str] = []
        self.csp_policies: list[str] = []
        self.script_sources: list[str] = []
        self.is_alias = False
        self.api_identity: str | None = None
        self.page_route: str | None = None
        self.page_role: str | None = None
        self.page_identity: str | None = None
        self.symbol_identity: str | None = None
        self.package_alias_for: str | None = None
        self.member_symbols: dict[str, str] = {}
        self.toc_groups: set[str] = set()
        self.alias_targets: list[dict[str, str]] = []
        self.language: str | None = None
        self.canonical: str | None = None
        self.title: str = ""
        self.title_depth = 0
        self.has_shell = False
        self.idrefs: list[tuple[str, str]] = []
        self.root_prefixes: list[str] = []
        self.triggers: list[tuple[str, dict[str, str]]] = []
        self.has_local_path = False
        self.starts_element = False
        self.path_text = _PathText()
        self.visible_path_text: _PathText | None = None
        self.hidden_path_text: _PathText | None = None
        self.hidden_depth: int | None = None

    def finish_path_text(self, *, visible_boundary: bool = True) -> None:
        if not self.has_local_path:
            self.has_local_path = self.path_text.contains_local_path()
        self.path_text.clear()
        if self.hidden_path_text is not None:
            if not self.has_local_path:
                self.has_local_path = self.hidden_path_text.contains_local_path()
            self.hidden_path_text.clear()
        if visible_boundary and self.visible_path_text is not None:
            if not self.has_local_path:
                self.has_local_path = self.visible_path_text.contains_local_path()
            self.visible_path_text = None

    def handle_starttag(self, tag: str, attrs: list[tuple[str, str | None]]) -> None:
        super().handle_starttag(tag, attrs)
        lowered_tag = tag.lower()
        self.starts_element = lowered_tag not in VOID_ELEMENTS
        attribute_names = [name.lower() for name, _ in attrs]
        # HTMLParser has already decoded the values, including URL schemes.
        values = {name.lower(): value for name, value in attrs}
        starts_hidden = ("hidden" in values or lowered_tag in ("datalist", "template", "noembed", "noframes")
                         or lowered_tag == "noscript" and self.scripts_enabled)
        hidden = starts_hidden or self.hidden_depth is not None
        if starts_hidden and self.visible_path_text is None and not self.has_local_path:
            # Retain the source-text check because hidden content still ships,
            # but also check the contiguous text visible around hidden markup.
            self.visible_path_text = self.path_text.copy()
        if (starts_hidden and self.hidden_depth is None and lowered_tag not in VOID_ELEMENTS
                and not self.has_local_path):
            # Hidden text ships independently of the visible URI around
            # it. Neither that URI nor an outer label can exempt its paths.
            self.hidden_path_text = _PathText()
        hidden_input = lowered_tag == "input" and (values.get("type") or "").lower() == "hidden"
        if lowered_tag in PATH_TEXT_BREAKS and not hidden_input:
            self.finish_path_text(visible_boundary=not hidden)
        if not self.has_local_path:
            package_item = values.get("data-cjdoc-tree-item") == "package"
            self.has_local_path = any(
                value is not None and has_absolute_filesystem_path(
                    value, uri=name in URI_ATTRIBUTES or (package_item and name == "data-cjdoc-tree-key"),
                    uri_spans=None if name == "data-cjdoc-tree-key" else ())
                for name, value in attrs
            )
        if lowered_tag in {"iframe", "object", "embed"}:
            self.errors.append(f"forbidden element <{tag}>")
        seen_attributes: set[str] = set()
        for name in attribute_names:
            if name in seen_attributes:
                self.errors.append(f"duplicate attribute {name!r} on <{tag}>")
            seen_attributes.add(name)
        if lowered_tag in INLINE_REFERENCE_TAGS and not self.has_local_path:
            href = values.get("href") if lowered_tag == "a" else None
            self.path_text.open_label(href)
            if self.hidden_path_text is not None:
                self.hidden_path_text.open_label(href)
            if self.visible_path_text is not None and not hidden:
                self.visible_path_text.open_label(href)
        if lowered_tag == "html":
            self.language = values.get("lang")
        if lowered_tag == "link" and values.get("rel") == "canonical":
            if self.canonical is not None:
                self.errors.append("duplicate canonical link")
            self.canonical = values.get("href")
        if lowered_tag == "body":
            self.page_route = values.get("data-cjdoc-route")
            self.page_role = values.get("data-cjdoc-page")
            self.page_identity = values.get("data-cjdoc-page-id")
            self.symbol_identity = values.get("data-cjdoc-symbol-id")
            self.package_alias_for = values.get("data-cjdoc-package-alias-for")
            self.is_alias = self.page_route == "symbol-alias"
            self.api_identity = self.symbol_identity or self.page_identity
            self.has_shell = "data-cjdoc-page" in values
        if lowered_tag == "a" and "data-cjdoc-alias-target" in values:
            self.alias_targets.append(values)
        if lowered_tag == "a" and "data-cjdoc-api-link" in values:
            # A generated navigational link addresses the concrete file; the
            # projection script may shorten it only once the page is served.
            parsed = urlsplit(values.get("href") or "")
            if not parsed.scheme and parsed.path.endswith("/"):
                self.errors.append(
                    "projection-owned link must address a generated file, not a directory")
        if lowered_tag == "title":
            self.title_depth += 1
        if lowered_tag == "tr" and "data-cjdoc-member" in values:
            symbol = values.get("data-member-symbol-id")
            anchor = values.get("id")
            if symbol and anchor:
                self.member_symbols[anchor] = symbol
            elif self.package_alias_for or (self.page_identity or "").startswith("package:"):
                self.errors.append("package declaration row must publish its SymbolId and stable anchor")
        if lowered_tag == "style":
            self.errors.append("inline style element is forbidden")
        if lowered_tag not in VOID_ELEMENTS:
            self.stack.append(lowered_tag)
            if starts_hidden and self.hidden_depth is None:
                self.hidden_depth = len(self.stack)
        if lowered_tag == "script":
            self.script_depth += 1
            source = values.get("src")
            if not source:
                self.errors.append("inline script is forbidden")
            else:
                self.script_sources.append(source)
            if not self.csp_policies:
                self.errors.append("CSP must precede every script")
            if source and source.rsplit("/", 1)[-1] == "theme-bootstrap.js":
                if len(attribute_names) != 1 or set(attribute_names) != {"src"}:
                    self.errors.append("theme bootstrap script must have only src attribute")
            elif (
                len(attribute_names) != 2
                or set(attribute_names) != {"defer", "src"}
                or values.get("defer") is not None
            ):
                self.errors.append("script must have only defer and src attributes")
        if lowered_tag == "dialog":
            self.errors.append(
                "dialogs must be created on first request, not served statically")
        if lowered_tag == "template":
            self.errors.append(
                "hidden dialog templates are forbidden; build the dialog on first request")
        if "data-cjdoc-search-trigger" in values:
            self.triggers.append(("search", values))
        if "data-cjdoc-theme-toggle" in values:
            self.triggers.append(("settings", values))
        if "data-cjdoc-root-prefix" in values:
            self.root_prefixes.append(values["data-cjdoc-root-prefix"] or "")
        if values.get("data-cjdoc-toc-role") == "group" and values.get("id"):
            self.toc_groups.add(values["id"])
        if lowered_tag == "meta" and (values.get("http-equiv") or "").lower() == "content-security-policy":
            if self.stack != ["html", "head"]:
                self.errors.append("CSP meta must be a direct child of head")
            self.csp_policies.append(values.get("content") or "")
        for name, value in attrs:
            if value is None:
                continue
            lowered = name.lower()
            if lowered == "id":
                if value in self.ids:
                    self.errors.append(f"duplicate id {value!r}")
                self.ids.add(value)
            elif lowered in {"href", "src"}:
                self.links.append(value)
            elif lowered.startswith("on"):
                self.errors.append(f"forbidden event attribute {name!r}")
            elif lowered == "style":
                self.errors.append("inline style attribute is forbidden")
            elif lowered in IDREF_ATTRIBUTES:
                for token in value.split():
                    self.idrefs.append((lowered, token))

    def handle_endtag(self, tag: str) -> None:
        lowered = tag.lower()
        if lowered in PATH_TEXT_BREAKS:
            self.finish_path_text(visible_boundary=self.hidden_depth is None)
        if lowered in VOID_ELEMENTS:
            self.errors.append(f"void element </{tag}> must not have an end tag")
            return
        if not self.stack or self.stack[-1] != lowered:
            expected = self.stack[-1] if self.stack else "none"
            self.errors.append(f"mismatched end tag </{tag}> (expected {expected})")
            return
        if lowered in INLINE_REFERENCE_TAGS:
            self.path_text.close_label()
            if self.hidden_path_text is not None:
                self.hidden_path_text.close_label()
            if self.visible_path_text is not None and self.hidden_depth is None:
                self.visible_path_text.close_label()
        self.stack.pop()
        super().handle_endtag(lowered)
        self.starts_element = False
        if self.hidden_depth is not None and len(self.stack) < self.hidden_depth:
            if self.hidden_path_text is not None and not self.has_local_path:
                self.has_local_path = self.hidden_path_text.contains_local_path()
            self.hidden_path_text = None
            self.hidden_depth = None
        if lowered == "title" and self.title_depth:
            self.title_depth -= 1
        if lowered == "script" and self.script_depth:
            self.script_depth -= 1

    def check_markup_metadata_path(self, data: str) -> None:
        # These source nodes are not rendered or decoded, but still ship.
        if not self.has_local_path:
            self.has_local_path = has_absolute_filesystem_path(data)

    handle_comment = handle_decl = handle_pi = unknown_decl = check_markup_metadata_path

    def handle_data(self, data: str) -> None:
        if not hasattr(HTMLParser, "RCDATA_CONTENT_ELEMENTS") and self.cdata_elem in ("title", "textarea"):
            data = unescape(data)
        if not self.has_local_path and not self.script_depth:
            self.path_text.append(data, self.starts_element)
            if self.hidden_path_text is not None:
                self.hidden_path_text.append(data, self.starts_element)
            if self.visible_path_text is not None and self.hidden_depth is None:
                self.visible_path_text.append(data, self.starts_element)
        self.starts_element = False
        if self.script_depth and data.strip():
            self.errors.append("inline script content is forbidden")
        elif self.title_depth:
            self.title += data

    def close(self) -> None:
        super().close()
        self.finish_path_text()
        if self.stack:
            self.errors.append(f"unclosed element <{self.stack[-1]}>")


def resolve_local(root: Path, source: Path, value: str) -> tuple[Path | None, str]:
    parsed = urlsplit(value)
    if parsed.scheme:
        if parsed.scheme.lower() not in {"http", "https", "mailto"}:
            raise ValueError(f"unsafe URL scheme in {source.relative_to(root)}: {value}")
        return None, ""
    if parsed.netloc:
        raise ValueError(f"protocol-relative URL in {source.relative_to(root)}: {value}")
    raw_segments = parsed.path.split("/")
    decoded_path = unquote(parsed.path)
    decoded_segments = decoded_path.split("/")
    for index, segment in enumerate(decoded_segments):
        if segment in {".", ".."} and (
            index >= len(raw_segments) or raw_segments[index] != segment
        ):
            raise ValueError(
                f"percent-encoded dot segment in {source.relative_to(root)}: {value}"
            )
    if decoded_path.startswith("/"):
        raise ValueError(f"absolute local URL in {source.relative_to(root)}: {value}")
    target = (source.parent / decoded_path).resolve() if decoded_path else source.resolve()
    try:
        target.relative_to(root.resolve())
    except ValueError as error:
        raise ValueError(
            f"URL escapes output root in {source.relative_to(root)}: {value}"
        ) from error
    return target, unquote(parsed.fragment)


SIDEBAR_PACKAGE_FIELDS = {"id", "label", "href", "types"}
SIDEBAR_TYPE_FIELDS = {"label", "kind", "kindLabel", "href", "members"}
SIDEBAR_MEMBER_FIELDS = {"label", "kind", "kindLabel", "anchor"}
SIDEBAR_MEMBER_OPTIONAL_FIELDS = {"ownerId"}
UNSAFE_KEYS = {"__proto__", "constructor", "prototype"}


def byte_sorted(values: list[str]) -> bool:
    return values == sorted(values, key=lambda value: value.encode("utf-8"))


SEARCH_DIALOG_ID = "cjdoc-search-dialog"
SETTINGS_DIALOG_ID = "cjdoc-theme-popover"
# A served page must not carry either dialog: the controllers create one only
# when the reader first asks for it. The triggers stay in the shell, initially
# hidden, and gain aria-controls only after their dialog exists in the DOM.
LAZY_DIALOGS = {"search": SEARCH_DIALOG_ID, "settings": SETTINGS_DIALOG_ID}
LAZY_DIALOG_REFERENCES = {
    SEARCH_DIALOG_ID, SETTINGS_DIALOG_ID,
    "cjdoc-search-input", "cjdoc-search-filters", "cjdoc-search-results",
    "cjdoc-settings-title",
}


def validate_shell_contract(root: Path, pages: dict[Path, PageParser],
                            prefixes: dict[Path, str] | None = None) -> None:
    """Check the lazy dialog triggers, their root prefix, and ID references."""
    for page, parser in pages.items():
        if prefixes is None and not page.is_relative_to(root):
            continue
        name = page.relative_to(root).as_posix()
        if parser.is_alias:
            continue
        for attribute, target in parser.idrefs:
            if target in LAZY_DIALOG_REFERENCES:
                raise ValueError(
                    f"{name}: {attribute} must not reference {target} "
                    "before first creation")
            if target not in parser.ids:
                raise ValueError(f"{name}: dangling {attribute} reference {target}")
        if not parser.has_shell:
            if parser.triggers:
                raise ValueError(
                    f"{name}: lazy dialog triggers must only appear on a shell page")
            continue
        expected_prefix = (prefixes[page] if prefixes is not None else
                           "../" * len(page.relative_to(root).parent.parts))
        if len(set(parser.root_prefixes)) != 1:
            raise ValueError(
                f"{name}: shell controls must share one data-cjdoc-root-prefix")
        if parser.root_prefixes[0] != expected_prefix:
            raise ValueError(
                f"{name}: root prefix {parser.root_prefixes[0]!r} must address "
                f"the site root as {expected_prefix!r}")
        for kind, values in parser.triggers:
            dialog_id = LAZY_DIALOGS[kind]
            hook = "data-cjdoc-search-trigger" if kind == "search" else \
                "data-cjdoc-theme-toggle"
            if values.get("aria-haspopup") != "dialog":
                raise ValueError(f"{name}: {hook} must declare aria-haspopup=dialog")
            if values.get("aria-expanded") != "false":
                raise ValueError(f"{name}: {hook} must start with aria-expanded=false")
            if "hidden" not in values:
                raise ValueError(
                    f"{name}: {hook} must stay hidden until its controller runs")
            if "aria-controls" in values:
                raise ValueError(
                    f"{name}: {hook} must not reference {dialog_id} before creation")
        for kind in LAZY_DIALOGS:
            count = sum(1 for name_, _ in parser.triggers if name_ == kind)
            if count != 1:
                raise ValueError(
                    f"{name}: expected one {kind} trigger, found {count}")


def validate_sidebar_deprecations(root: Path, source: Path, pages: dict[Path, PageParser],
                                  records: object, visible_ids: set[str]) -> None:
    if not isinstance(records, dict) or not byte_sorted(list(records)) or UNSAFE_KEYS & records.keys():
        raise ValueError("sidebar-index.js deprecated table requires safe byte-sorted keys")
    for identity, action in records.items():
        if not identity.startswith("cjdoc:v2:") or identity not in visible_ids:
            raise ValueError("sidebar-index.js deprecated identity must be a visible canonical API")
        if action is None:
            continue
        if not isinstance(action, dict) or set(action) != {"label", "kind", "href"} or any(
            not isinstance(value, str) or not value for value in action.values()
        ) or CLASSIFICATION_CONTROL.search(action["label"]):
            raise ValueError("sidebar-index.js contains an invalid replacement action")
        href, kind = action["href"], action["kind"]
        if re.search(r'[\x00-\x20\x7f<>"\\]', href) or kind not in {"api", "exact", "compatible"}:
            raise ValueError("sidebar-index.js replacement URL or route kind is unsafe")
        parsed = urlsplit(href)
        target, fragment = resolve_local(root, source, href)
        if target is None:
            if kind == "api" or parsed.scheme not in {"http", "https"} or not parsed.hostname or \
                    parsed.username is not None or parsed.password is not None:
                raise ValueError("sidebar-index.js replacement URL is not an approved web destination")
            continue
        # Records are publication-root-relative, unlike ordinary per-page links.
        path = unquote(parsed.path.removeprefix("./"))
        if any(part in {"", ".", ".."} for part in path.split("/")) or ":" in path or "\\" in path:
            raise ValueError("sidebar-index.js replacement URL is not a safe site route")
        page = pages.get(target)
        if page is None or (fragment and fragment not in page.ids):
            raise ValueError("sidebar-index.js replacement destination does not exist")
        if kind == "api" and (parsed.query or fragment or page.is_alias or
                              page.api_identity not in visible_ids or page.api_identity == identity):
            raise ValueError("sidebar-index.js replacement must reach a different visible API body")


def validate_sidebar_index(root: Path, pages: dict[Path, PageParser], visible_ids: set[str]) -> None:
    source = root / "sidebar-index.js"
    text = source.read_text(encoding="utf-8")
    prefix, suffix = "globalThis.__CJDOC_SIDEBAR_INDEX__=", ";\n"
    if not text.startswith(prefix) or not text.endswith(suffix):
        raise ValueError("sidebar-index.js must contain only its generated assignment")
    sidebar = strict_loads(text[len(prefix):-len(suffix)], description="sidebar-index.js")
    required = {"version", "packages", "types", "members"}
    if not isinstance(sidebar, dict) or not required <= set(sidebar) <= required | {"deprecated"}:
        raise ValueError("sidebar-index.js must publish version, packages, types and members")
    if sidebar["version"] != 3:
        raise ValueError("sidebar-index.js must publish navigation version 3")
    if "deprecated" in sidebar:
        validate_sidebar_deprecations(root, source, pages, sidebar["deprecated"], visible_ids)
    packages, types, members = sidebar["packages"], sidebar["types"], sidebar["members"]
    if not isinstance(packages, list) or not isinstance(types, dict) or \
            not isinstance(members, dict):
        raise ValueError("sidebar-index.js has an invalid navigation shape")
    if not byte_sorted(list(types)) or not byte_sorted(list(members)):
        raise ValueError("sidebar-index.js keys must be sorted by byte order")
    for group in (types, members):
        if UNSAFE_KEYS & set(group):
            raise ValueError("sidebar-index.js must not publish prototype keys")
    for member in members.values():
        if not isinstance(member, dict) or not SIDEBAR_MEMBER_FIELDS <= set(member) or \
                not set(member) <= SIDEBAR_MEMBER_FIELDS | SIDEBAR_MEMBER_OPTIONAL_FIELDS or \
                any(not isinstance(member[key], str) or not member[key]
                    for key in SIDEBAR_MEMBER_FIELDS):
            raise ValueError("sidebar-index.js contains an invalid member")
        owner = member.get("ownerId")
        if owner is not None and (not isinstance(owner, str) or not owner or owner not in types):
            raise ValueError(
                "sidebar-index.js member owner must name a published type or be null")
    seen_packages: set[str] = set()
    for package in packages:
        if not isinstance(package, dict) or set(package) != SIDEBAR_PACKAGE_FIELDS:
            raise ValueError("sidebar-index.js contains an invalid package")
        for key in ("id", "label", "href"):
            if not isinstance(package[key], str) or not package[key]:
                raise ValueError("sidebar-index.js package fields must be non-empty strings")
        if package["id"] in seen_packages or package["id"] != package["href"]:
            raise ValueError("sidebar-index.js package identity must be unique and routable")
        seen_packages.add(package["id"])
        target, fragment = resolve_local(root, source, package["href"])
        if target not in pages or fragment:
            raise ValueError(f"broken sidebar-index.js package target: {package['href']}")
        if not isinstance(package["types"], list) or \
                len(package["types"]) != len(set(package["types"])):
            raise ValueError("sidebar-index.js package type list must be unique")
        for type_id in package["types"]:
            if not isinstance(type_id, str) or type_id not in types:
                raise ValueError("sidebar-index.js package references an unknown type")
    for identity, entry in types.items():
        if not isinstance(entry, dict) or set(entry) != SIDEBAR_TYPE_FIELDS:
            raise ValueError("sidebar-index.js contains an invalid type")
        for key in ("label", "kind", "kindLabel", "href"):
            if not isinstance(entry[key], str) or not entry[key]:
                raise ValueError("sidebar-index.js type fields must be non-empty strings")
        target, fragment = resolve_local(root, source, entry["href"])
        if target not in pages or fragment:
            raise ValueError(f"broken sidebar-index.js type target: {entry['href']}")
        if not isinstance(entry["members"], list) or \
                len(entry["members"]) != len(set(entry["members"])):
            raise ValueError("sidebar-index.js type member list must be unique")
        for member_id in entry["members"]:
            if not isinstance(member_id, str) or member_id not in members:
                raise ValueError("sidebar-index.js type references an unknown member")
            anchor = members[member_id]["anchor"]
            if anchor not in pages[target].ids:
                raise ValueError(
                    f"broken sidebar-index.js member anchor: {entry['href']}#{anchor}")
    known_members = {member_id for entry in types.values() for member_id in entry["members"]}
    if known_members != set(members):
        raise ValueError("sidebar-index.js member table must match its type listings")


def package_page_anchor(symbol_id: str) -> str:
    """The stable row anchor a canonical package page gives one declaration."""
    if not symbol_id:
        return "symbol-root"
    return "symbol-" + symbol_id.encode("utf-8").hex()


def validate_package_pages(root: Path, pages: dict[Path, PageParser],
                           dependency_scope: Callable[[Path], Path | None]) -> tuple[int, int]:
    """Bind every compatibility body to the canonical package in its own publication."""
    canonical: dict[tuple[Path | None, str | None, str], Path] = {}
    aliases: dict[tuple[Path | None, str | None, str], Path] = {}
    for page, parser in pages.items():
        identity = parser.page_identity
        if parser.package_alias_for is not None:
            if identity is not None or parser.symbol_identity is not None:
                raise ValueError(
                    f"{page.relative_to(root)}: package compatibility body must not "
                    "carry generated page or symbol identity")
            if parser.page_route != "package-alias":
                raise ValueError(
                    f"{page.relative_to(root)}: package compatibility body must use the package-alias route")
            if not parser.package_alias_for.startswith("package:"):
                raise ValueError(f"{page.relative_to(root)}: package compatibility identity is invalid")
            key = (dependency_scope(page), parser.language, parser.package_alias_for)
            if key in aliases:
                raise ValueError(
                    f"{page.relative_to(root)}: duplicate package compatibility body for "
                    f"{parser.package_alias_for}")
            aliases[key] = page
        elif parser.page_route == "package-alias":
            raise ValueError(f"{page.relative_to(root)}: package compatibility identity is missing")
        elif identity is not None and identity.startswith("package:"):
            if parser.page_route != "api":
                raise ValueError(
                    f"{page.relative_to(root)}: canonical package page must use the api route")
            key = (dependency_scope(page), parser.language, identity)
            if key in canonical:
                raise ValueError(
                    f"{page.relative_to(root)}: duplicate canonical package identity {identity}")
            canonical[key] = page
    for key, page in canonical.items():
        parser = pages[page]
        name = page.relative_to(root).as_posix()
        if key not in aliases:
            raise ValueError(f"{name}: canonical package page has no compatibility body")
        if not parser.canonical:
            raise ValueError(f"{name}: canonical package page must publish its canonical address")
        canonical_url = urlsplit(parser.canonical)
        if not canonical_url.path.endswith("/") or canonical_url.query or canonical_url.fragment:
            raise ValueError(
                f"{name}: canonical package address must be the readable directory, not {parser.canonical!r}")
        target, fragment = resolve_local(root, page, parser.canonical)
        if target is None or fragment or (target / "index.html").resolve() != page.resolve():
            raise ValueError(f"{name}: canonical package address does not name this body")
        for anchor, symbol in parser.member_symbols.items():
            if anchor != package_page_anchor(symbol):
                raise ValueError(
                    f"{name}: declaration row {anchor} does not belong to {symbol}")
    for key, page in aliases.items():
        parser = pages[page]
        name = page.relative_to(root).as_posix()
        primary = canonical.get(key)
        if primary is None:
            raise ValueError(f"{name}: package compatibility body has no canonical page for {key[2]}")
        canonical_parser = pages[primary]
        targets = parser.alias_targets
        if len(targets) != 1:
            raise ValueError(
                f"{name}: package compatibility body needs exactly one alias target, found {len(targets)}")
        href = targets[0].get("href") or ""
        target_url = urlsplit(href)
        if target_url.path.endswith("/") or target_url.query or target_url.fragment or \
                target_url.path.rsplit("/", 1)[-1] != "index.html":
            raise ValueError(
                f"{name}: package alias target must name the canonical package file, not {href!r}")
        target, fragment = resolve_local(root, page, href)
        if target is None or fragment or target.resolve() != primary.resolve():
            raise ValueError(f"{name}: package alias target does not name its canonical body")
        if not parser.canonical:
            raise ValueError(f"{name}: package compatibility body must publish its canonical address")
        canonical_url = urlsplit(parser.canonical)
        if not canonical_url.path.endswith("/") or canonical_url.query or canonical_url.fragment:
            raise ValueError(
                f"{name}: canonical address must be the readable package directory")
        directory, fragment = resolve_local(root, page, parser.canonical)
        if directory is None or fragment or (directory / "index.html").resolve() != primary.resolve():
            raise ValueError(f"{name}: canonical address does not name the canonical package body")
        if parser.title != canonical_parser.title:
            raise ValueError(f"{name}: package compatibility body must keep the canonical title")
        if parser.member_symbols != canonical_parser.member_symbols:
            raise ValueError(
                f"{name}: package compatibility body must render every canonical declaration")
        if parser.toc_groups != canonical_parser.toc_groups:
            raise ValueError(
                f"{name}: package compatibility body must keep the canonical section anchors")
    return len(canonical), len(aliases)


def validate_llms(root: Path, manifest: dict) -> None:
    """Bind the selected Markdown directory to the actual document-root inventory."""
    path = root / "llms.txt"
    if path.is_symlink() or not path.is_file() or path.stat().st_size > 256 * 1024:
        raise ValueError("missing, unsafe or oversized llms.txt")
    text = path.read_bytes().decode("utf-8")
    if not re.match(r"# [^\r\n]+\n\n", text) or not text.endswith("\n") or "\r" in text:
        raise ValueError("invalid llms.txt heading or line endings")
    required = {"index.html", "navigation-index.json", "symbol-index.json",
                "search-index.json", "agent/manifest.json"}
    if manifest["fullReference"] is not None:
        required.update(("llms-full.txt", "agent-full-index.json"))
    expected = {name: "start" for name in required}
    for row in manifest["representations"]:
        if row["kind"] in ("concept", "package"):
            expected[row["html"]] = row["kind"]
    notices = {
        "- Additional conceptual pages are listed in navigation-index.json and its continuation parts.": "concept",
        "- Additional packages are listed in navigation-index.json.": "package",
    }
    sections = {"## Start here": "start", "## Concepts and guides": "concept", "## API packages": "package"}
    group = None
    truncated = set()
    for line in text.split("\n"):
        if line in sections:
            group = sections[line]
        elif line in notices:
            truncated.add(notices[line])
        elif line.startswith("- "):
            link = re.fullmatch(r"- \[(?:\\.|[^\\\[\]])+\]\((?:<([^<>]+)>|([^()\s<>]+))\)", line)
            if not link:
                raise ValueError("malformed llms.txt link")
            href = link[1] or link[2]
            name = unquote(href, errors="strict")
            if (group is None or expected.pop(name, None) != group or
                    re.search(r"%(?!26|3C|3E|5C)|[\\?#:&\x00-\x1f\x7f]", href) or
                    any(part in ("", ".", "..") for part in name.split("/"))):
                raise ValueError(f"unexpected, unsafe or repeated llms.txt link: {href!r}")
            target = root / name
            if target.is_symlink() or not target.is_file() or not target.resolve().is_relative_to(root):
                raise ValueError(f"broken llms.txt link: {href!r}")
    if set(expected.values()) != truncated:
        raise ValueError("llms.txt is missing required links or has an incorrect continuation")


def _sitemap_pages(root: Path) -> Iterator[tuple[Path, PageParser]]:
    for path in root.rglob("*.html"):
        parser = PageParser()
        parser.parse_page(path.read_text(encoding="utf-8"))
        yield path, parser


def validate_sitemap(root: Path, base_url: str | None = None,
                     pages: Iterator[tuple[Path, PageParser]] | None = None) -> None:
    """Compare loc values with actual pages, including overloads absent from navigation."""
    path = root / "sitemap.xml"
    if base_url is None and not path.exists() and not path.is_symlink():
        return
    if path.is_symlink() or not path.is_file() or path.stat().st_size > 50 * 1024 * 1024:
        raise ValueError("missing, unsafe or oversized sitemap.xml")
    content = path.read_bytes().decode("utf-8")
    if "<!DOCTYPE" in content:
        raise ValueError("unexpected sitemap.xml document type")
    try:
        tree = ElementTree.fromstring(content)
    except ElementTree.ParseError as error:
        raise ValueError(f"malformed sitemap.xml: {error}") from error
    ns = "{http://www.sitemaps.org/schemas/sitemap/0.9}"
    if tree.tag != ns + "urlset" or tree.attrib or not 1 <= len(tree) <= 50000:
        raise ValueError("invalid sitemap.xml urlset")
    locations = []
    for row in tree:
        if (row.tag != ns + "url" or row.attrib or len(row) != 1 or row[0].tag != ns + "loc" or
                row[0].attrib or len(row[0]) or not row[0].text or len(row[0].text) >= 2048 or
                any((value or "").strip() for value in (tree.text, row.text, row.tail, row[0].tail))):
            raise ValueError("invalid sitemap.xml url or loc")
        locations.append(row[0].text)
    routes = set()
    if pages is None:
        pages = _sitemap_pages(root)
    for file, page in pages:
        if page.is_alias or page.package_alias_for is not None:
            continue
        if file.is_symlink() or not file.is_file() or not file.resolve().is_relative_to(root):
            raise ValueError("unsafe sitemap.xml target")
        if page.api_identity:
            target, fragment = resolve_local(root, file, page.canonical or "")
            if (not target or fragment or not page.canonical or not page.canonical.endswith("/") or
                    not (target / "index.html").is_file()):
                raise ValueError(f"invalid sitemap.xml canonical page: {file.relative_to(root)}")
            routes.add(quote(target.relative_to(root).as_posix()) + "/")
        else:
            routes.add(quote(file.relative_to(root).as_posix()))
    if not routes:
        raise ValueError("sitemap.xml has no published pages")
    prefix = (base_url.removesuffix("/") + "/" if base_url is not None
              else locations[0].removesuffix(min(routes)))
    parsed = urlsplit(prefix)
    host = parsed.hostname or ""
    if (not re.fullmatch(r"https?://[a-zA-Z0-9.-]+(?::[0-9]{1,5})?/[a-zA-Z0-9._~!$&()*+,;=/%-]*", prefix)
            or not prefix.endswith("/") or len(host) > 253 or parsed.port == 0 or
            any(not part or len(part) > 63 or part.startswith("-") or part.endswith("-")
                for part in host.split(".")) or
            any(part in ("", ".", "..") for part in parsed.path.split("/")[1:-1]) or
            re.search(r"%(?![89A-Fa-f][0-9A-Fa-f])", parsed.path)):
        raise ValueError("unsafe sitemap.xml base URL")
    unquote(parsed.path, errors="strict")
    if locations != [prefix + route for route in sorted(routes)]:
        raise ValueError("sitemap.xml must list each canonical page exactly once in URL order")


def main() -> int:
    arguments = argparse.ArgumentParser(description=__doc__)
    arguments.add_argument("site_dir", type=Path)
    arguments.add_argument("--publication-root", type=Path)
    arguments.add_argument("--site-base-url", help="require sitemap.xml at this public HTML root")
    args = arguments.parse_args()
    root = args.site_dir.resolve()
    publication_root = args.publication_root.resolve() if args.publication_root else root
    if not root.is_relative_to(publication_root) or not publication_root.is_dir():
        raise ValueError("language site must be inside its publication root")
    index = root / "index.html"
    if not index.is_file():
        raise ValueError("site must contain index.html")

    # Independent dependency docs keep their own resource root and language.
    dependency_roots = {path.parent.parent for pattern in ("dependencies/*", "*/dependencies/*")
                        for path in publication_root.glob(pattern + "/agent/manifest.json")
                        if (path.parent.parent / "index.html").is_file()}
    scoped_dependencies = {mount.relative_to(publication_root).parts: mount for mount in dependency_roots}

    def dependency_scope(path: Path) -> Path | None:
        parts = path.relative_to(publication_root).parts
        return scoped_dependencies.get(parts[:2]) or scoped_dependencies.get(parts[:3])

    pages: dict[Path, PageParser] = {}
    prefixes: dict[Path, str] = {}
    languages: set[str] = set()
    for page in sorted(publication_root.rglob("*.html")):
        page_text = page.read_text(encoding="utf-8")
        parser = PageParser()
        fallback = parser.parse_page(page_text)
        if parser.has_local_path or (fallback is not None and fallback.has_local_path):
            raise ValueError(f"absolute filesystem path leaked into {page.relative_to(publication_root)}")
        if parser.errors:
            raise ValueError(f"{page.relative_to(publication_root)}: {'; '.join(parser.errors)}")
        if parser.csp_policies != [EXPECTED_CSP]:
            raise ValueError(
                f"{page.relative_to(publication_root)}: expected one exact CSP meta policy"
            )
        relative = page.relative_to(publication_root)
        prefix = "../" * len(relative.parent.parts)
        dependency = dependency_scope(page)
        if dependency is not None:
            prefix = "../" * len(page.relative_to(dependency).parent.parts)
        elif root != publication_root:
            if not parser.language or len(parser.language) > 64 or not re.fullmatch(
                    r"(?:[a-z]{2,8}|[ix](?=-))(?:-[a-zA-Z0-9]{1,8})*", parser.language):
                raise ValueError(f"{relative}: missing or invalid publication language")
            languages.add(parser.language)
            if len(languages) > 2:
                raise ValueError("too many publication languages")
            if relative.parts[0] == parser.language:
                prefix = "../" * (len(relative.parent.parts) - 1)
            else:
                if not parser.api_identity or relative.name != "index.html":
                    raise ValueError(f"{relative}: only generated API bodies may be mounted without a language")
                prefix += parser.language + "/"
        expected_scripts = [
            prefix + "theme-bootstrap.js",
            prefix + "search-index.js",
            prefix + "sidebar-index.js",
            prefix + "search.js",
        ]
        if parser.is_alias:
            expected_scripts = [prefix + "symbol-alias.js"]
        elif parser.package_alias_for is not None:
            # The compatibility body is the full published package page, so it
            # loads the standard asset list plus the shared alias redirect.
            expected_scripts = [
                prefix + "theme-bootstrap.js",
                prefix + "symbol-alias.js",
                prefix + "search-index.js",
                prefix + "sidebar-index.js",
                prefix + "search.js",
            ]
        if parser.script_sources != expected_scripts:
            raise ValueError(
                f"{relative}: expected exact canonical script references"
            )
        pages[page.resolve()] = parser
        prefixes[page.resolve()] = prefix

    if not pages:
        raise ValueError("site must contain at least one HTML page")
    package_pages, package_aliases = validate_package_pages(publication_root, pages, dependency_scope)
    for page, parser in list(pages.items()):
        for link in parser.links:
            target, fragment = resolve_local(publication_root, page, link)
            if target is None:
                continue
            if target.is_dir() and link == parser.canonical and urlsplit(link).path.endswith("/"):
                target = target / "index.html"
                destination = pages.get(target)
                if (destination is None or not destination.api_identity or
                        destination.language != parser.language or
                        (parser.api_identity and destination.api_identity != parser.api_identity)):
                    raise ValueError(f"invalid canonical API destination in {page.relative_to(publication_root)}: {link}")
            if not target.is_file():
                raise ValueError(f"broken local link in {page.relative_to(publication_root)}: {link}")
            if fragment:
                target_parser = pages.get(target.resolve())
                if target_parser is None and target.suffix == ".html":
                    raise ValueError(f"linked HTML not in publication: {target.relative_to(publication_root)}")
                if target_parser is None or fragment not in target_parser.ids:
                    raise ValueError(f"broken local anchor in {page.relative_to(publication_root)}: {link}")

    search_text = (root / "search-index.json").read_text(encoding="utf-8")
    search = strict_loads(search_text, description="HTML search index")
    script_roots = {root, *dependency_roots}
    if root != publication_root:
        for lang in languages:
            scope = publication_root / lang
            if not (scope / "index.html").is_file():
                raise ValueError(f"missing language home for {lang}")
            script_roots.add(scope)
    for scope in sorted(script_roots):
        script_paths = {
            path.relative_to(scope).as_posix() for path in scope.rglob("*.js")
            if dependency_scope(path) in {None, scope}
        }
        if script_paths != {"search.js", "search-index.js", "sidebar-index.js",
                            "theme-bootstrap.js", "symbol-alias.js"}:
            raise ValueError(f"{scope.relative_to(publication_root)} must contain only the canonical script set")
        scope_index = search if scope == root else strict_loads(
            (scope / "search-index.json").read_bytes(), description="scoped HTML search index")
        field_dictionary = scope_index.get("commentFields")
        if not isinstance(field_dictionary, list):
            raise ValueError("search index commentFields must be an array")
        bundle = CANONICAL_SEARCH_WITH_COMMENT_FIELDS_JS_SHA256 if field_dictionary else CANONICAL_SEARCH_JS_SHA256
        for name, digest in (("theme-bootstrap.js", CANONICAL_THEME_BOOTSTRAP_JS_SHA256),
                             ("search.js", bundle),
                             ("symbol-alias.js", CANONICAL_SYMBOL_ALIAS_JS_SHA256)):
            content = (scope / name).read_bytes()
            if hashlib.sha256(content).hexdigest() != digest:
                raise ValueError(f"{name} differs from the canonical renderer script")
            text = content.decode("utf-8")
            for sink in ("innerHTML", "outerHTML", "insertAdjacentHTML", "document.write", "eval("):
                if sink in text:
                    raise ValueError(f"unsafe {name} sink: {sink}")

    search_script = (root / "search-index.js").read_text(encoding="utf-8")
    prefix = "globalThis.__CJDOC_SEARCH_INDEX__ = "
    suffix = ";\n"
    signature_marker = ";\nglobalThis.__CJDOC_SEARCH_SIGNATURES__ = "
    if not search_script.startswith(prefix):
        raise ValueError("search-index.js must start with the generated search assignment")
    marker_index = search_script.find(signature_marker, len(prefix))
    if marker_index < 0:
        raise ValueError("search-index.js must include the generated signature assignment")
    if not search_script.endswith(suffix):
        raise ValueError("search-index.js signature assignment must end with a newline")
    embedded_search = search_script[len(prefix) : marker_index]
    signature_text = search_script[marker_index + len(signature_marker) : -len(suffix)]
    signatures = strict_loads(signature_text, description="embedded search signatures")
    if not isinstance(signatures, dict) or any(
        not isinstance(key, str) or not isinstance(value, str)
        for key, value in signatures.items()
    ):
        raise ValueError("embedded search signatures must be a string map")
    if (
        embedded_search != search_text.strip()
        or strict_loads(embedded_search, description="embedded HTML search index") != search
    ):
        raise ValueError("search-index.js payload differs from search-index.json")
    if search.get("schemaVersion") != "cjdoc.search-index/12":
        raise ValueError("unexpected search index schemaVersion")
    if set(search) != {"schemaVersion", "profile", "contract", "projectionId",
                       "scope", "coverage", "modules", "tags", "commentFields", "entries"}:
        raise ValueError("invalid search index fields")
    if not isinstance(search["contract"], dict) or search["contract"].get("version") != "cjdoc.search-contract/3":
        raise ValueError("search index must publish its executable contract")
    entries = search.get("entries")
    if not isinstance(entries, list):
        raise ValueError("search index entries must be an array")
    if any(not isinstance(entry, dict) for entry in entries):
        raise ValueError("search index entries must be objects")
    ids = [entry.get("id") for entry in entries]
    if len(ids) != len(set(ids)):
        raise ValueError("search index IDs must be unique")
    modules = search.get("modules")
    if not isinstance(modules, list):
        raise ValueError("search index modules must be an array")
    module_fields = {"moduleId", "moduleName", "documentSet", "dependency", "dependencyInstanceState"}
    module_ids = set()
    for module in modules:
        if not isinstance(module, dict) or set(module) != module_fields:
            raise ValueError("invalid search module fields")
        if not isinstance(module["moduleId"], str) or not module["moduleId"] or module["moduleId"] in module_ids:
            raise ValueError("search module identities must be non-empty and unique")
        module_ids.add(module["moduleId"])
        if module["moduleName"] is not None and not isinstance(module["moduleName"], str):
            raise ValueError("search module name must be a string or null")
        if any(module[key] is not None and not isinstance(module[key], dict)
               for key in ("documentSet", "dependency")):
            raise ValueError("search module evidence must be an object or null")
        if module["dependencyInstanceState"] not in {
                "recorded", "not_applicable", "unrecorded", "ambiguous"}:
            raise ValueError("invalid search module dependency instance state")
    tags = search.get("tags")
    if not isinstance(tags, list):
        raise ValueError("search index tags must be an array")
    tag_titles: dict[tuple[int, str], str] = {}
    previous_tag: tuple[int, bytes] | None = None
    for tag in tags:
        if not isinstance(tag, dict) or set(tag) != {"scope", "id", "title"}:
            raise ValueError("invalid search tag dictionary entry")
        scope, identifier, title = tag["scope"], tag["id"], tag["title"]
        if type(scope) is not int or not 0 <= scope < len(modules):
            raise ValueError("search tag scope is outside its module table")
        if not isinstance(identifier, str) or not TAG_ID.fullmatch(identifier) or \
                not valid_classification_title(title):
            raise ValueError("search tag identity or title is invalid")
        sort_key = (scope, identifier.encode("utf-8"))
        if previous_tag is not None and sort_key <= previous_tag:
            raise ValueError("search tag dictionary must be unique and sorted by module and ID")
        previous_tag = sort_key
        tag_titles[(scope, identifier)] = title
    coverage = search.get("coverage")
    if not isinstance(coverage, dict) or coverage.get("projectionId") != search.get("projectionId"):
        raise ValueError("search index coverage must describe its own projection")
    if coverage.get("bodyComplete") != (coverage.get("truncatedEntries") == 0):
        raise ValueError("search index coverage must agree with its truncation count")
    required = {"id", "canonicalId", "snapshotId", "scope", "concept", "genericArity",
                "ownerId", "name", "qualifiedName", "kind", "packageName", "ownerName",
                "ownerQualifiedName", "symbolKey", "parameterTypes", "returnType",
                "returnCanonical", "summary", "summaryDisplay", "body", "bodyTruncated",
                "href", "exposures", "sections", "externalDocs", "bindings", "classification",
                "commentFields"}
    for entry in entries:
        if set(entry) != required:
            raise ValueError(f"invalid search entry fields for {entry.get('id')}")
        if not isinstance(entry["bodyTruncated"], bool) or not isinstance(entry["concept"], bool):
            raise ValueError(f"search entry flags must be booleans: {entry.get('id')}")
        if type(entry["scope"]) is not int:
            raise ValueError(f"search entry scope must be a module index: {entry.get('id')}")
        classification = entry["classification"]
        if not isinstance(classification, dict) or set(classification) != {"group", "tags"} or \
                not isinstance(classification["tags"], list):
            raise ValueError("search entry classification has an invalid shape")
        group = classification["group"]
        if group is not None:
            if not isinstance(group, dict) or set(group) != {
                    "id", "packageName", "ownerId", "title", "order"} or \
                    not isinstance(group["id"], str) or not TAG_ID.fullmatch(group["id"]) or \
                    not isinstance(group["packageName"], str) or not group["packageName"] or \
                    (group["ownerId"] is not None and
                     (not isinstance(group["ownerId"], str) or not group["ownerId"])) or \
                    not valid_classification_title(group["title"]) or \
                    (group["order"] is not None and
                     (type(group["order"]) is not int or not 0 <= group["order"] <= 999999)):
                raise ValueError("search entry group classification is invalid")
        classification_ids: list[str] = []
        for tag in classification["tags"]:
            if not isinstance(tag, dict) or set(tag) != {"id", "title"} or \
                    not isinstance(tag["id"], str) or not TAG_ID.fullmatch(tag["id"]) or \
                    not valid_classification_title(tag["title"]):
                raise ValueError("search entry tag classification is invalid")
            classification_ids.append(tag["id"])
            if not entry["concept"] and tag_titles.get((entry["scope"], tag["id"])) != tag["title"]:
                raise ValueError("search entry tag does not match its scoped dictionary")
        if classification_ids != sorted(set(classification_ids), key=lambda item: item.encode("utf-8")):
            raise ValueError("search entry tags must be unique and sorted by ID")
        if entry["concept"] and classification != {"group": None, "tags": []}:
            raise ValueError("concept search entries must have empty classification")
        if entry["concept"]:
            if entry["scope"] != -1 or any(entry[key] is not None for key in
                    ("packageName", "qualifiedName", "ownerId", "ownerName", "ownerQualifiedName", "symbolKey")):
                raise ValueError("concept search entries must not invent declaration scope")
        elif not 0 <= entry["scope"] < len(modules):
            raise ValueError(f"search entry scope is outside its module table: {entry.get('id')}")
        if entry["snapshotId"] != search["scope"].get("snapshotId"):
            raise ValueError("search entry belongs to another snapshot")
        if type(entry["genericArity"]) is not int or entry["genericArity"] < 0:
            raise ValueError("search entry genericArity must be a non-negative integer")
        for field in ("packageName", "qualifiedName", "ownerId", "ownerName",
                      "ownerQualifiedName", "symbolKey", "returnType", "returnCanonical"):
            if entry[field] is not None and not isinstance(entry[field], str):
                raise ValueError(f"search entry {field} must be a string or null")
        if not isinstance(entry["parameterTypes"], list) or any(
            not isinstance(value, str) for value in entry["parameterTypes"]
        ):
            raise ValueError("search entry parameterTypes must be an array of strings")
        target, fragment = resolve_local(root, root / "search-index.json", entry["href"])
        target_parser = pages.get(target.resolve()) if target is not None else None
        if target_parser is None or (fragment and fragment not in target_parser.ids):
            raise ValueError(f"broken search target: {entry['href']}")
        if not entry["concept"] and target_parser.api_identity != entry["id"]:
            raise ValueError(f"search target is not the declaration body: {entry['href']}")
    if coverage.get("truncatedEntries") != sum(entry["bodyTruncated"] for entry in entries):
        raise ValueError("search coverage must count the actual truncated entries")

    api_canonical_ids = {
        entry["canonicalId"] for entry in entries
        if not entry["concept"]
    }
    # An exposure is an alias of its canonical entry, not a second entry, so its
    # signature key comes from the nested exposure rows.
    exposure_ids = {
        exposure["id"] for entry in entries for exposure in entry["exposures"]
    }
    expected_signature_ids = api_canonical_ids | exposure_ids
    if set(signatures) != expected_signature_ids:
        raise ValueError("search signatures must match canonical API and exposure entry IDs")
    validate_shell_contract(publication_root, pages, prefixes)
    validate_sidebar_index(root, pages, api_canonical_ids)
    for scope in script_roots:
        manifest = strict_loads((scope / "agent/manifest.json").read_bytes(), description="machine manifest")
        validate_llms(scope, manifest)
    validate_sitemap(publication_root, args.site_base_url,
                     ((path, page) for path, page in pages.items() if dependency_scope(path) is None))
    print(f"validated {len(pages)} HTML pages and {len(entries)} search entries "
          f"({package_pages} package pages, {package_aliases} compatibility aliases)")
    return 0


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except (OSError, ValueError) as error:
        print(f"HTML site validation failed: {error}", file=sys.stderr)
        raise SystemExit(1)
