#!/usr/bin/env python3
"""Accept canonical API route stability and page heading tiers from real CLI output.

Generate real sites before extensions, with existing extensions, and after
adding an earlier block and another member. The check proves:

* every base page path still exists in the extended site with the same
  canonical address (listings legitimately gain the new extension entries);
* the type page and its members keep `<package>/Counter/...` directories;
* ordinary extension blocks own `<type>/extensions/` (and `extensions/2/`);
* types near the path limit retain their addresses and still publish extensions;
* an overload in a sibling package keeps the existing signature URL when a
  second package adds a different signature to the same resolved target;
* adding an earlier overload does not reassign existing signature URLs;
* a fitting extension signature stays readable, even when a new sibling needs
  a shorter address, and a fitting choice page stays in place;
* an opaque `~<hex>` segment appears only for a genuine portable collision;
* every generated page has one h1, never skips levels, and keeps member outlines independent.

Nothing inside the repository is written: both projects, their build trees and
the generated sites live under a new --workdir.
"""

from __future__ import annotations

import argparse
from hashlib import sha256
import json
import os
import re
import subprocess
import sys
from pathlib import Path
from urllib.parse import urljoin

if __package__:
    from .validate_html_site import HeadingParser
else:
    from validate_html_site import HeadingParser

ROUTES = "route_check"
NESTED_EXTENSION_TYPE = "Medium" + "T" * 54
COMPACT_EXTENSION_TYPE = "Large" + "T" * 86
EARLIER_COMPACT_TYPE = "Large" + "T" * 81 + "First"
FITTING_SIGNATURE_TYPE = "F" + "i" * (116 - len(f"{ROUTES}/Counter/encode/signature-/index.html") - 1)
OVERSIZE_SIGNATURE_TYPE = f"Array<{FITTING_SIGNATURE_TYPE}>"
# route_check/<name>/index.html fits exactly for Bounded, but not for Oversize.
LONG_OVERLOADS = (("Bounded" + "X" * 86, "Bounded", True),
                  ("Oversize" + "X" * 109, "Oversize", False))
BASE_SOURCE = """package route_check

/**
 * A counter.
 *
 * ## Counter details
 *
 * The type owns this section, not its methods.
 */
public class Counter {
    /** Current value. */
    public var value: Int64 = 0

    /** Create a counter. */
    public init(value: Int64) {
        this.value = value
    }

    /**
     * Read the value.
     *
     * ## Member details
     *
     * Read without modifying the counter.
     *
     * ### Member usage
     *
     * Read after initialization.
     *
     * ## Member notes
     *
     * A peer of Member details.
     */
    public func get(): Int64 {
        value
    }

    /**
     * Set a numeric value.
     * @param next new value
     */
    public func set(next: Int64): Unit {
        value = next
    }

    /**
     * Set a textual value.
     * @param text new text
     */
    public func set(text: String): Unit {
        value = Int64(text.size)
    }
}

/** Distinct spellings that only differ by case. */
public class Sketch {}

/** Second portable-collision spelling. */
public class sketch {}

/**
 * A documented standalone function.
 *
 * ## Details
 *
 * Primary details.
 *
 * ### Usage
 *
 * A subsection of Details.
 *
 * ## Notes
 *
 * A peer of Details, not a subsection.
 *
 * @return the input
 * @see route_check.greet(Int64)
 */
public func greet(value: Int64): Int64 {
    value
}

/** Greet an Int64. */
public func greet(value: Int64, loud!: Bool): Int64 {
    value
}
"""

EXTENSION_PREFIX = """
extend Counter {
    public func increment(): Unit { value += 1 }
    /** Calibrate from text. */
    public func calibrate(value: String): String { value }
    /** Combine two integer values. */
    public func combine(left: Int64, right: Int64): Unit {}
    /** Classify the lowercase type. */
    public func classify(value: sketch): Unit {}
    /** Extensions with a value. */
    public func extensions(detail: Int64): Int64 { detail }
    /** A longer encoding overload. */
    public func encode(value: %s): Unit {}
}
""" % OVERSIZE_SIGNATURE_TYPE
EXISTING_EXTENSIONS = """

/** Existing extension block. */
extend Counter {
    /** Subtract one. */
    public func decrement(): Unit {
        value -= 1
    }

    /** Calibrate from a number. */
    public func calibrate(value: Int64): Int64 { value }
    /** Combine one distinct type. */
    public func combine(value: Int64_Int64): Unit {}
    /** Classify the uppercase type. */
    public func classify(value: Sketch): Unit {}
    /** Extensions with no values. */
    public func extensions(): Int64 { 1 }
    /** A fitting encoding signature. */
    public func encode(value: %s): Unit {}
}
""" % FITTING_SIGNATURE_TYPE

BASE_SOURCE += "\npublic class Occupied { public func extensions(): Int64 { 0 } }\n"
BASE_SOURCE += "\npublic class Neighbor {}\n"
BASE_SOURCE += "\npublic class Int64_Int64 {}\n"
BASE_SOURCE += "\npublic class Entry<T> {}\n"
BASE_SOURCE += f"\npublic class {FITTING_SIGNATURE_TYPE} {{}}\n"
BASE_SOURCE += """
public class HeadingOwner {
    /** Save an integer.
     * @param value an integer
     */
    public func aaa(value: Int64): Unit {}

    /** Read the summary.
     *
     * ## Sibling details
     *
     * [Safe heading link](https://example.test/heading)
     * [Unsafe heading link](javascript:alert%281%29)
     *
     * ### Sibling usage
     *
     * ## Sibling notes
     */
    public func bbb(): Unit {}

    /** Read the integer overload.
     *
     * ## Numeric overload details
     *
     * @param value an integer
     */
    public func read(value: Int64): Unit {}

    /** Read the text overload.
     *
     * ## Text overload details
     */
    public func read(value: String): Unit {}

    /** Read the last member.
     *
     * ## After the overloads
     */
    public func zzz(): Unit {}
}
"""
COLLIDING_EXTENSION = "\nextend Occupied {{ public func keep(): Int64 {{ 1 }}{extra} }}\n"
SHARED_OVERLOAD_PREFIX = "commonVeryLongOverloadPrefix" + "X" * 70
PRIOR_OVERLOAD = (SHARED_OVERLOAD_PREFIX + "Old", "Existing extension", False)
SHARED_ENDS = "overlap" + "L" * 56, "R" * 53 + "end"
PRIOR_MIDDLE = (f"{SHARED_ENDS[0]}Before{SHARED_ENDS[1]}", "Established middle", False)


def overload_source(name: str, label: str) -> str:
    return (f"\n/** {label} numeric overload. */\n"
            f"public func {name}(value: Int64): Int64 {{ value }}\n"
            f"/** {label} text overload. */\n"
            f"public func {name}(value: String): String {{ value }}\n")


def overload_extension(name: str, label: str, target: str = "Counter") -> str:
    return f"\nextend {target} {{\n" + overload_source(name, label) + "}\n"


EXISTING_OVERLOAD_EXTENSION = (overload_extension(*PRIOR_OVERLOAD[:2])
                               + overload_extension(*PRIOR_MIDDLE[:2]))
EARLIER_OVERLOAD_EXTENSIONS = (
    overload_extension(SHARED_OVERLOAD_PREFIX + "New", "New extension")
    + overload_extension(PRIOR_OVERLOAD[0], "Unrelated extension", target="Neighbor")
    + overload_extension(f"{SHARED_ENDS[0]}After{SHARED_ENDS[1]}", "Different middle")
)
for name in (NESTED_EXTENSION_TYPE, COMPACT_EXTENSION_TYPE, EARLIER_COMPACT_TYPE):
    BASE_SOURCE += f"\npublic class {name} {{ public func v(): Int64 {{ 0 }} }}\n"
NESTED_EXTENSION = f"\nextend {NESTED_EXTENSION_TYPE} {{ public func w(): Int64 {{ 1 }} }}\n"
EXISTING_COMPACT_EXTENSION = (f"\n/** Established compact extension. */\nextend {COMPACT_EXTENSION_TYPE}"
                             " { public func w(): Int64 { 1 } }\n")
EARLIER_COMPACT_EXTENSION = (f"\n/** Earlier compact extension. */\nextend {EARLIER_COMPACT_TYPE}"
                            " { public func w(): Int64 { 1 } }\n")
for name, label, _ in LONG_OVERLOADS:
    BASE_SOURCE += overload_source(name, label)

# Put a baseline overload near byte 1000 so the expanded source also
# exercises changes across a decimal source-offset boundary.
PACKAGE_LINE, BODY = BASE_SOURCE.split("\n", 1)
PADDING = "//" + " " * (980 - BASE_SOURCE.index("public func set(text: String)") - 3) + "\n"
BASE_SOURCE = PACKAGE_LINE + "\n" + PADDING + BODY
EXISTING_SOURCE = (BASE_SOURCE + EXISTING_EXTENSIONS + EXISTING_OVERLOAD_EXTENSION
                   + COLLIDING_EXTENSION.format(extra="") + EXISTING_COMPACT_EXTENSION)
EARLIER_ORDINARY_OVERLOAD = """    /** Set a Boolean value. */
    public func set(flag: Bool): Unit { value = if (flag) { 1 } else { 0 } }

"""
EXTENDED_BODY = BODY.replace("    /**\n     * Set a numeric value.",
                             EARLIER_ORDINARY_OVERLOAD + "    /**\n     * Set a numeric value.", 1)
EXTENSION_SUFFIX = (EXISTING_EXTENSIONS + EARLIER_OVERLOAD_EXTENSIONS + EXISTING_OVERLOAD_EXTENSION
                    + COLLIDING_EXTENSION.format(extra="\n    public func added(): Int64 { 2 }\n")
                    + NESTED_EXTENSION + EARLIER_COMPACT_EXTENSION + EXISTING_COMPACT_EXTENSION)
EXTEND_ONLY_SOURCE = PACKAGE_LINE + "\n" + EXTENSION_PREFIX + PADDING + BODY + EXTENSION_SUFFIX
EXTEND_SOURCE = PACKAGE_LINE + "\n" + EXTENSION_PREFIX + PADDING + EXTENDED_BODY + EXTENSION_SUFFIX

PACKAGE_MANIFEST = """[package]
  cjc-version = "1.2.0"
  name = "route_check"
  version = "0.1.0"
  output-type = "static"

[dependencies]
"""


def write_project(root: Path, source: str) -> Path:
    (root / "src").mkdir(parents=True, exist_ok=True)
    (root / "cjpm.toml").write_text(PACKAGE_MANIFEST, encoding="utf-8")
    (root / "src/api.cj").write_text(source, encoding="utf-8")
    return root


def write_sibling_extension(project: Path, package: str, value_type: str, summary: str) -> None:
    source = project / "src" / package / "api.cj"
    source.parent.mkdir()
    source.write_text(f"package {ROUTES}.{package}\n\n"
                      f"import {ROUTES}\n\n"
                      f"extend {ROUTES}.Counter {{\n"
                      f"    /** {summary} */\n"
                      f"    public func adjust(value: {value_type}): Unit {{}}\n"
                      f"    /** Describe from {package}. */\n"
                      "    public func describe(): Unit {}\n"
                      "}\n\n"
                      f"extend {ROUTES}.Entry<{value_type}> {{\n"
                      f"    /** Inspect an entry of {value_type}. */\n"
                      "    public func inspect(): Unit {}\n"
                      "}\n", encoding="utf-8")


def generate(binary: Path, repo: Path, project: Path, site: Path, work: Path,
             *, audience: str = "external", all_languages: bool = False) -> Path:
    environment = {**os.environ, "TMPDIR": str(work), "TMP": str(work), "TEMP": str(work)}
    command = [str(binary), "generate", "--project", str(project),
               "--semantic", "source", "--no-cache", "--audience", audience,
               "--format", "html", "--output", str(site)]
    if all_languages:
        command.append("--all-languages")
    result = subprocess.run(command, text=True, capture_output=True, cwd=str(repo), env=environment)
    html = site / "html"
    if result.returncode != 0 or not html.is_dir():
        details = (result.stderr or result.stdout)[-1200:]
        for value, label in ((str(project), "<project>"), (str(site), "<site>"),
                             (str(repo), "<repo>"), (str(binary), "<binary>"),
                             (str(Path.home()), "$HOME")):
            details = details.replace(value, label)
        raise ValueError(f"generating {project.name} failed: {details}")
    return html


def page_paths(html: Path) -> dict[str, str]:
    paths: dict[str, str] = {}
    for page in sorted(html.rglob("*.html")):
        paths[page.relative_to(html).as_posix()] = page.read_text(encoding="utf-8")
    return paths


CANONICAL = re.compile(r'<link rel="canonical" href="([^"]+)"')
MAIN_CONTENT = re.compile(r'<main\b[^>]*\bid="cjdoc-main"[^>]*>(.*?)</main>', re.DOTALL)
SYMBOL_PAGE = re.compile(r'<body\b[^>]*\bdata-cjdoc-symbol-id="([^"]+)"')
API_LINK = re.compile(r'<a\b[^>]*\bhref="([^"]+)"[^>]*\bdata-cjdoc-api-link(?=[ >])')


def check_headings(page: str, text: str, failures: list[str]) -> None:
    parser = HeadingParser()
    parser.parse_page(text)
    failures.extend(f"{page}: {error}" for error in parser.errors)


def directories(paths: dict[str, str]) -> dict[str, str]:
    """Map each file's directory (without index.html) to that file's text."""
    return {path.rsplit("/", 1)[0]: text for path, text in paths.items()
            if path.endswith("/index.html")}


def route_directories(html: Path) -> list[str]:
    return sorted(path.relative_to(html).as_posix().rsplit("/", 1)[0]
                  for path in html.rglob("index.html"))


def main_content(page: str) -> str:
    body = MAIN_CONTENT.search(page)
    return body[1] if body else ""


def require(condition: bool, message: str, failures: list[str]) -> None:
    if not condition:
        failures.append(message)


def check_member_outline(pages: dict[str, str], failures: list[str]) -> None:
    owner = f"{ROUTES}/HeadingOwner"
    inline = main_content(pages.get(f"{owner}/index.html", ""))
    standalone = main_content(pages.get(f"{owner}/bbb/index.html", ""))
    for page, headings in (
        (inline, ((3, "参数"), (3, "Sibling details"), (4, "Sibling usage"),
                  (3, "Sibling notes"), (4, "Numeric overload details"), (4, "参数"),
                  (4, "Text overload details"), (4, "参数"), (3, "After the overloads"))),
        (standalone, ((2, "Sibling details"), (3, "Sibling usage"), (2, "Sibling notes"))),
    ):
        seen = re.findall(r"<h([1-6])[^>]*>([^<]+)</h\1>", page)
        matches = {label for _, label in headings}
        selected = tuple((int(rank), label) for rank, label in seen if label in matches)
        require(selected == headings, f"member outline: expected {headings}, got {selected}", failures)
        for url, label in (("https://example.test/heading", "Safe heading link"),
                           ("", "Unsafe heading link")):
            target = re.findall(r'<a\b[^>]*\bhref="([^"]*)"[^>]*>' + label + r"</a>", page)
            require(target == ([url] if url else []) and label in page,
                    f"unexpected destination for {label}: {target}", failures)


def check_localized_owner_outline(binary: Path, repo: Path, work: Path, failures: list[str]) -> None:
    project = write_project(work / "summary", f"package {ROUTES}\n" + """\
/**
 * 普通摘要。
 * @summary[lang=en] ## Target summary
 * ### Target details
 * #### Deep detail
 * ## Summary peer
 * @requires 参考 {@link Other}。![preview](pic.gif) [unsafe](javascript:alert)
 * @requires[lang=en] Consult {@link Other}. ![preview](pic.gif) [unsafe](javascript:alert)
 */
public class Target { public func owned(): Unit {} }
public class Other {}
/**
 * 扩展摘要。
 * @summary[lang=en] ## Extension summary
 * ### Extension details
 * @guarantees 参考 {@link Other}。![preview](pic.gif) [unsafe](javascript:alert)
 * @guarantees[lang=en] Consult {@link Other}. ![preview](pic.gif) [unsafe](javascript:alert)
 */
extend Target { public func extra(): Unit {} }
""")
    (project / "cjdoc.toml").write_text(
        '[i18n]\ndefault-language = "zh-CN"\nlanguages = ["zh-CN", "en"]\n', encoding="utf-8")
    pixel = bytes.fromhex("47494638396101000100800000000000ffffff21f90401000000002c00000000010001000002024401003b")
    (project / "src/pic.gif").write_bytes(pixel)
    html = generate(binary, repo, project, work / "summary-site", work, all_languages=True)
    for language in ("en", "zh-CN"):
        pages = page_paths(html / language)
        for path, page in pages.items():
            check_headings(f"{language}/{path}", page, failures)
        for suffix in ("", "extensions/", "owned/", "extra/signature-no-args/"):
            path = f"{ROUTES}/Target/{suffix}index.html"
            sections = re.findall(r'<section class="cj-contracts".*?</section>', main_content(pages[path]), re.S)
            targets = [urljoin(path, href) for section in sections for href in re.findall(r'href="([^"]+)"', section)]
            count = 2 if suffix == "extra/signature-no-args/" else 1
            require(targets == [f"{ROUTES}/Other/index.html"] * count and targets[0] in pages,
                    f"{language}/{path}: wrong contract target: {targets}", failures)
            require(len(sections) == count and all("unsafe" in section and 'href="javascript:' not in section
                                                   for section in sections),
                    f"{language}/{path}: missing or unsafe contract text", failures)
            if os.name != "nt":
                images = [urljoin(path, src) for section in sections for src in re.findall(r'<img\b[^>]*src="([^"]+)"', section)]
                require(len(images) == count and all(src.startswith("assets/") and
                        (html / language / src).read_bytes() == pixel for src in images),
                        f"{language}/{path}: wrong contract images: {images}", failures)
        for suffix, rank in (("", 2), ("owned/", 4), ("extra/signature-no-args/", 5)):
            path = f"{ROUTES}/Target/{suffix}index.html"
            body = main_content(pages.get(path, ""))
            contract = "Requirements" if language == "en" else "调用前提"
            require(f">{contract}</h{rank}>" in body, f"{language}/{path}: misplaced contract", failures)
            if language == "en":
                expected = [(rank, "Target summary"), (min(6, rank + 1), "Target details"),
                            (min(6, rank + 2), "Deep detail"), (rank, "Summary peer"), (rank, contract)]
                if rank == 5:
                    expected[:0] = [(4, "Extension summary"), (5, "Extension details")]
                labels = {label for _, label in expected}
                seen = [(int(level), label) for level, label in re.findall(r"<h([1-6])[^>]*>([^<]+)</h\1>", body)
                        if label in labels]
                require(seen == expected, f"{path}: expected {expected}, got {seen}", failures)


def check_long_overloads(base: dict[str, str], extended: dict[str, str],
                         failures: list[str],
                         families: tuple[tuple[str, str, bool], ...] = LONG_OVERLOADS) -> None:
    for name, label, fits in families:
        choices = [path for path, page in base.items()
                   if 'data-cjdoc-route="api-choice"' in page and name in main_content(page)]
        if len(choices) != 1:
            failures.append(f"{label} overload must have one choice page: {choices}")
            continue
        choice = choices[0]
        if fits:
            require(choice == f"{ROUTES}/{name}/index.html",
                    f"length alone moved the fitting choice page: {choice}", failures)
        require(name in main_content(extended.get(choice, "")),
                f"{label} lost its choice page after adding an extension: {choice}", failures)
        links = API_LINK.findall(main_content(base[choice]))
        after_links = API_LINK.findall(main_content(extended.get(choice, "")))
        require(len(links) == 2 and links == after_links,
                f"{label} overload destinations changed after adding extensions: {links} → {after_links}",
                failures)
        for href, suffix, kind in zip(links, ("Int64", "String"), ("numeric", "text")):
            target = urljoin(f"/{choice}", href).lstrip("/")
            before, after = (site.get(target, "") for site in (base, extended))
            ids = SYMBOL_PAGE.findall(before)
            require(target.endswith(f"/signature-{suffix}/index.html") and
                    len(ids) == 1 and ids == SYMBOL_PAGE.findall(after) and
                    all(f"{label} {kind} overload." in main_content(page) for page in (before, after)),
                    f"{href} does not point to a stable readable {label} {kind} signature", failures)


def check_compact_ordinary_overloads(binary: Path, repo: Path, work: Path, failures: list[str]) -> None:
    families = (("Extra" + "X" * 108, "compact-choice", False),
                ("Near" + "Y" * 84, "readable-choice", True))

    def publish(label: str, scopes: tuple[str, ...], members: bool) -> dict[str, str]:
        root_source = f"package {ROUTES}\npublic class Marker {{}}\n"
        project = write_project(work / label, root_source)
        for scope in scopes:
            body = "".join(overload_source(name, f"{scope} {kind}") for name, kind, _ in families)
            if members:
                root_source += f"\npublic class {scope} {{\n{body}}}\n"
            else:
                folder = project / "src" / scope
                folder.mkdir()
                (folder / "api.cj").write_text(f"package {ROUTES}.{scope}\n{body}", encoding="utf-8")
        if members:
            (project / "src/api.cj").write_text(root_source, encoding="utf-8")
        return page_paths(generate(binary, repo, project, work / f"{label}-site", work))

    def check_scope(solo: dict[str, str], combined: dict[str, str], scope: str) -> None:
        for name, kind, choice_fits in families:
            choices = [path for path, body in solo.items()
                       if 'data-cjdoc-route="api-choice"' in body and name in main_content(body)]
            if len(choices) != 1:
                failures.append(f"{scope} {kind}: expected one overload choice, got {choices}")
                continue
            choice = choices[0]
            route = f"{ROUTES}/{scope}/{name}/index.html"
            require((choice == route) if choice_fits else choice.startswith("~api/overloads/"),
                    f"{scope} {kind}: unexpected choice path {choice}", failures)
            after = combined.get(choice, "")
            links = API_LINK.findall(main_content(solo[choice]))
            require(len(links) == 2 and links == API_LINK.findall(main_content(after)) and
                    CANONICAL.findall(solo[choice]) == CANONICAL.findall(after),
                    f"{scope} {kind}: choice or its links changed after adding the other scope", failures)
            for link, type_name, example in zip(links, ("Int64", "String"), ("numeric", "text")):
                target = urljoin(f"/{choice}", link).lstrip("/")
                before_body, after_body = solo.get(target, ""), combined.get(target, "")
                ids, canonical = SYMBOL_PAGE.findall(before_body), CANONICAL.findall(before_body)
                require(target.startswith("~api/overloads/") and target.endswith(f"/signature-{type_name}/index.html")
                        and len(target.encode()) <= 116 and re.search(r"~[0-9a-f]{12,}/", target) is None
                        and len(ids) == len(canonical) == 1 and ids == SYMBOL_PAGE.findall(after_body)
                        and canonical == CANONICAL.findall(after_body)
                        and all(f"{scope} {kind} {example} overload." in main_content(body)
                                for body in (before_body, after_body)),
                        f"{scope} {kind}: {type_name} compact signature changed: {target}", failures)

    for label, scopes, members in (("packages", ("a", "z"), False), ("owners", ("A", "Z"), True)):
        combined = publish(f"compact-ordinary-{label}-both", scopes, members)
        for scope in scopes:
            solo = publish(f"compact-ordinary-{label}-{scope}", (scope,), members)
            check_scope(solo, combined, scope)


def check_compact_extension_blocks(binary: Path, repo: Path, work: Path, failures: list[str]) -> None:
    # The first three nested paths take 115, 116 and 117 bytes. The final
    # pair has distinct full names but equal portable abbreviations.
    limit = 116 - len(f"{ROUTES}//extensions/index.html")
    owners = [letter * (limit + delta) for letter, delta in (("T", -1), ("U", 0), ("V", 1))]
    owners += ["长类型" + "界" * 25, "Case" + "L" * 40 + "A" + "R" * 42,
               "case" + "L" * 40 + "B" + "R" * 42]

    def publish(label: str, extra: str, package: str, targets: list[str],
                active: list[str], member: str) -> dict[tuple[str, int], str]:
        source = f"package {package}\n" + "".join(f"public class {owner} {{ {member} }}\n" for owner in targets)
        for owner in active:
            source += f"extend {owner} {{ public func first(): Unit {{}}\n{extra} }}\n"
            source += f"extend {owner} {{ public func second(): Unit {{}} }}\n"
        project = write_project(work / label, source)
        (project / "cjpm.toml").write_text(PACKAGE_MANIFEST.replace(ROUTES, package), encoding="utf-8")
        html = generate(binary, repo, project, work / f"{label}-site", work)
        pages = page_paths(html)
        routes = {match[1]: path for path, body in pages.items() if (match := SYMBOL_PAGE.search(body))}
        doc = json.loads((html / "agent/docs.json").read_bytes())
        block_paths = {}
        for owner in active:
            blocks = sorted((d for d in doc["declarations"] if d["kind"] == "extend" and d["name"] == owner),
                            key=lambda d: d["source"]["start"]["byteOffset"])
            require(len(blocks) == 2, f"expected two blocks for {owner}", failures)
            for ordinal, block in enumerate(blocks, 1):
                path = routes.get(block["id"], "")
                block_paths[owner, ordinal] = path
                nested = f"{package}/{owner}/extensions" + ("" if ordinal == 1 else f"/{ordinal}") + "/index.html"
                blocked = member and (ordinal == 1 or "Extensions" in member)
                if not blocked and len(nested.encode()) <= 116:
                    require(path == nested, f"fitting extension moved: {nested} → {path}", failures)
                    continue
                if ordinal == 1 and member and len(nested.encode()) + 13 <= 116:
                    require(path.startswith(f"{package}/{owner}/extensions~"),
                            f"expected a suffixed nested first block: {path}", failures)
                else:
                    require(path.startswith("~api/extensions/") and len(path.encode()) <= 116,
                            f"missing or over-budget compact extension: {path}", failures)
                    require(not re.search(r"[0-9a-f]{12,}", path),
                            f"length or a potential sibling introduced a digest: {path}", failures)
                    require(path.endswith(f"-extension-{ordinal}/index.html"),
                            f"lost compact extension ordinal: {path}", failures)
                    continue
                # A collision key uses the resolved type, not the member-dependent block ID.
                target, = (r["targetSymbolId"] for r in block["symbolRelationships"]
                           if r["kind"] == "extensionTarget" and r["state"] == "resolved")
                key = "".join(f"{len(part.encode())}:{part}" for part in
                              (block["moduleId"], block["packageName"], target)) + str(ordinal)
                suffix = re.search(r"~([0-9a-f]{12,})/index\.html$", path)
                require(bool(suffix and sha256(key.encode()).hexdigest().startswith(suffix[1])),
                        f"missing or incorrect compact collision identity: {path}", failures)
        return block_paths

    # A readable package can fit alone but leave too little room for a collision suffix.
    twins = ["L" * 23 + tag + "R" * 26 for tag in "AB"]
    # Only the second ordinal collides: the first type fits its first nested block exactly.
    mixed = ["A" * (limit - 11) + "R" * 11, "A" * 12 + "B" * (limit - 22) + "R" * 11]
    occupied = ["L" * 12 + tag * (limit - 23) + "R" * 11 for tag in "AB"]
    ancestors = ["L" * 12 + tag * 43 + "R" * 11 for tag in "AB"]
    for label, package, targets, member in (
        ("compact-blocks", ROUTES, owners, ""), ("compact-prefix", "p" * 48, twins, ""),
        ("compact-mixed", ROUTES, mixed, ""), ("compact-busy", ROUTES, occupied, "public func extensions(): Unit {}"),
        ("ancestor-case", ROUTES, ancestors, "public func Extensions(): Unit {}"),
        ("ancestor-exact", ROUTES, ancestors, "public func extensions(): Unit {}"),
    ):
        before = publish(label, "", package, targets, targets, member)
        require(len(set(before.values())) == len(targets) * 2,
                f"two compact declarations share an address: {label}", failures)
        after = publish(label + "-extra", "public func added(): Unit {}", package, targets, targets, member)
        require(before == after, f"adding a member changed a compact extension block's address: {label}", failures)
        pair = targets[-2:]
        reverse = publish(label + "-reverse", "", package, targets, pair[::-1], member)
        for index, owner in enumerate(pair):
            solo = publish(f"{label}-solo-{index}", "", package, targets, [owner], member)
            require(all(before.get(key) == reverse.get(key) == path for key, path in solo.items()),
                    f"adding another extension reassigned a compact block: {owner}", failures)


def check_compact_module_prefixes(binary: Path, repo: Path, work: Path, failures: list[str]) -> None:
    # Check both readable and shortened package prefixes. Neither requires
    # a collision digest when the two receiver abbreviations are distinct.
    for size in (48, 53):
        project = work / f"module-prefix-{size}"
        package = "p" * size
        for member in "ab":
            owner = "L" * 12 + member.upper() * 23 + "R" * 11
            root = write_project(project / member, f"package {package}\npublic class {owner} {{}}\n"
                                 f"extend {owner} {{ public func ping(): Unit {{}} }}\n")
            (root / "cjpm.toml").write_text(PACKAGE_MANIFEST.replace(ROUTES, package), encoding="utf-8")
        (project / "cjpm.toml").write_text('[workspace]\nmembers = ["a", "b"]\n', encoding="utf-8")
        html = generate(binary, repo, project, work / f"module-prefix-site-{size}", work)
        routes = [path for path, body in page_paths(html).items()
                  if (match := SYMBOL_PAGE.search(body)) and "::extend:" in match[1]]
        require(len(routes) == 2 and all(p.startswith("~api/extensions/") and len(p.encode()) <= 116 for p in routes),
                f"missing compact workspace routes: {routes}", failures)
        require(all(p.endswith("-extension-1/index.html") for p in routes),
                f"unexpected workspace collision suffix: {routes}", failures)
        if size == 48:
            require(all(p.startswith(f"~api/extensions/{package}-") for p in routes),
                    f"a readable package prefix was shortened: {routes}", failures)


def check_compact_ordinal_ownership(binary: Path, repo: Path, work: Path, failures: list[str]) -> None:
    # The second nested block has space for exactly one 12-digit suffix.
    first, second = ("L" * 12 + letter * 47 + "R" * 11 for letter in "AB")
    classes = (f"package concepts\npublic class {first} {{}}\n"
               f"public class {second} {{ public func Extensions(): Unit {{}} }}\n")

    def blocks(owner: str) -> str:
        return "".join(f"extend {owner} {{ public func part{index}(): Unit {{}} }}\n" for index in range(1, 4))

    project = write_project(work / "ordinal-owner", classes + blocks(first) + blocks(second))
    (project / "cjpm.toml").write_text(PACKAGE_MANIFEST.replace(ROUTES, "concepts"), encoding="utf-8")
    (project / "docs").mkdir()
    occupied = f"concepts/{first}/extensions/2/index.html"
    config = ""
    stable = {}
    for count in range(3):
        html = generate(binary, repo, project, work / f"ordinal-owner-{count}", work)
        routes = {match[1]: path for path, body in page_paths(html).items()
                  if (match := SYMBOL_PAGE.search(body)) and "::extend:" in match[1]}
        require(len(routes) == 6, "missing extension block beside authored pages", failures)
        for ordinal in (2, 3):
            path, = (p for key, p in routes.items() if second in key and f"-extension-{ordinal}" in p)
            require(path.endswith(f"-extension-{ordinal}/index.html") and stable.setdefault(ordinal, path) == path,
                    f"incorrect extension owner at ordinal {ordinal} with {count} authored routes: {path}", failures)
        first_path, = (p for key, p in routes.items() if first in key and "part2" in key)
        if count == 0:
            require(first_path == occupied, f"unoccupied nested route was not used: {first_path}", failures)
        elif count == 2:
            require(first_path.startswith("~api/extensions/") and first_path.endswith("-extension-2/index.html"),
                    f"blocked block did not retain its own compact address: {first_path}", failures)
        if count == 2:
            break
        if count:
            occupied, = (p for key, p in routes.items() if first in key and "/extensions/2~" in p)
        (project / f"docs/guide{count}.md").write_text(f"# Guide {count}\n", encoding="utf-8")
        config += f'[[docs.pages]]\nsource = "docs/guide{count}.md"\nroute = "{occupied}"\n'
        (project / "cjdoc.toml").write_text(config, encoding="utf-8")

    # Move the first receiver's extensions across a package boundary. The
    # occupied suffix belongs to the old package, not to the new declarations.
    (project / "src/api.cj").write_text(classes + blocks(second), encoding="utf-8")
    sibling = project / "src/extra"
    sibling.mkdir()
    (sibling / "api.cj").write_text("package concepts.extra\nimport concepts\n" + blocks(f"concepts.{first}"),
                                    encoding="utf-8")
    for collide in (False, True):
        html = generate(binary, repo, project, work / f"ordinal-sibling-{collide}", work)
        routes = {match[1]: path for path, body in page_paths(html).items()
                  if (match := SYMBOL_PAGE.search(body)) and "::extend:" in match[1]}
        require(len(routes) == 6, "missing cross-package extension block", failures)
        path, = (p for key, p in routes.items() if second in key and "-extension-2" in p)
        require(path == stable[2], f"sibling package reassigned an existing compact address: {path}", failures)
        actual, = (p for key, p in routes.items() if first in key and "part2" in key)
        if collide:
            require(actual.startswith("~api/extensions/") and actual.endswith("-extension-2/index.html"),
                    f"occupied sibling did not get a distinct compact address: {actual}", failures)
        else:
            doc = json.loads((html / "agent/docs.json").read_bytes())
            block, = (d for d in doc["declarations"] if d["kind"] == "extend" and routes.get(d["id"]) == actual)
            target, = (r["targetSymbolId"] for r in block["symbolRelationships"] if r["kind"] == "extensionTarget")
            key = "".join(f"{len(part.encode())}:{part}" for part in
                          (block["moduleId"], block["packageName"], target)) + "2"
            expected = f"concepts/{first}/extensions/2~{sha256(key.encode()).hexdigest()[:12]}/index.html"
            require(actual == expected and actual != occupied,
                    f"nested suffix did not identify the declaring package: {actual}", failures)
            (project / "cjdoc.toml").write_text(config.replace(occupied, actual), encoding="utf-8")


def check_compact_owner_overloads(binary: Path, repo: Path, work: Path, failures: list[str]) -> None:
    # Each owner alone exceeds the path limit. Their visible ends match, but
    # neither they nor their methods have a portable spelling collision.
    source = f"package {ROUTES}\n"
    additions = ""
    families = []
    for tag in ("A", "B"):
        owner = "Long" + "X" * 46 + tag + "X" * 45 + "Type"
        source += f"public class {owner} {{\n" + overload_source("set", f"Owned {tag}") + "}\n"
        source += overload_extension("adjust", f"Extended {tag}", owner)
        additions += f"extend {owner} {{ public func extra(): Unit {{}} }}\n"
        families.extend(((f"{owner}.set", f"Owned {tag}", False),
                         (f"{owner}.adjust", f"Extended {tag}", False)))

    def publish(label: str, text: str) -> dict[str, str]:
        project = write_project(work / label, text)
        return page_paths(generate(binary, repo, project, work / f"{label}-site", work))

    before = publish("compact-owner", source)
    after = publish("compact-owner-extended", source + additions)
    check_preserved_paths(before, after, "extending compact owners", failures, preserve_declarations=True)
    check_long_overloads(before, after, failures, tuple(families))
    for path, page in after.items():
        if SYMBOL_PAGE.search(page) or 'data-cjdoc-route="api-choice"' in page:
            require(len(path.encode()) <= 116 and not re.search(r"~[0-9a-f]{12,}/", path),
                    f"length-only owner compaction produced a collision route or exceeded the budget: {path}", failures)


def check_workspace_extension_members(binary: Path, repo: Path, work: Path, failures: list[str]) -> None:
    # Both modules already exist. Publishing a second extension must not
    # move a block, a singleton, an overloaded signature or its selector.
    def publish(active: str) -> dict[str, str]:
        project = work / f"workspace-{active}"
        for tag, kind in (("a", "Int64"), ("b", "String")):
            source = "package shared\n"
            if tag in active:
                for receiver in ("Missing", "Missing" + "X" * 100):
                    source += (f"extend {receiver} {{\n"
                               f"public func probe(n: {kind}): Unit {{}}\n"
                               f"public func run(): Unit {{}}\npublic func run(n: {kind}): Unit {{}}\n"
                               "public prop size: Int64 { get() { 1 } }\n}\n")
            root = write_project(project / tag, source)
            (root / "cjpm.toml").write_text(PACKAGE_MANIFEST.replace(ROUTES, "shared"), encoding="utf-8")
        members = list("ba" if active == "ba" else "ab")
        (project / "cjpm.toml").write_text(f"[workspace]\nmembers = {json.dumps(members)}\n", encoding="utf-8")
        return page_paths(generate(binary, repo, project, work / f"workspace-site-{active}", work, audience="all"))

    combined = [publish(active) for active in ("ab", "ba")]
    for tag in "ab":
        solo = publish(tag)
        paths = {p: body for p, body in solo.items() if SYMBOL_PAGE.search(body) or 'data-cjdoc-route="api-choice"' in body}
        choices = [p for p, body in paths.items() if 'data-cjdoc-route="api-choice"' in body]
        require(len(paths) == 12 and len(choices) == 2, f"incomplete module {tag} routes: {list(paths)}", failures)
        for merged in combined:
            check_preserved_paths(paths, merged, f"extending shared package beside {tag}", failures,
                                  preserve_declarations=True)
            for path in choices:
                links = API_LINK.findall(main_content(merged.get(path, "")))
                require(len(links) == 2 and links == API_LINK.findall(main_content(paths[path])),
                        f"workspace selector changed its two signature targets: {path}", failures)
            require(not any(re.search(r"~[0-9a-f]{12,}/", path) for path in paths),
                    f"unpublished receiver acquired a collision digest: {tag}", failures)


def check_unpublished_target_scopes(binary: Path, repo: Path, work: Path, failures: list[str]) -> None:
    # No published owner can supply the directory. Exercise package prefixes
    # on both sides of the path budget, with both singleton and overload pages.
    exact = 116 - len(f"{ROUTES}//")
    shared = "x" * exact
    # Escaping the underscore pushes the distinguishing letter out of
    # the abbreviated package name. Neither block may take the other's URL.
    packages = {"m": "m" * exact, "a": "a" * (exact + 1), "z": "z" * (exact + 2),
                "d": shared + ".b", "u": shared + "_b",
                "f": shared[:-10] + "a_123456789", "l": shared[:-10] + "z_123456789"}

    def publish(active: str, *, only_active: bool = False) -> dict[str, str]:
        label = f"only-{active}" if only_active else active
        project = write_project(work / f"p-{label}", f"package {ROUTES}\npublic class Marker {{}}\n")
        for tag, name in packages.items():
            if only_active and tag not in active:
                continue
            folder = project.joinpath("src", *name.split("."))
            folder.mkdir(parents=True)
            source = f"package {ROUTES}.{name}\n"
            if tag in active:
                source += ("extend Missing {\n" + overload_source("set", f"Scope {tag}")
                           + f"/** Solo {tag}. */\npublic func solo(): Unit {{}}\n}}\n")
            (folder / "api.cj").write_text(source, encoding="utf-8")
        return page_paths(generate(binary, repo, project, work / f"s-{label}", work, audience="all"))

    combined = publish("".join(packages))
    for tag, name in packages.items():
        solo = publish(tag)
        blocks = {path: page for path, page in solo.items()
                  if path.startswith("~api/extensions/") and SYMBOL_PAGE.search(page)}
        require(len(blocks) == 1, f"missing compact extension for {tag}", failures)
        check_preserved_paths(blocks, combined, f"adding a sibling block to {tag}", failures,
                              preserve_declarations=True)
        if tag in ("f", "l"):
            # The other package may itself be new, not just its extension.
            isolated = publish(tag, only_active=True)
            original = {path: page for path, page in isolated.items() if path.startswith("~api/")}
            require(len(original) == 5, f"incomplete isolated extension family for {tag}", failures)
            check_preserved_paths(original, combined, f"adding packages beside {tag}", failures,
                                  preserve_declarations=True)
        check_long_overloads(solo, combined, failures, ((f"{name}.Missing.set", f"Scope {tag}", False),))
        methods = {path: page for path, page in solo.items()
                   if path.startswith("~api/overloads/") and SYMBOL_PAGE.search(page)}
        require(len(methods) == 3 and any(f"Solo {tag}." in main_content(page) for page in methods.values()),
                f"scope {tag} is missing a compact member", failures)
        check_preserved_paths(methods, combined, f"adding a sibling to {tag}", failures,
                              preserve_declarations=True)
    for path in combined:
        if path.startswith("~api/overloads/"):
            require(not re.search(r"~[0-9a-f]{12,}/", path) and len(path.encode()) <= 116,
                    f"unrelated package scopes competed for {path}", failures)


def check_compact_receiver_identity(binary: Path, repo: Path, work: Path, failures: list[str]) -> None:
    # A receiver without a published type has no slot in the type inventory.
    # Its shortening must not steal another block's address in either order.
    heads = {tag: "L" * 12 + tag * 67 + "R" * 11 for tag in "AB"}
    for declared in ("", "A"):
        routes = {}
        for active in ("A", "B", "AB", "BA"):
            label = f"unbound-{declared}-{active}"
            source = f"package {ROUTES}\n" + "".join(f"public class {heads[t]} {{}}\n" for t in declared)
            source += "".join(f"extend {heads[t]} {{ public func part{t}(): Unit {{}} }}\n" for t in active)
            project = write_project(work / label, source)
            pages = page_paths(generate(binary, repo, project, work / f"{label}-site", work, audience="all"))
            routes[active] = {path: body for path, body in pages.items()
                              if path.startswith("~api/extensions/") and SYMBOL_PAGE.search(body)}
            require(len(routes[active]) == len(active), f"missing compact blocks: {label}", failures)
        for tag in "AB":
            for order in ("AB", "BA"):
                check_preserved_paths(routes[tag], routes[order], f"adding a receiver beside {tag} in {order}",
                                      failures, preserve_declarations=True)

    # Both owner pages fit, but adding /extensions to either does not.
    owner = "Long" + "Q" * 86

    def blocks(active: str) -> dict[str, str]:
        project = write_project(work / f"b-{active}", f"package {ROUTES}\npublic class Marker {{}}\n")
        for scope in "az":
            folder = project / "src" / scope
            folder.mkdir()
            source = f"package {ROUTES}.{scope}\npublic class {owner} {{}}\n"
            if scope in active:
                source += f"/** Block {scope}. */\nextend {owner} {{ public func f(): Unit {{}} }}\n"
            (folder / "api.cj").write_text(source, encoding="utf-8")
        return page_paths(generate(binary, repo, project, work / f"blocks-{active}", work))

    combined = blocks("az")
    for scope in "az":
        solo = blocks(scope)
        require(f"{ROUTES}/{scope}/{owner}/index.html" in solo, f"wrong owner for package {scope}", failures)
        matches = [path for path, body in solo.items() if path.startswith("~api/extensions/")
                   and f"Block {scope}." in main_content(body)]
        require(len(matches) == 1, f"missing compact block for package {scope}", failures)
        check_preserved_paths(solo, combined, f"adding an extension beside {scope}", failures,
                              preserve_declarations=True)

    # A suffix on a method cannot repair a non-portable receiver directory.
    method = "fetch" + "X" * 108
    targets = ("Missing", "missing")

    def methods(label: str, names: tuple[str, ...]) -> dict[str, str]:
        source = f"package {ROUTES}\n" + "".join(
            overload_extension(method, name, name) + overload_extension("set", f"Short {name}", name)
            + f"extend {name} {{ public func fetchOne(): Unit {{}} }}\n" for name in names)
        project = write_project(work / f"r-{label}", source)
        return page_paths(generate(binary, repo, project, work / f"receiver-{label}", work, audience="all"))

    forward = methods("forward", targets)
    reverse = methods("reverse", targets[::-1])
    for index, name in enumerate(targets):
        solo = methods(str(index), (name,))
        for merged in (forward, reverse):
            check_long_overloads(solo, merged, failures, (
                (f"{name}.{method}", name, False), (f"{name}.set", f"Short {name}", False)))
            check_preserved_paths(solo, merged, f"adding a case-equivalent receiver beside {name}", failures,
                                  preserve_declarations=True)
        require(any("/fetchOne-case-5/signature-no-args/" in path and SYMBOL_PAGE.search(page) for path, page in solo.items()),
                f"missing short singleton on {name}", failures)


def check_repeated_private_signatures(binary: Path, repo: Path, work: Path, failures: list[str]) -> None:
    def publish(order: str) -> dict[str, str]:
        source = f"package {ROUTES}\npublic class Box {{}}\n"
        for tag in order:
            other = "" if tag == "A" else f"private func probe(n: {'Int64' if tag == 'B' else 'String'}): Unit {{}}"
            source += (f"extend Box {{\n/** Private probe {tag}. */\nprivate func probe(): Unit {{}}\n"
                       f"/** Private size {tag}. */\nprivate prop size: Int64 {{ get() {{ 1 }} }}\n{other}\n}}\n")
        project = write_project(work / f"repeat-{order}", source)
        return page_paths(generate(binary, repo, project, work / f"repeat-site-{order}", work, audience="all"))

    originals = {tag: publish(tag) for tag in "ABC"}
    for order in ("ABC", "CBA"):
        pages = publish(order)
        for tag, solo in originals.items():
            members = {path: body for path, body in solo.items() if (match := SYMBOL_PAGE.search(body))
                       and "::extension-block:" in match[1]}
            require(len(members) == (2 if tag == "A" else 3), f"missing private declarations in {tag}", failures)
            check_preserved_paths(members, pages, f"same-signature private block {tag} in {order}", failures,
                                  preserve_declarations=True)
            for path, body in members.items():
                for label in ("probe", "size"):
                    marker = f"Private {label} {tag}."
                    if marker in main_content(body):
                        require(marker in main_content(pages.get(path, "")), f"private page changed owner: {path}", failures)
            for path, body in solo.items():
                if 'data-cjdoc-route="api-choice"' in body:
                    links = API_LINK.findall(main_content(pages.get(path, "")))
                    prior = API_LINK.findall(main_content(body))
                    require(len(prior) == 2 and len(links) == len(set(links)) == 4 and set(prior) <= set(links),
                            f"lost private selector targets for {tag} in {order}", failures)


def check_private_extension_scopes(binary: Path, repo: Path, work: Path, failures: list[str]) -> None:
    # Identical blocks have distinct private scopes, even before a second
    # declaration forces the public extension ID to become disambiguated.
    def publish(active: str, extra: str = "", prefix: str = "", *, singleton: bool = False,
                label: str = "") -> dict[str, str]:
        label = active + label + ("-extra" if extra else "-prefix" if prefix else "")
        project = write_project(work / f"private-{label}", f"package {ROUTES}\npublic class Box {{}}\n")
        for tag in active:
            first = "" if singleton else f"/** Private {tag}. */\nprivate func probe(): Unit {{}}\n"
            source = (f"package {ROUTES}\n{prefix}extend Box {{\n{first}"
                      "private func probe(n: Int64): Unit {}\n"
                      "private prop size: Int64 { get() { 1 } }\n" + extra + "}\n")
            (project / f"src/{tag}.cj").write_text(source, encoding="utf-8")
        return page_paths(generate(binary, repo, project, work / f"private-site-{label}", work, audience="all"))

    for singleton in (True, False):
        label = "-one" if singleton else "-overloads"
        before = publish("a", singleton=singleton, label=label)
        old = {path: page for path, page in before.items() if "/probe/" in path}
        require(len(old) == (1 if singleton else 3), f"missing private probe routes: {label}", failures)
        if singleton:
            grown = publish("a", "private func probe(s: String): Unit {}\n", singleton=True, label=label)
            check_preserved_paths(old, grown, "adding the first overload to a private method", failures)
            path, = old
            selectors = [p for p, body in grown.items() if 'data-cjdoc-route="api-choice"' in body]
            targets = {urljoin(f"/{p}", link).lstrip("/") for p in selectors
                       for link in API_LINK.findall(main_content(grown[p]))}
            require(len(selectors) == 1 and len(targets) == 2 and path in targets and
                    path.endswith("/signature-Int64/index.html") and SYMBOL_PAGE.search(grown.get(path, "")),
                    f"new private selector lost the original signature: {path}", failures)
        for overloaded in (False, True):
            other = "private func probe(s: String): Unit {}"
            if overloaded:
                other += "\nprivate func probe(b: Bool): Unit {}"
            after = publish("a", prefix=f"extend Box {{ {other} }}\n", singleton=singleton,
                            label=label + ("-pair" if overloaded else "-single"))
            check_preserved_paths(old, after, f"prepending same-file private probe: {label}", failures,
                                  preserve_declarations=True)
            choices = {path: page for path, page in after.items() if 'data-cjdoc-route="api-choice"' in page}
            expected = []
            for existing in (True, False):
                members = {p for p, content in after.items() if "/probe/signature-" in p
                           and (p in old) == existing and SYMBOL_PAGE.search(content)}
                count = (1 if singleton else 2) if existing else (2 if overloaded else 1)
                require(len(members) == count, f"missing private signatures: {label}", failures)
                if count > 1:
                    expected.append(members)
            require(len(choices) == int(bool(expected)), f"wrong private selector count: {label}", failures)
            for path, page in choices.items():
                body = main_content(page)
                groups = [API_LINK.findall(group) for group in re.findall(r"<ul>(.*?)</ul>", body, re.S)]
                actual = [{urljoin(f"/{path}", link).lstrip("/") for link in links} for links in groups]
                require(actual == expected[::-1] and all(len(group) == 2 for group in groups),
                        f"same-file private selector mixed extension blocks: {path}", failures)
                if len(expected) > 1:
                    owners = re.findall(r'<h3><a href="([^"]+)"', body)
                    require([urljoin(f"/{path}", link).lstrip("/") for link in owners] == [
                        f"{ROUTES}/Box/extensions/index.html", f"{ROUTES}/Box/extensions/2/index.html"],
                        f"private overload groups must link to the declaring extensions: {path}", failures)

    owner = "X" * 90
    types = ("Int64", "String", "Int32", "Int16", "Int8", "UInt64", "UInt32", "UInt16",
             "UInt8", "Bool", "Float64", "Rune")
    compact = {}
    for size in (2, len(types)):
        methods = "".join(f"/** Handles {kind}. */\nprivate func probe(value: {kind}): Unit {{}}\n"
                          for kind in types[:size][::-1])
        project = write_project(work / f"private-long-{size}",
                                f"package {ROUTES}\npublic class {owner} {{}}\nextend {owner} {{\n{methods}}}\n")
        pages = page_paths(generate(binary, repo, project, work / f"private-long-site-{size}", work, audience="all"))
        routes = {p: page for p, page in pages.items() if "/probe/" in p}
        require(len(routes) == size + 1 and all("/probe~" not in p for p in pages),
                f"compact private signatures must share one directory: {size}", failures)
        selectors = [path for path, page in routes.items() if 'data-cjdoc-route="api-choice"' in page]
        require(len(selectors) == 1, f"missing or duplicate compact private selector: {size}", failures)
        for path in selectors:
            links = API_LINK.findall(main_content(routes[path]))
            targets = [urljoin(f"/{path}", link).lstrip("/") for link in links]
            require(len(targets) == size and set(targets) == set(routes) - {path},
                    f"compact private selector links do not match its signatures: {path}", failures)
        for kind in types[:size]:
            # The interior uppercase I is escaped for case-insensitive volumes.
            stem = kind.replace("UInt", "U.49nt")
            matches = [page for path, page in routes.items() if path.endswith(f"/signature-{stem}/index.html")]
            require(len(matches) == 1 and f"Handles {kind}." in main_content(matches[0]),
                    f"wrong private signature at compact route: {kind}", failures)
        check_preserved_paths(compact, routes, "prepending private overloads", failures)
        compact = routes

    combined = publish("az")
    grown = publish("az", "private func probe(s: String): Unit {}\n")
    prefixed = publish("az", prefix="extend Box { private func other(): Unit {} }\n")
    for tag in "az":
        solo = publish(tag)
        members = {path: page for path, page in solo.items() if (match := SYMBOL_PAGE.search(page))
                   and "::extension-block:" in match[1]}
        choices = [path for path, page in solo.items() if 'data-cjdoc-route="api-choice"' in page]
        require(len(members) == 3 and len(choices) == 1, f"missing private members or choice for {tag}", failures)
        for merged in (combined, prefixed):
            check_preserved_paths(members, merged, f"adding a private sibling to {tag}", failures,
                                  preserve_declarations=True)
        for choice in choices:
            links = API_LINK.findall(main_content(solo[choice]))
            targets = [urljoin(f"/{choice}", link).lstrip("/") for link in links]
            expected = {path for path, page in members.items() if "::function:probe#" in SYMBOL_PAGE.search(page)[1]}
            require(len(targets) == len(expected) == 2 and set(targets) == expected
                    and all(links == API_LINK.findall(main_content(site.get(choice, "")))
                            for site in (combined, prefixed)),
                    f"private choice no longer selects its own two signatures: {choice}", failures)
            expanded = API_LINK.findall(main_content(grown.get(choice, "")))
            require(len(expanded) == 3 and expanded[:2] == links
                    and all(f"Private {tag}." in main_content(site.get(targets[0], ""))
                            for site in (solo, grown)) and len(set(expanded)) == 3,
                    f"adding a private overload moved the choice or signatures for {tag}", failures)
        for path in [*members, *choices]:
            require(not re.search(r"~[0-9a-f]{12,}/", path), f"private scope misclassified as collision: {path}", failures)


def check_package_and_reserved_routes(binary: Path, repo: Path, work: Path, failures: list[str]) -> None:
    project = write_project(work / "seg", f"package {ROUTES}\npublic class Marker {{}}\n")
    names = ("a" * 116, "b" * 117, "界" * 39)
    for name in names:
        folder = project / "src" / name
        folder.mkdir()
        (folder / "api.cj").write_text(f"package {ROUTES}.{name}\n" + overload_source("set", "Long package"),
                                       encoding="utf-8")
    pages = page_paths(generate(binary, repo, project, work / "seg-site", work))
    choices = [path for path, page in pages.items() if 'data-cjdoc-route="api-choice"' in page]
    require(len(choices) == len(names), f"expected three long-package choices, got {choices}", failures)
    for name in names:
        package = f"{ROUTES}.{name}"
        matches = [path for path in choices if f">{package}.set</code>" in main_content(pages[path])]
        if len(matches) != 1:
            failures.append(f"expected a distinct choice for {package}: {matches}")
            continue
        path = matches[0]
        children = [urljoin(f"/{path}", link).lstrip("/") for link in API_LINK.findall(main_content(pages[path]))]
        require(len(children) == 2 and all(
            (match := SYMBOL_PAGE.search(pages.get(child, "")))
            and match[1].endswith(f"::{package}::function:set#g0({kind})")
            for child, kind in zip(children, ("Int64", "String"))),
            f"long package lost a distinct set signature at {path}", failures)
        for target in [path, *children]:
            require(len(target.encode()) <= 116 and not re.search(r"~[0-9a-f]{12,}/", target),
                    f"over-budget package component introduced a collision suffix: {target}", failures)

    package = "p" * 25
    owner = "T" * 72
    source = f"package {package}\npublic class {owner} {{}}\npublic class con {{}}\n"
    def reserved(label: str, extra: str) -> dict[str, str]:
        project = write_project(work / label, source + extra)
        manifest = project / "cjpm.toml"
        manifest.write_text(manifest.read_text(encoding="utf-8").replace(ROUTES, package), encoding="utf-8")
        return page_paths(generate(binary, repo, project, work / f"{label}-site", work))

    before = reserved("reserved", "")
    device_extension = overload_extension("set", "Device", "con")
    extended = reserved("reserved-extend", device_extension)
    after = reserved("reserved-both", device_extension
                     + f"\n/** Long block. */\nextend {owner} {{ public func f(): Unit {{}} }}\n")
    check_preserved_paths(before, after, "extending a Windows device name", failures, preserve_declarations=True)
    devices = [p for p, html in before.items() if (match := SYMBOL_PAGE.search(html)) and "::class:con#" in match[1]]
    require(len(devices) == 1, "missing Windows device-name declaration", failures)
    for path in devices:
        directory = path.removesuffix("index.html")
        require(all(part.casefold() != "con" for part in directory.split("/"))
                and SYMBOL_PAGE.search(after.get(directory + "extensions/index.html", "")),
                f"device name did not get a usable extension subtree: {directory}", failures)
    check_long_overloads(extended, after, failures, (("con.set", "Device", False),))
    compact = [p for p, html in after.items() if p.startswith("~api/extensions/") and "Long block." in main_content(html)]
    require(len(compact) == 1 and compact[0].startswith(f"~api/extensions/{package}-")
            and not re.search(r"[0-9a-f]{12,}", compact[0]), f"fitting package prefix was lost: {compact}", failures)


def check_generic_overload_routes(binary: Path, repo: Path, work: Path, failures: list[str]) -> None:
    source = (f"package {ROUTES}\n"
              "public func bind(first: Int64): Unit {}\n"
              "public func bind<Y, X>(first: X, second: Y): Unit {}\n")
    extra = "public func bind<X, Y>(first: X, second: Y): Unit {}\n"
    choice = f"{ROUTES}/bind/index.html"

    def publish(label: str, declarations: str, expected: int) -> dict[str, str]:
        project = write_project(work / label, declarations)
        pages = page_paths(generate(binary, repo, project, work / f"{label}-site", work))
        paths = {urljoin(f"/{choice}", href).lstrip("/")
                 for href in API_LINK.findall(main_content(pages.get(choice, "")))}
        signatures = {}
        for path in sorted(paths):
            ids = SYMBOL_PAGE.findall(pages.get(path, ""))
            if path.startswith(f"{ROUTES}/bind/signature-") and len(ids) == 1:
                signatures[ids[0]] = path
        require(len(paths) == len(signatures) == expected,
                f"{label}: expected {expected} distinct readable signature pages at {choice}, got {sorted(paths)}",
                failures)
        return signatures

    before = publish("generic-bind-before", source, 2)
    after = publish("generic-bind-after", source + extra, 3)
    for symbol_id, path in before.items():
        require(after.get(symbol_id) == path,
                f"adding a generic overload moved {symbol_id} from {path} to {after.get(symbol_id)}", failures)


def check_cross_package_overloads(existing: dict[str, str], extended: dict[str, str],
                                  failures: list[str]) -> None:
    for name, needles in (
        ("Counter/adjust", (("Int64", "Adjust from an integer."), ("String", "Adjust from text."))),
        ("Counter/describe", (("no-args-from-", "Describe from numeric."),
                              ("no-args-from-", "Describe from earlier."))),
        ("Entry/inspect", (("no-args-on-Int64-from-", "Inspect an entry of Int64."),
                           ("no-args-on-String-from-", "Inspect an entry of String."))),
    ):
        family = f"{ROUTES}/{name}"
        choice = f"{family}/index.html"
        targets = []
        for stem, note in needles:
            matches = [path for path, body in extended.items()
                       if path.startswith(f"{family}/signature-{stem}")
                       and SYMBOL_PAGE.search(body) and note in main_content(body)]
            require(len(matches) == 1, f"{family} has no distinct readable signature for {note}", failures)
            targets.extend(matches)
        if len(targets) != 2:
            continue
        before, after = (site.get(targets[0], "") for site in (existing, extended))
        ids, canonical = SYMBOL_PAGE.findall(before), CANONICAL.findall(before)
        require(len(ids) == len(canonical) == 1 and ids == SYMBOL_PAGE.findall(after) and
                canonical == CANONICAL.findall(after),
                f"adding an earlier sibling package reassigned an existing {family} signature", failures)
        links = {urljoin(f"/{choice}", link).lstrip("/")
                 for link in API_LINK.findall(main_content(extended.get(choice, "")))}
        require(choice not in existing and links == set(targets),
                f"{family} did not publish one choice that opens both signatures", failures)


def check_imported_extension_routes(binary: Path, repo: Path, work: Path, failures: list[str]) -> None:
    project = write_project(work / "imports", f"package {ROUTES}\npublic class Counter {{}}\n")
    target = f"{ROUTES}/Counter"
    for package, imports, receiver, method in (
        ("named", f"import {ROUTES}.Counter", "Counter", "direct"),
        ("alias", f"import {ROUTES}.Counter as Meter", "Meter", "aliased"),
        ("grouped", f"import {ROUTES}.{{Counter as Meter}}", "Meter", "grouped"),
        ("star", f"import {ROUTES}.*", "Counter", "wildcard"),
        ("visible", f"import {ROUTES}.*\nimport {ROUTES}.hidden.*", "Counter", "visible"),
        ("mixed", f"import {ROUTES}.Counter\nimport {ROUTES}.other.*", "Counter", "conflict"),
        ("nested", f"import {ROUTES}.{{other.*}}", "Counter", "nested"),
        ("qualified", f"import {ROUTES}.other as parent", "parent.Counter", "qualified"),
        ("unrelated", "", "Counter", "unbound"),
        ("both", f"import {ROUTES}.*\nimport {ROUTES}.other.*", "Counter", "ambiguous"),
    ):
        folder = project / "src" / package
        folder.mkdir()
        (folder / "api.cj").write_text(
            f"package {ROUTES}.{package}\n{imports}\n"
            f"extend {receiver} {{ public func {method}(): Unit {{}} }}\n", encoding="utf-8")
    other = project / "src/other"
    other.mkdir()
    (other / "api.cj").write_text(f"package {ROUTES}.other\npublic class Counter {{}}\n", encoding="utf-8")
    hidden = project / "src/hidden"
    hidden.mkdir()
    (hidden / "api.cj").write_text(f"package {ROUTES}.hidden\ninternal class Counter {{}}\n", encoding="utf-8")
    (project / "src/unrelated/imports.cj").write_text(
        f"package {ROUTES}.unrelated\nimport {ROUTES}.Counter\n", encoding="utf-8")
    html = generate(binary, repo, project, work / "imported-site", work)
    pages = page_paths(html)
    owners = {target: ("direct", "aliased", "grouped", "wildcard", "visible"),
              f"{ROUTES}/other/Counter": ("nested", "qualified")}
    for directory, methods in owners.items():
        owner = main_content(pages[f"{directory}/index.html"])
        links = {urljoin(f"/{directory}/index.html", link).lstrip("/")
                 for link in re.findall(r'<a\b[^>]*\bhref="([^"]+)"', owner)}
        actual = re.findall(r'data-member-name="([^"]+)"', owner)
        require(sorted(actual) == sorted(methods),
                f"expected only unambiguous visible imports on {directory}, got {actual}", failures)
        for method in methods:
            paths = [path for path in links if path.startswith(f"{directory}/{method}/signature-no-args-from-")
                     and (symbol := SYMBOL_PAGE.search(pages.get(path, "")))
                     and symbol[1].endswith(f"::function:{method}#g0()")]
            require(len(paths) == 1, f"no unique signature link for imported extension {method}", failures)
        blocks = [path for path in pages if path.startswith(f"{directory}/extensions/")]
        require(len(blocks) == len(methods), f"missing or spurious extension pages on {directory}", failures)

    # internal is visible to descendants, not to siblings. Use all audiences
    # so hiding an unresolved extension cannot make the negative control pass.
    project = write_project(work / "internal", f"package {ROUTES}\ninternal class Parent {{}}\n")
    for package, name, origin in (("child", "Parent", ROUTES), ("sibling", "Peer", f"{ROUTES}.child")):
        folder = project / "src" / package
        folder.mkdir()
        source = (f"package {ROUTES}.{package}\nimport {origin}.{name}\n"
                  f"extend {name} {{ public func tick(): Unit {{}} }}\n")
        if package == "child":
            source += "internal class Peer {}\n"
        (folder / "api.cj").write_text(source, encoding="utf-8")
    pages = page_paths(generate(binary, repo, project, work / "internal-site", work, audience="all"))
    require('data-member-name="tick"' in main_content(pages[f"{ROUTES}/Parent/index.html"])
            and f"{ROUTES}/Parent/extensions/index.html" in pages,
            "child package lost its parent's internal extension target", failures)
    require('data-member-name="tick"' not in main_content(pages[f"{ROUTES}/child/Peer/index.html"])
            and f"{ROUTES}/sibling/Peer-case-0/extensions/index.html" in pages,
            "sibling package claimed an inaccessible internal target", failures)


def check_extension_property_routes(binary: Path, repo: Path, work: Path, failures: list[str],
                                    *, compact: bool = False) -> None:
    owner = "A" * (116 - len(f"{ROUTES}//index.html")) if compact else "Counter"
    source = f"package {ROUTES}\npublic class {owner} {{}}\n"
    if compact:
        # The owner fits exactly. Its detached members must not claim either
        # of the portable parent directories needed by extension routes.
        source = (f"package {ROUTES}\npublic class {owner} {{\n"
                  "    public func Extensions(): Unit {}\n"
                  "    public func Overloads(): Unit {}\n}\n"
                  f"extend {owner} {{ public func f(): Unit {{}} }}\n")

    def publish(label: str, active: tuple[str, ...]) -> dict[str, str]:
        if compact:
            label = "compact-" + label
        project = write_project(work / label, source)
        for origin in ("a", "z"):
            folder = project / "src" / origin
            folder.mkdir()
            sibling = f"package {ROUTES}.{origin}\n"
            if origin in active:
                sibling += (f"import {ROUTES}\nextend {ROUTES}.{owner} {{\n"
                            f"    /** Label from {origin}. */\n"
                            f'    public prop label: String {{ get() {{ "{origin}" }} }}\n'
                            "}\n")
            (folder / "api.cj").write_text(sibling, encoding="utf-8")
        return page_paths(generate(binary, repo, project, work / f"{label}-site", work))

    combined = publish("property-both", ("a", "z"))
    owner_path = f"{ROUTES}/{owner}/index.html"
    prefix = "~api/label" if compact else f"{ROUTES}/{owner}/label"
    targets = set()
    for origin in ("a", "z"):
        solo = publish(f"property-only-{origin}", (origin,))
        description = f"Label from {origin}."
        matches = [path for path, body in solo.items()
                   if SYMBOL_PAGE.search(body) and path.startswith(prefix)
                   and description in main_content(body)]
        if len(matches) != 1:
            failures.append(f"{description} did not have a readable site route: {matches}")
            continue
        path = matches[0]
        targets.add(path)
        old, new = solo[path], combined.get(path, "")
        canonical = CANONICAL.findall(old)
        require(SYMBOL_PAGE.findall(old) == SYMBOL_PAGE.findall(new)
                and len(canonical) == 1 and canonical == CANONICAL.findall(new)
                and description in main_content(new)
                and "~" not in path.removeprefix("~api/") and len(path.encode()) <= 116,
                f"adding only a sibling extension moved or reassigned {path}", failures)
    links = {urljoin(f"/{owner_path}", link).lstrip("/") for link in
             re.findall(r'href="([^"]+)"', main_content(combined.get(owner_path, "")))}
    require(len(targets) == 2 and targets <= links,
            "the owner page did not link to both stable extension property pages", failures)


def check_preserved_paths(before: dict[str, str], after: dict[str, str],
                          change: str, failures: list[str], *, preserve_declarations: bool = False) -> None:
    # Bodies may gain entries. With extension-only changes, an old declaration
    # must also keep ownership of its URL, not just leave it occupied.
    for path, text in before.items():
        updated = after.get(path)
        if updated is None:
            failures.append(f"{change} removed {path}")
        else:
            require(CANONICAL.findall(text) == CANONICAL.findall(updated),
                    f"{change} changed the canonical address of {path}", failures)
            if preserve_declarations:
                require(SYMBOL_PAGE.findall(text) == SYMBOL_PAGE.findall(updated),
                        f"{change} reassigned the declaration at {path}", failures)


def check_case_only_extension_routes(binary: Path, repo: Path, work: Path,
                                     failures: list[str]) -> None:
    owner = f"{ROUTES}/Counter"
    base = f"package {ROUTES}\npublic class Counter {{}}\n"
    lower = overload_extension("ping", "Lowercase") + "\nextend Counter { public func tap(): Unit {} }\n"
    upper = overload_extension("Ping", "Uppercase") + "\nextend Counter { public func Tap(): Unit {} }\n"

    def publish(label: str, source: str) -> dict[str, str]:
        project = write_project(work / "projects" / label, base + source)
        return page_paths(generate(binary, repo, project, work / f"{label}-site", work))

    lower_pages = publish("case-lower", lower)
    upper_pages = publish("case-upper", upper)
    first_lower = publish("case-lower-then-upper", lower + upper)
    first_upper = publish("case-upper-then-lower", upper + lower)
    for before, overload, singleton in ((lower_pages, "ping", "tap"),
                                         (upper_pages, "Ping-case-0", "Tap-case-0")):
        paths = [f"{owner}/{overload}/{suffix}index.html"
                 for suffix in ("", "signature-Int64/", "signature-String/")]
        paths.append(f"{owner}/{singleton}/signature-no-args/index.html")
        require(all(path in before for path in paths),
                f"missing readable extension member or choice for {overload}", failures)
        original = {path: before[path] for path in paths if path in before}
        for after in (first_lower, first_upper):
            check_preserved_paths(original, after, "adding a case-only extension", failures)
            for path in paths[1:]:
                old = SYMBOL_PAGE.findall(before.get(path, ""))
                require(len(old) == 1 and old == SYMBOL_PAGE.findall(after.get(path, "")),
                        f"adding a case-only extension reassigned {path}", failures)
            choice = paths[0]
            links = {urljoin(f"/{choice}", link).lstrip("/")
                     for link in API_LINK.findall(main_content(after.get(choice, "")))}
            require(links == set(paths[1:3]), f"{choice} no longer selects its two signatures", failures)


def check_qualified_extension_routes(binary: Path, repo: Path, work: Path,
                                      failures: list[str]) -> None:
    a = overload_extension("extra", "From a", target="a.Foo")
    b = overload_extension("extra", "From b", target="b.Foo")

    def publish(label: str, source: str) -> dict[str, str]:
        project = write_project(work / "projects" / label, f"package {ROUTES}\n" + source)
        return page_paths(generate(binary, repo, project, work / f"{label}-site", work, audience="all"))

    before = (publish("qualifier-a", a), publish("qualifier-b", b))
    after = (publish("qualifier-ab", a + b), publish("qualifier-ba", b + a))
    for qualifier, original in zip(("a", "b"), before, strict=True):
        target = f"{ROUTES}/{qualifier}.Foo-case-0"
        block = f"{target}/extensions/index.html"
        choice = f"{target}/extra/index.html"
        signatures = {f"{target}/extra/signature-{suffix}/index.html" for suffix in ("Int64", "String")}
        require(block in original, f"no readable extension block for {qualifier}.Foo", failures)
        require('data-cjdoc-route="api-choice"' in original.get(choice, ""),
                f"no readable overload choice for {qualifier}.Foo", failures)
        for merged in after:
            check_preserved_paths(original, merged, "adding a differently qualified extension", failures)
            links = {urljoin(f"/{choice}", link).lstrip("/")
                     for link in API_LINK.findall(main_content(merged.get(choice, "")))}
            require(links == signatures, f"{choice} no longer selects its own two signatures", failures)
            for path in signatures:
                identity = SYMBOL_PAGE.findall(original.get(path, ""))
                require(len(identity) == 1 and identity == SYMBOL_PAGE.findall(merged.get(path, "")),
                        f"adding a differently qualified extension reassigned {path}", failures)


def check_tuple_extension_routes(binary: Path, repo: Path, work: Path, failures: list[str]) -> None:
    a = overload_extension("extra", "First tuple", target="(Int64, Bool)")
    b = overload_extension("extra", "Second tuple", target="(String, Int64)")

    def publish(label: str, source: str) -> dict[str, str]:
        project = write_project(work / "projects" / label, f"package {ROUTES}\n" + source)
        return page_paths(generate(binary, repo, project, work / f"{label}-site", work, audience="all"))

    solo = (publish("tuple-a", a), publish("tuple-b", b))
    combined = (publish("tuple-ab", a + b), publish("tuple-ba", b + a))
    choices = set()
    for original in solo:
        blocks = [path for path, body in original.items() if path.startswith(f"{ROUTES}/tuple-")
                  and path.endswith("/extensions/index.html") and len(SYMBOL_PAGE.findall(body)) == 1]
        if len(blocks) != 1:
            failures.append(f"expected one readable tuple extension block, got {blocks}")
            continue
        choice = blocks[0].removesuffix("extensions/index.html") + "extra/index.html"
        choices.add(choice)
        signatures = {path for path in original if path.startswith(choice.removesuffix("index.html") + "signature-")
                      and "~" not in path and len(SYMBOL_PAGE.findall(original[path])) == 1}
        require(len(signatures) == 2, f"{choice} has no two readable signature pages", failures)
        for merged in combined:
            check_preserved_paths(original, merged, "adding a different structural receiver", failures)
            links = {urljoin(f"/{choice}", link).lstrip("/")
                     for link in API_LINK.findall(main_content(merged.get(choice, "")))}
            require(links == signatures, f"{choice} does not select just its two signatures", failures)
            for path in {*signatures, blocks[0]}:
                require(SYMBOL_PAGE.findall(original[path]) == SYMBOL_PAGE.findall(merged.get(path, "")),
                        f"adding a different structural receiver reassigned {path}", failures)
    require(len(choices) == 2, "distinct tuple receivers shared an overload choice", failures)


def check_nested_extension_replay(binary: Path, repo: Path, work: Path,
                                  failures: list[str]) -> None:
    """A frozen owner tree can have more than one level below an extension."""
    from doc_ir_v23_fixture import encode_v23_bundle
    fixture = repo / "tests/fixtures/golden-v23/basic"
    exported = subprocess.run(
        [str(binary), "export", "--input", str(fixture), "--format", "json", "--stdout"],
        cwd=repo, capture_output=True, text=True, encoding="utf-8", check=True)
    document = json.loads(exported.stdout)
    declarations = document["declarations"]
    extension, = (symbol for symbol in declarations if symbol["kind"] == "extend" and any(
        member.get("ownerId") == symbol["id"] and member["name"] == "length" for member in declarations))
    container, = (symbol for symbol in declarations if symbol["kind"] == "class" and symbol["name"] == "Parser")
    method, = (symbol for symbol in declarations if symbol.get("ownerId") == container["id"]
               and symbol["name"] == "read")
    # The captured member and its owner remain unchanged. Only move the owner
    # into the extension's same-package subtree before handing it to the CLI.
    container["ownerId"] = extension["id"]
    snapshot = work / "nested-extension-doc-ir"
    encode_v23_bundle(document, snapshot)
    site = work / "nested-extension-site"
    result = subprocess.run(
        [str(binary), "render", "--input", str(snapshot), "--format", "html", "--output", str(site)],
        cwd=repo, capture_output=True, text=True, encoding="utf-8")
    if result.returncode != 0:
        failures.append(f"nested extension Doc IR replay failed: {result.stderr}")
        return
    pages = page_paths(site / "html")
    parents = [path for path, page in pages.items() if SYMBOL_PAGE.findall(page) == [container["id"]]]
    if len(parents) != 1 or not parents[0].endswith("/index.html"):
        failures.append("nested extension's container has no unique readable page")
        return
    parent = parents[0]
    route = parent.removesuffix("index.html") + "read/index.html"
    require(SYMBOL_PAGE.findall(pages.get(route, "")) == [method["id"]],
            "nested extension's method did not replay at its owner's route", failures)
    links = {urljoin(f"/{parent}", href).lstrip("/")
             for href in re.findall(r'href="([^"]+)"', main_content(pages[parent]))}
    require(route in links, "nested extension's container does not link to its method", failures)


def accept(binary: Path, repo: Path, workdir: Path) -> int:
    root = workdir.resolve()
    root.mkdir(parents=True, exist_ok=False)
    work = root / "work"
    work.mkdir()

    base_project = write_project(work / "projects" / "base", BASE_SOURCE)
    extension_only_project = write_project(work / "projects" / "extension-only", EXTEND_ONLY_SOURCE)
    existing_project = write_project(work / "projects" / "existing", EXISTING_SOURCE)
    extend_project = write_project(work / "projects" / "extended", EXTEND_SOURCE)
    for project in (existing_project, extend_project):
        write_sibling_extension(project, "numeric", "Int64", "Adjust from an integer.")
    write_sibling_extension(extend_project, "earlier", "String", "Adjust from text.")
    base_html = generate(binary, repo, base_project, work / "base-site", work)
    extension_only_html = generate(binary, repo, extension_only_project, work / "extension-only-site", work)
    existing_html = generate(binary, repo, existing_project, work / "existing-site", work)
    extend_html = generate(binary, repo, extend_project, work / "extended-site", work)

    failures: list[str] = []
    base_pages = page_paths(base_html)
    extension_only_pages = page_paths(extension_only_html)
    extend_pages = page_paths(extend_html)
    check_preserved_paths(base_pages, extension_only_pages, "adding only extensions", failures,
                          preserve_declarations=True)
    check_preserved_paths(base_pages, extend_pages, "adding extensions and an ordinary overload", failures)
    extension_route = f"{ROUTES}/Counter/extensions/index.html"
    require(extension_route not in base_pages and extension_route in extension_only_pages,
            f"the extension-only variant did not publish {extension_route}", failures)

    base_routes = route_directories(base_html)
    extend_routes = set(route_directories(extend_html))
    for route in base_routes:
        require(route in extend_routes, f"adding an extension removed route {route}", failures)

    canonical = {route: text for route, text in directories(base_pages).items()}
    require(f"{ROUTES}/Counter" in canonical, "missing canonical type route", failures)
    require(f"{ROUTES}/Sketch" not in canonical and f"{ROUTES}/sketch" not in canonical,
            "case-only class names must not claim a bare route", failures)
    if f"{ROUTES}/Counter" in canonical:
        urls = CANONICAL.findall(canonical[f"{ROUTES}/Counter"])
        require(bool(urls) and urls[0].endswith(f"/{ROUTES}/Counter/"),
                f"type page canonical address is not its directory: {urls}", failures)
        require("data-member-name=\"get\"" in canonical[f"{ROUTES}/Counter"],
                "type page no longer lists its own member", failures)
        require("data-member-name=\"set\"" in canonical[f"{ROUTES}/Counter"],
                "type page no longer lists its declared member", failures)
        require('data-cjdoc-route="api"' in canonical[f"{ROUTES}/Counter"],
                "type page must be a symbol body, not an alias", failures)

    extended = directories(extend_pages)
    for route, label in ((f"{ROUTES}/Counter/extensions", "first extension block"),
                         (f"{ROUTES}/Counter/extensions/2", "second extension block")):
        require(route in extended, f"missing {label} route {route}", failures)
    require(f"{ROUTES}/Counter" in extended,
            "adding an extension moved the type page", failures)
    require("data-member-name=\"increment\"" in extend_pages.get(
        f"{ROUTES}/Counter/index.html", ""),
            "type page no longer lists its extension members", failures)
    nested = f"{ROUTES}/{NESTED_EXTENSION_TYPE}"
    compact = f"{ROUTES}/{COMPACT_EXTENSION_TYPE}"
    for name in (nested, compact):
        require(f"{name}/v" in canonical and f"{name}/v" in extended,
                f"adding an extension moved an existing member near the path limit: {name}",
                failures)
        page_path = f"{name}/index.html"
        page = main_content(extend_pages.get(page_path, ""))
        member_links = (urljoin(f"/{page_path}", href).lstrip("/")
                        for href in re.findall(r'href="([^"]+)"', page))
        require('data-member-name="w"' in page and any(
            target.endswith("/w/signature-no-args/index.html") and target in extend_pages
            and SYMBOL_PAGE.search(extend_pages[target]) for target in member_links),
            f"the type page does not open the added extension member: {name}", failures)
    require(f"{nested}/extensions" in extended, "missing readable long-type extension", failures)
    for path in ("get", "increment/signature-no-args", "decrement/signature-no-args"):
        require(f"{ROUTES}/Counter/{path}" in extended, f"missing readable member route for {path}", failures)
    existing_pages = page_paths(existing_html)
    check_cross_package_overloads(existing_pages, extend_pages, failures)
    check_extension_property_routes(binary, repo, work, failures)
    check_extension_property_routes(binary, repo, work, failures, compact=True)
    existing = directories(existing_pages)
    compact_paths = [route for route, page in existing.items() if route.startswith("~api/extensions/")
                     and "Established compact extension." in main_content(page)]
    require(len(compact_paths) == 1, f"expected a compact extension route: {compact_paths}", failures)
    for route in compact_paths:
        require(not re.search(r"[0-9a-f]{12,}", route),
                f"uncontested compact extension acquired a digest: {route}", failures)
        before, after = existing[route], extended.get(route, "")
        ids = SYMBOL_PAGE.findall(before)
        require(len(ids) == 1 and ids == SYMBOL_PAGE.findall(after)
                and "Established compact extension." in main_content(after),
                f"an unrelated earlier extension reassigned {route}", failures)
    require(any(route.startswith("~api/extensions/") and
                "Earlier compact extension." in main_content(page) for route, page in extended.items()),
            "the earlier compact extension was not published", failures)
    survivor = f"{ROUTES}/Counter/decrement/signature-no-args"
    require(all("Subtract one." in main_content(site.get(survivor, ""))
                for site in (existing, extended)),
            "inserting an earlier extension moved an existing member", failures)
    new_choice = f"{ROUTES}/Counter/calibrate"
    numeric = f"{new_choice}/signature-Int64"
    choice_links = API_LINK.findall(main_content(extended.get(new_choice, "")))
    candidates = {urljoin(f"/{new_choice}/index.html", link).lstrip("/") for link in choice_links}
    require(candidates == {f"{numeric}/index.html", f"{new_choice}/signature-String/index.html"}
            and all(path in extend_pages for path in candidates)
            and all("Calibrate from a number." in main_content(site.get(numeric, ""))
                    for site in (existing, extended)),
            "adding a same-target overload replaced the existing signature or lost a choice", failures)
    for method, prior, added, original_text, new_text in (
        ("combine", "Int64_Int64", "2-Int64-Int64",
         "Combine one distinct type.", "Combine two integer values."),
        ("classify", "Sketch", ".73ketch",
         "Classify the uppercase type.", "Classify the lowercase type."),
    ):
        family = f"{ROUTES}/Counter/{method}"
        old_route = f"{family}/signature-{prior}"
        new_route = f"{family}/signature-{added}"
        require(all(original_text in main_content(site.get(old_route, "")) for site in (existing, extended))
                and new_text in main_content(extended.get(new_route, "")),
                f"adding {method} reassigned a prior signature or lost its new overload", failures)
    extension_family = f"{ROUTES}/Counter/extensions"
    no_values = f"{extension_family}/signature-no-args"
    with_value = f"{extension_family}/signature-Int64"
    require(all("Extensions with no values." in main_content(site.get(no_values, ""))
                for site in (existing, extended))
            and "Extensions with a value." in main_content(extended.get(with_value, "")),
            "an extension block's index moved a distinct extension signature", failures)
    extension_choices = [route for route in extended if route.startswith(extension_family + "~")]
    actual_links = set()
    if len(extension_choices) == 1:
        choice = extension_choices[0]
        actual_links = {urljoin(f"/{choice}/index.html", link).lstrip("/")
                        for link in API_LINK.findall(main_content(extended[choice]))}
    require(not any(route.startswith(extension_family + "~") for route in existing)
            and actual_links == {f"{no_values}/index.html", f"{with_value}/index.html"},
            "only the real choice page may need relocation; it must link to both stable signatures", failures)
    collision_stem = f"{ROUTES}/Occupied/extensions~"
    collision_before = [route for route in existing if route.startswith(collision_stem)]
    collision_after = [route for route in extended if route.startswith(collision_stem)]
    require(len(collision_before) == 1 and collision_before == collision_after,
            "adding a member changed its block's real collision fallback", failures)
    require(f"{ROUTES}/Occupied/extensions" in extended
            and f"{ROUTES}/Occupied/added/signature-no-args" in extended,
            "the colliding block must keep the ordinary member and publish the added extension member",
            failures)

    signatures = sorted(route for route in extend_routes if "/set/signature-" in route)
    require(signatures == [f"{ROUTES}/Counter/set/signature-{label}" for label in ("Bool", "Int64", "String")],
            f"overload signature directories are {signatures}", failures)
    selection = f"{ROUTES}/Counter/set"
    destinations = {urljoin(f"/{selection}/index.html", link).lstrip("/")
                    for link in API_LINK.findall(main_content(extended.get(selection, "")))}
    require(destinations == {f"{route}/index.html" for route in signatures},
            "the ordinary overload choice does not open all three signatures", failures)
    for label, summary in (("Int64", "Set a numeric value."), ("String", "Set a textual value.")):
        route = f"{ROUTES}/Counter/set/signature-{label}"
        before, after = (site.get(route, "") for site in (canonical, extended))
        identifiers = SYMBOL_PAGE.findall(before), SYMBOL_PAGE.findall(after)
        require(len(identifiers[0]) == 1 and identifiers[0] == identifiers[1] and
                all(summary in main_content(page) for page in (before, after)),
                f"{route} no longer resolves to its original declaration: {summary}", failures)
    require("Set a Boolean value." in main_content(extended.get(f"{ROUTES}/Counter/set/signature-Bool", "")),
            "the earlier Boolean overload does not have its own signature", failures)
    fitting_route = f"{ROUTES}/Counter/encode/signature-{FITTING_SIGNATURE_TYPE}/index.html"
    before, after = (site.get(fitting_route, "") for site in (existing_pages, extend_pages))
    ids = SYMBOL_PAGE.findall(before)
    require(len(fitting_route.encode()) == 116 and len(ids) == 1 and ids == SYMBOL_PAGE.findall(after) and
            all("A fitting encoding signature." in main_content(page) for page in (before, after)),
            "a fitting extension signature was shortened or reassigned by the longer overload", failures)
    encoding_choice = f"{ROUTES}/Counter/encode/index.html"
    links = {urljoin(f"/{encoding_choice}", link).lstrip("/")
             for link in API_LINK.findall(main_content(extend_pages.get(encoding_choice, "")))}
    shortened = [path for path in links if SYMBOL_PAGE.search(extend_pages.get(path, ""))
                 and "A longer encoding overload." in main_content(extend_pages[path])]
    require(len(shortened) == 1 and len(shortened[0].encode()) <= 116 and
            re.search(r"--[0-9a-f]{12}/index\.html$", shortened[0]) is not None,
            f"the overlong encoding signature is missing or not bounded: {shortened}", failures)
    require(len(links) == 2 and fitting_route in links,
            "the encoding choice does not open both signatures", failures)
    check_long_overloads(base_pages, extend_pages, failures)
    check_long_overloads(existing_pages, extend_pages, failures, (PRIOR_OVERLOAD, PRIOR_MIDDLE))
    check_compact_ordinary_overloads(binary, repo, work, failures)
    check_compact_extension_blocks(binary, repo, work, failures)
    check_compact_ordinal_ownership(binary, repo, work, failures)
    check_compact_module_prefixes(binary, repo, work, failures)
    check_unpublished_target_scopes(binary, repo, work, failures)
    check_workspace_extension_members(binary, repo, work, failures)
    check_compact_receiver_identity(binary, repo, work, failures)
    check_imported_extension_routes(binary, repo, work, failures)
    check_private_extension_scopes(binary, repo, work, failures)
    check_repeated_private_signatures(binary, repo, work, failures)
    check_package_and_reserved_routes(binary, repo, work, failures)
    check_localized_owner_outline(binary, repo, work, failures)
    check_compact_owner_overloads(binary, repo, work, failures)
    check_generic_overload_routes(binary, repo, work, failures)
    check_case_only_extension_routes(binary, repo, work, failures)
    check_qualified_extension_routes(binary, repo, work, failures)
    check_tuple_extension_routes(binary, repo, work, failures)
    check_nested_extension_replay(binary, repo, work, failures)

    # A portable fallback is a `~<hex>` segment, whether it replaces a whole
    # name or is appended after a readable stem (`Sketch~<hex>`).
    opaque = sorted(route for route in extend_routes
                    if re.search(r"~[0-9a-f]{12,}(?:/|$)", route))
    require(all(route.startswith((f"{ROUTES}/Sketch~", f"{ROUTES}/sketch~", collision_stem,
                                  extension_family + "~"))
                for route in opaque),
            f"opaque route segment outside a real portable collision: {opaque}", failures)
    case_paths = []
    for name in ("Sketch", "sketch"):
        matches = [route for route in opaque if re.fullmatch(rf"{ROUTES}/{name}~[0-9a-f]{{12,}}", route)]
        require(len(matches) == 1, f"missing unique case-collision fallback for {name}", failures)
        if len(matches) != 1:
            continue
        path = matches[0]
        case_paths.append(path.casefold())
        for pages in (canonical, extended):
            ids = SYMBOL_PAGE.findall(pages.get(path, ""))
            require(len(ids) == 1 and ids[0].endswith(f"::class:{name}#g0()"),
                    f"case-collision route {path} does not belong to {name}", failures)
    require(len(set(case_paths)) == 2, "case-only type URLs must be portable and distinct", failures)

    for path, text in base_pages.items():
        check_headings(path, text, failures)
    for path, text in extend_pages.items():
        check_headings(path, text, failures)
    check_member_outline(extend_pages, failures)
    type_page = main_content(extended.get(f"{ROUTES}/Counter", ""))
    member_page = main_content(extended.get(f"{ROUTES}/Counter/get", ""))
    require(">Counter details</h2>" in type_page,
            "the class introduction did not retain its top-level section", failures)
    require(all(marker in member_page for marker in (
                'id="owner-context-heading"', ">Member details</h2>",
                ">Member usage</h3>", ">Member notes</h2>")),
            "a standalone member's authored sections did not stay peers of the owner context", failures)

    greet_route = next((path for path in extend_pages
                        if path.startswith(f"{ROUTES}/greet/signature-")
                        and ">Details</h2>" in extend_pages[path]), "")
    require(bool(greet_route), "missing the standalone authored section", failures)
    if greet_route:
        greet = extend_pages[greet_route]
        require(">Notes</h2>" in greet and ">Usage</h3>" in greet,
                "standalone authored siblings and child did not retain their headings", failures)

    if failures:
        for failure in failures[:40]:
            print(f"FAIL: {failure}", file=sys.stderr)
        print(f"{len(failures)} API route acceptance failures", file=sys.stderr)
        return 1
    print(f"accepted {len(base_pages)} base pages, {len(extend_pages)} extended pages")
    print(f"extension-only route stability: all {len(base_pages)} original pages in "
          f"{len(extension_only_pages)} published pages")
    print("extension routes:", ", ".join(route for route in sorted(extend_routes)
                                         if "/extensions" in route))
    print("overload routes:", ", ".join(signatures))
    return 0


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__,
                                     formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--binary", type=Path, default=Path("target/release/bin/main"))
    parser.add_argument("--repo", type=Path, default=Path(__file__).resolve().parents[1])
    parser.add_argument("--workdir", type=Path, required=True)
    args = parser.parse_args()
    binary = args.binary.resolve(strict=True)
    repo = args.repo.resolve(strict=True)
    return accept(binary, repo, args.workdir)


if __name__ == "__main__":
    sys.exit(main())
