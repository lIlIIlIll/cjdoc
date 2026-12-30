#!/usr/bin/env python3
"""Exercise native language publications, source-free rendering and version fallback."""
from __future__ import annotations

import argparse
import copy
import hashlib
from html.parser import HTMLParser
import json
from pathlib import Path
import shutil
import subprocess

import time
from urllib.parse import unquote, urlsplit

from doc_ir_v23_fixture import encode_v23_bundle


class HtmlIds(HTMLParser):
    def __init__(self, text: str) -> None:
        super().__init__()
        self.ids: set[str] = set()
        self.feed(text)

    def handle_starttag(self, tag: str, attrs: list[tuple[str, str | None]]) -> None:
        value = dict(attrs).get("id")
        if value:
            self.ids.add(value)


class VersionRoutes(HTMLParser):
    def __init__(self, text: str) -> None:
        super().__init__()
        self.maps: list[dict] = []
        self.links: list[dict] = []
        self.feed(text)

    def handle_starttag(self, tag: str, attrs: list[tuple[str, str | None]]) -> None:
        values = dict(attrs)
        routes = values.get("data-cjdoc-version-routes")
        if routes:
            parsed = json.loads(routes)
            self.maps.append(parsed)
        if tag == "a" and "data-cjdoc-version-link" in values:
            self.links.append({
                "label": values.get("data-cjdoc-version-label"),
                "state": values.get("data-cjdoc-version-state"),
                "routes": json.loads(routes or "{}"),
            })

class HtmlPageIdentity(HTMLParser):
    def __init__(self, text: str) -> None:
        super().__init__()
        self.route: str | None = None
        self.page_id: str | None = None
        self.symbol_id: str | None = None
        self.package_alias_for: str | None = None
        self.canonical: str | None = None
        self.alias_target: str | None = None
        self.members: dict[str, str] = {}
        self.choice_entries: set[str] = set()
        self.feed(text)

    def handle_starttag(self, tag: str, attrs: list[tuple[str, str | None]]) -> None:
        values = dict(attrs)
        if tag == "body":
            self.route = values.get("data-cjdoc-route")
            self.page_id = values.get("data-cjdoc-page-id")
            self.symbol_id = values.get("data-cjdoc-symbol-id")
            self.package_alias_for = values.get("data-cjdoc-package-alias-for")
        elif tag == "link" and values.get("rel") == "canonical":
            self.canonical = values.get("href")
        elif tag == "a" and "data-cjdoc-alias-target" in values:
            self.alias_target = values.get("href")
        elif tag == "tr" and "data-cjdoc-member" in values:
            symbol, anchor = values.get("data-member-symbol-id"), values.get("id")
            if symbol and anchor:
                self.members[anchor] = symbol
        elif tag == "li" and values.get("data-cjdoc-toc-role") == "entry":
            anchor = values.get("id")
            if anchor:
                self.choice_entries.add(anchor)


def page_anchor(symbol_id: str) -> str:
    return "symbol-" + symbol_id.encode("utf-8").hex()


def check_package_alias_contract(language_root: Path) -> dict:
    """Keep the package compatibility page a full body bound to its canonical page."""
    package_dir = language_root / "packages"
    if not package_dir.is_dir():
        return {"canonical": {}, "aliases": {}}
    canonical: dict[str, tuple[Path, HtmlPageIdentity]] = {}
    aliases: dict[str, Path] = {}
    for page in sorted(package_dir.rglob("*.html")):
        identity = HtmlPageIdentity(page.read_text())
        if identity.package_alias_for is not None:
            aliases[identity.package_alias_for] = page
        elif (identity.page_id or "").startswith("package:"):
            canonical[identity.page_id] = (page, identity)
        elif page.name.startswith("package-"):
            raise AssertionError(f"{page}: historical package filename has no package identity")
    for identity, page in aliases.items():
        primary = canonical.get(identity)
        assert primary is not None, f"{page}: package alias has no canonical page"
        primary_path, primary_identity = primary
        alias = HtmlPageIdentity(page.read_text())
        assert alias.page_id is None and alias.symbol_id is None, page
        assert alias.route == "package-alias", page
        assert alias.alias_target is not None, page
        target = (page.parent / unquote(urlsplit(alias.alias_target).path)).resolve()
        assert target == primary_path.resolve(), (page, alias.alias_target)
        assert alias.canonical is not None and urlsplit(alias.canonical).path.endswith("/"), page
        directory = (page.parent / unquote(urlsplit(alias.canonical).path)).resolve()
        assert directory / "index.html" == primary_path.resolve(), page
        assert alias.members == primary_identity.members, page
        for anchor, symbol in alias.members.items():
            assert anchor == page_anchor(symbol), (page, anchor)
        assert page.name.startswith("package-"), page
    for identity, (page, parser) in canonical.items():
        assert parser.symbol_id is None, page
        assert parser.route == "api", page
        for anchor, symbol in parser.members.items():
            assert anchor == page_anchor(symbol), (page, anchor)
    return {"canonical": canonical, "aliases": aliases}


def check_package_manifest_rows(manifest: dict, publication: Path, language: str,
                                canonical: dict[str, tuple[Path, HtmlPageIdentity]]) -> None:
    """A package is one logical page; its declarations are anchors on that page."""
    rows = [row for row in manifest["routes"] if row["language"] == language
            and (row["pageId"] or "").startswith("package:")]
    identities: dict[str, list[dict]] = {}
    for row in rows:
        identities.setdefault(row["pageId"], []).append(row)
    assert set(identities) == set(canonical), (sorted(identities), sorted(canonical))
    for identity, package_rows in identities.items():
        page, parser = canonical[identity]
        expected = page.relative_to(publication).as_posix()
        identity_rows = [row for row in package_rows if row["sectionId"] is None]
        assert len(identity_rows) == 1, identity_rows
        identity_row = identity_rows[0]
        assert identity_row["symbolId"] is None and identity_row["ownerSymbolId"] is None
        assert urlsplit(identity_row["href"]).path == expected, identity_row
        declaration_rows = [row for row in package_rows if row["sectionId"] is not None]
        assert {row["sectionId"] for row in declaration_rows} == set(parser.members)
        for row in declaration_rows:
            assert row["symbolId"] is None and row["ownerSymbolId"] is None, row
            assert row["sectionId"] == page_anchor(parser.members[row["sectionId"]]), row
            assert urlsplit(row["href"]).path == expected and urlsplit(row["href"]).fragment, row
    # The compatibility body is a real page but not a second logical package row.
    alias_paths = {
        urlsplit(row["href"]).path.removeprefix(f"html/{language}/")
        for row in manifest["routes"] if row["language"] == language
    }
    for alias in (publication / "html" / language).rglob("packages/package-*.html"):
        assert alias.relative_to(publication / "html" / language).as_posix() not in alias_paths, alias


def artifacts(root: Path) -> dict[str, str]:
    return {p.relative_to(root).as_posix(): hashlib.sha256(p.read_bytes()).hexdigest()
            for p in sorted(root.rglob("*")) if p.is_file() and p.name != ".cjdoc-output.json"}


def cost(root: Path) -> dict:
    files = [p for p in root.rglob("*") if p.is_file()]
    return {"files": len(files), "bytes": sum(p.stat().st_size for p in files),
            "searchIndexBytes": sum(p.stat().st_size for p in files if p.name == "search-index.json")}


def assert_identity_manifest(root: Path, controls: set[tuple]) -> dict:
    manifest = json.loads((root / "site-manifest.json").read_text())
    rows = manifest["routes"]
    identities = [(row["language"], row["pageId"], row["symbolId"], row["sectionId"]) for row in rows]
    assert len(identities) == len(set(identities)), "site manifest contains duplicate route identities"
    actual = {(*identity, row["href"]) for identity, row in zip(identities, rows)}
    assert controls <= actual, "author ids changed builtin page or symbol identities"
    for row in rows:
        url = urlsplit(row["href"])
        target = root / unquote(url.path)
        assert not url.scheme and target.resolve().is_relative_to(root.resolve())
        assert target.is_file(), row
        if url.fragment:
            assert unquote(url.fragment) in HtmlIds(target.read_text()).ids, row
    return manifest


def check_page_route_identities(author: dict, manifest: dict, work: Path, run) -> None:
    """Keep author ids opaque and distinct in native language/version inventories."""
    controls = {(row["language"], row["pageId"], row["symbolId"], row["sectionId"], row["href"])
                for row in manifest["routes"] if row["pageId"] == "api-home" or
                (row["pageId"] or "").startswith("package:") or (row["symbolId"] and row["pageId"] is None)}
    package_id = next(row["pageId"] for row in manifest["routes"]
                      if (row["pageId"] or "").startswith("package:") and row["symbolId"] is None)
    symbol_id = next(row["symbolId"] for row in manifest["routes"]
                     if row["symbolId"] and row["pageId"] is None and row["sectionId"] is None)
    languages = author["languageOptions"]["languages"]
    seeds = {language: next(page for page in author["pages"]
                           if page["language"] == language and page["sections"])
             for language in languages}
    specifications = [
        ("api-home", "home", None), (package_id, "package", None),
        ("symbol:" + symbol_id, "symbol-prefix", None),
        ("context:" + symbol_id, "context-prefix", None),
        ("conceptual:6170692d686f6d65", "conceptual-prefix", None),
        ("指南:section:使用", "unicode", "内容:section:子项"),
        ("topic", "topic", "part"),
        ("topic:section:part", "delimiter", "details:section:inner"),
    ]
    outputs = []
    for version in ("v1", "v2"):
        document = copy.deepcopy(author)
        document["pages"] = []
        for identity, name, section in specifications:
            for language in languages:
                page = copy.deepcopy(seeds[language])
                page.update(id=identity, route=f"concepts/guides/identity-{name}.html",
                            source=f"docs/identity-{name}-{language}.md", targetSymbolIds=[], bindings=[])
                page["sections"] = ([dict(id=section, anchor=seeds[language]["sections"][0]["anchor"])]
                                    if section else [])
                if version == "v2" and name == "delimiter":
                    page.update(route="concepts/guides/identity-renamed.html", sections=[])
                document["pages"].append(page)
        source = work / f"identity-{version}-doc-ir"
        encode_v23_bundle(document, source)
        output = work / f"identity-{version}"
        run(f"identity-render-{version}", ["render", "--input", str(source), "--all-languages",
            "--format", "html", "--format", "json", "--doc-version", version, "--output", str(output)])
        rendered = json.loads(run(f"identity-export-{version}",
            ["export", "--input", str(output / "doc-ir"), "--format", "json", "--stdout"]).stdout)
        assert {(page["id"], page["language"]) for page in rendered["pages"]} == {
            (page["id"], page["language"]) for page in document["pages"]}
        assert {item["id"] for item in rendered["declarations"]} == {item["id"] for item in author["declarations"]}
        actual = assert_identity_manifest(output, controls)
        for language in languages:
            for _, name, section in specifications:
                route = ("concepts/guides/identity-renamed.html" if version == "v2" and name == "delimiter"
                         else f"concepts/guides/identity-{name}.html")
                rows = [row for row in actual["routes"] if row["language"] == language and
                        row["href"] == "html/" + language + "/" + route and row["sectionId"] is None]
                assert len(rows) == 1 and rows[0]["pageId"] is not None and rows[0]["symbolId"] is None
                if section and not (version == "v2" and name == "delimiter"):
                    assert any(row["pageId"] == rows[0]["pageId"] and row["sectionId"] == section
                               and row["language"] == language for row in actual["routes"])
        outputs.append(output)
    composed = work / "identity-composed"
    run("identity-compose", ["versions", "compose", "--version", "v1=" + str(outputs[0]),
        "--version", "v2=" + str(outputs[1]), "--latest", "v2", "--output", str(composed)])
    for language in languages:
        for name, target_name, expected_state, missing_section in (
                ("delimiter", "renamed", "missing-section", True),
                ("topic", "topic", "exact", False)):
            page = composed / "v1/html" / language / "concepts/guides" / f"identity-{name}.html"
            expected = composed / "v2/html" / language / "concepts/guides" / f"identity-{target_name}.html"
            source_href = "html/" + language + f"/concepts/guides/identity-{name}.html"
            section_id = next(section for _, label, section in specifications if label == name)
            original = json.loads((outputs[0] / "site-manifest.json").read_text())
            anchor = unquote(urlsplit(next(row["href"] for row in original["routes"]
                if row["language"] == language and row["sectionId"] == section_id and
                row["href"].split("#", 1)[0] == source_href)).fragment)
            targets = []
            for mapping in VersionRoutes(page.read_text()).maps:
                if anchor not in mapping:
                    continue
                href, state = mapping[anchor]
                url = urlsplit(href)
                target = (page.parent / unquote(url.path)).resolve()
                if target.is_relative_to((composed / "v2").resolve()):
                    targets.append((target, unquote(url.fragment), state))
            assert len(targets) == 1, (name, language, targets)
            target, fragment, state = targets[0]
            assert target == expected.resolve() and state == expected_state
            assert target.is_file()
            if missing_section:
                assert not fragment
            else:
                assert fragment == anchor
                assert fragment in HtmlIds(target.read_text()).ids


def run_gate(binary: Path, repo: Path, work: Path) -> dict:
    if work.exists():
        raise ValueError("i18n gate workdir must be fresh")
    work.mkdir(mode=0o700, parents=True)
    timings = {}

    def run(name: str, args: list[str], expected: int = 0) -> subprocess.CompletedProcess:
        start = time.perf_counter()
        result = subprocess.run([str(binary), *args], capture_output=True, timeout=300)
        timings[name] = round(time.perf_counter() - start, 6)
        (work / f"{name}.stdout").write_bytes(result.stdout)
        (work / f"{name}.stderr").write_bytes(result.stderr)
        if result.returncode != expected:
            raise AssertionError(f"{name}: expected exit {expected}, got {result.returncode}; inspect its stderr")
        return result

    project = work / "project"
    shutil.copytree(repo / "tests/fixtures/projects/i18n", project,
                    ignore=shutil.ignore_patterns("target"))
    # Preserve explicit cross-page and translated section identities in both readers.
    for language, heading in (("en", "Details"), ("zh-CN", "详情")):
        (project / "docs" / language / "reference.md").write_text(f"# Reference\n\n## {heading}\n\nDetails.\n")
        start = project / "docs" / language / "start.md"
        start.write_text(start.read_text() + "\n[Cross-page section](../en/reference.md#details)\n" +
                         "[Self section](../en/start.md#usage)\n")
        with (project / "cjdoc.toml").open("a") as configuration:
            configuration.write(f'\n[[docs.pages]]\nid = "reference"\nlanguage = "{language}"\n' +
                                f'source = "docs/{language}/reference.md"\nroute = "concepts/guides/reference.html"\n' +
                                f'[docs.pages.sections]\ndetails = "{heading.lower()}"\n')
    legacy_page_config = ('\n[[docs.pages]]\nid = "legacy"\nlanguage = "en"\n' +
                          'source = "docs/en/legacy.md"\nroute = "concepts/guides/legacy.html"\n')
    (project / "docs/en/legacy.md").write_text("# Legacy\n\nThis page exists only in version one.\n")
    with (project / "cjdoc.toml").open("a") as configuration:
        configuration.write(legacy_page_config)
    formats = ["--format", "html", "--format", "json", "--format", "markdown",
               "--format", "api-surface", "--format", "coverage"]
    common = ["generate", "--project", str(project), "--lint-profile", "off", *formats]
    single, multi, warm, imported = (work / name for name in ("single", "multi", "warm", "imported"))
    run("single-cold", [*common, "--locale", "en", "--cache-dir", str(work / "single-cache"), "--output", str(single)])
    run("multi-cold", [*common, "--all-languages", "--cache-dir", str(work / "multi-cache"), "--output", str(multi)])
    run("multi-warm", [*common, "--all-languages", "--cache-dir", str(work / "multi-cache"), "--output", str(warm)])
    assert artifacts(multi) == artifacts(warm), "cold/warm language publications differ"
    assert (single / "doc-ir/manifest.json").read_bytes() == (multi / "doc-ir/manifest.json").read_bytes()
    run("required-language", ["check", "--project", str(project), "--lint-profile", "off",
                              "--require-language", "en", "--no-cache"], expected=1)
    assert b"CJDOC3111" in (work / "required-language.stderr").read_bytes()
    page_only_project = work / "page-only-project"
    shutil.copytree(project, page_only_project, ignore=shutil.ignore_patterns("target"))
    configuration = page_only_project / "cjdoc.toml"
    page_configuration = configuration.read_text()
    configuration.write_text(page_configuration[page_configuration.index("[[docs.pages]]"):])
    (page_only_project / "src/api.cj").write_text(
        "package language_fixture\n/** Legacy author text. */\n"
        "public func add(left: Int64, right: Int64): Int64 { left + right }\n")
    page_only = work / "page-only"
    run("page-only-language", ["generate", "--project", str(page_only_project), "--locale", "en",
        "--format", "html", "--format", "json", "--lint-profile", "off", "--no-cache", "--output", str(page_only)])
    assert "This guide demonstrates" in (page_only / "html/concepts/guides/start.html").read_text()
    assert "这份指南演示" not in (page_only / "html/concepts/guides/start.html").read_text()
    page_only_ir = json.loads(run("page-only-export",
        ["export", "--input", str(page_only / "doc-ir"), "--format", "json", "--stdout"]).stdout)
    assert "languageOptions" not in page_only_ir
    for name, options in (("locale-conflict", ["--all-languages", "--locale", "en"]),
                          ("stdout-conflict", ["--all-languages", "--stdout"]),
                          ("malformed-locale", ["--locale", "en_US"])):
        run(name, ["generate", "--project", str(project), *options], expected=2)

    # A regional Chinese tag is an independent author language, not a request
    # for Simplified Chinese UI. Replay must not rely on the source directory.
    regional = work / "regional-project"
    (regional / "src").mkdir(parents=True)
    shutil.copyfile(project / "cjpm.toml", regional / "cjpm.toml")
    (regional / "src/api.cj").write_text(
        "package language_fixture\n/**\n * 整数を返す。\n * @summary[lang=zh-TW] 回傳整數。\n"
        " * @return 元の値。\n * @tag stable\n * @owner core\n */\n"
        "public func value(): Int64 { 1 }\n", encoding="utf-8")
    (regional / "cjdoc.toml").write_text(
        '[i18n]\ndefault-language = "ja"\nlanguages = ["JA", "zh-tw"]\n'
        '[[metadata.tags]]\nid = "stable"\ntitle = "安定"\n'
        '[metadata.tags.titles]\nzh-TW = "穩定"\n'
        '[[comments.fields]]\nid = "owner"\ntitle = "担当者"\n'
        '[comments.fields.titles]\nzh-TW = "負責人"\n'
        '[[docs.pages]]\nid = "start"\nlanguage = "ja"\nsource = "start.md"\n'
        'route = "concepts/guides/start.html"\n'
        '[[docs.pages]]\nid = "start"\nlanguage = "zh-TW"\nsource = "start-tw.md"\n'
        'route = "concepts/guides/start.html"\n', encoding="utf-8")
    (regional / "start.md").write_text("# はじめに\n\n日本語の手引き。\n", encoding="utf-8")
    (regional / "start-tw.md").write_text("# 入門\n\n繁體中文指南。\n", encoding="utf-8")
    native, replay = work / "regional", work / "regional-replay"
    run("regional-generate", ["generate", "--project", str(regional), "--semantic", "source",
        "--no-cache", "--lint-profile", "off", *formats, "--all-languages", "--output", str(native)])
    shutil.rmtree(regional)
    run("regional-replay", ["render", "--input", str(native / "doc-ir"), *formats,
        "--all-languages", "--output", str(replay)])
    assert artifacts(native) == artifacts(replay)
    assert json.loads((replay / "site-manifest.json").read_text())["defaultLanguage"] == "ja"
    for tag, body in (("ja", "日本語の手引き。"), ("zh-TW", "繁體中文指南。")):
        root = replay / "html" / tag
        guide = (root / "concepts/guides/start.html").read_text(encoding="utf-8")
        assert f'<html lang="{tag}"' in guide and 'data-cjdoc-ui-fallback="en"' in guide
        assert 'hreflang="ja"' in guide and 'hreflang="zh-TW"' in guide
        assert "Search docs" in guide and body in guide
        assert body in (replay / "markdown" / tag / "concepts/guides/start.md").read_text(encoding="utf-8")
        index = json.loads((root / "search-index.json").read_text(encoding="utf-8"))
        assert index["scope"]["language"] == tag
        assert index["tags"][0]["title"] == ("安定" if tag == "ja" else "穩定")
        assert index["commentFields"][0]["title"] == ("担当者" if tag == "ja" else "負責人")
    regional_versions = work / "regional-versions"
    run("regional-compose", ["versions", "compose", "--version", "v1=" + str(native),
        "--version", "v2=" + str(replay), "--output", str(regional_versions)])
    for version in json.loads((regional_versions / "versions.json").read_text())["versions"]:
        assert [row["language"] for row in version["languages"]] == ["ja", "zh-TW"]
    home = (regional_versions / "v1/index.html").read_text(encoding="utf-8")
    assert all(f'html/{tag}/index.html' in home for tag in ("ja", "zh-TW"))

    run("serve-multilingual-rejected", ["serve", "--project", str(project), "--all-languages"], expected=2)
    validation_project = work / "validation-project"
    shutil.copytree(project, validation_project, ignore=shutil.ignore_patterns("target"))
    (validation_project / "src/api.cj").write_text(
        "package language_fixture\n/** Validation fixture.\n * @example Explanation without executable code.\n */\n"
        "public func add(left: Int64, right: Int64): Int64 { left + right }\n")
    validation = work / "validation"
    run("multi-validation", ["generate", "--project", str(validation_project), "--all-languages",
                             "--format", "html", "--format", "json", "--check-examples",
                             "--lint-profile", "off", "--output", str(validation)])
    assert b"CJDOC3032" in (work / "multi-validation.stderr").read_bytes()
    validation_ir = json.loads(run("validation-export",
        ["export", "--input", str(validation / "doc-ir"), "--format", "json", "--stdout"]).stdout)
    assert any(item["code"] == "CJDOC3032" for item in validation_ir["diagnostics"])
    assert not (validation / "doctest").exists()
    for language in ("en", "zh-CN"):
        page = validation / "html" / language / "index.html"
        assert "CJDOC3032" in page.read_text()
        members = list((page.parent / "language_fixture").rglob("index.html"))
        assert any("Explanation without executable code." in member.read_text() for member in members)
        # The HTML surface carries no per-example execution claim at all.
        assert all("data-example-state" not in member.read_text() for member in members)

    author = json.loads(run("multi-export",
        ["export", "--input", str(multi / "doc-ir"), "--format", "json", "--stdout"]).stdout)
    symbol_route = next((multi / "html/en/symbols").glob("symbol-*.html")).relative_to(multi / "html/en").as_posix()
    package_site_manifest = json.loads((multi / "site-manifest.json").read_text())
    english_packages = [row for row in package_site_manifest["routes"]
                        if row["language"] == "en" and (row["pageId"] or "").startswith("package:")]
    package_identity_rows = [row for row in english_packages
                             if row["symbolId"] is None and row["sectionId"] is None]
    assert len(package_identity_rows) == 1, package_identity_rows
    package_route = urlsplit(package_identity_rows[0]["href"]).path.removeprefix("html/en/")
    assert package_route == "packages/language_fixture/index.html", package_route
    package_id = package_identity_rows[0]["pageId"]
    english_root = multi / "html/en"
    package_inventory = check_package_alias_contract(english_root)
    historical_package_route = package_inventory["aliases"][package_id].relative_to(english_root).as_posix()
    alias_route = next(path for path in (multi / "html/en/symbols").glob("*.html")
                       if not path.name.startswith("symbol-")).relative_to(multi / "html/en").as_posix()
    english = next(index for index, page in enumerate(author["pages"]) if page["id"] == "start" and page["language"] == "en")
    for name, route in (("home", "index.html"), ("validation", "validation.html"),
                        ("symbol", symbol_route), ("historical-package", historical_package_route),
                        ("alias", alias_route),
                        ("scheme", "javascript:payload.html"), ("encoded", "%2e%2e/payload.html")):
        invalid = copy.deepcopy(author)
        invalid["pages"][english]["route"] = route
        source = work / f"reserved-{name}-doc-ir"
        encode_v23_bundle(invalid, source)
        run(f"reject-reserved-{name}", ["render", "--input", str(source), "--format", "json", "--stdout"], expected=2)
    # An authored page may occupy a readable candidate path; the generated
    # package moves without losing its identity, declaration rows or old alias.
    claimed = copy.deepcopy(author)
    claimed["pages"][english]["route"] = package_route
    source = work / "author-claims-package-doc-ir"
    encode_v23_bundle(claimed, source)
    claimed_output = work / "author-claims-package"
    run("author-claims-package", ["render", "--input", str(source), "--format", "html",
        "--all-languages", "--output", str(claimed_output)])
    for language in ("en", "zh-CN"):
        locale_root = claimed_output / "html" / language
        inventory = check_package_alias_contract(locale_root)
        assert inventory["canonical"][package_id][0].relative_to(locale_root).as_posix() != package_route
        assert inventory["aliases"][package_id].relative_to(locale_root).as_posix() == historical_package_route
    authored = HtmlPageIdentity((claimed_output / "html/en" / package_route).read_text())
    assert authored.route == "concept" and authored.package_alias_for is None
    for name in ("exact", "fallback"):
        invalid = copy.deepcopy(author)
        if name == "exact":
            extra = copy.deepcopy(invalid["pages"][english]); extra["id"] = "independent"
            invalid["pages"].append(extra)
        else:
            invalid["pages"][english]["id"] = "independent"
        source = work / f"collision-{name}-doc-ir"
        encode_v23_bundle(invalid, source)
        run(f"reject-page-collision-{name}", ["render", "--input", str(source), "--format", "json", "--stdout"], expected=2)
    tagged = copy.deepcopy(author)
    symbol = next(symbol for symbol in tagged["declarations"] if symbol.get("documentation"))
    field = dict(name="description", subject="", description="Portable tag", referenceState="unavailable",
                 targetSymbolId=None, navigation=None, entryId=None, source=None, contentLanguage="en",
                 fieldId=symbol["id"] + ":doc:description:")
    fields = [dict(field), dict(field), dict(field)]
    fields[0].pop("fieldId")
    fields[1].pop("contentLanguage")
    symbol["documentation"]["tags"].extend(fields)
    source = work / "tag-metadata-doc-ir"
    encode_v23_bundle(tagged, source)
    run("tag-metadata-roundtrip", ["render", "--input", str(source), "--format", "json", "--stdout"])
    decoded = json.loads((work / "tag-metadata-roundtrip.stdout").read_text())
    output_tags = next(item for item in decoded["declarations"] if item["id"] == symbol["id"])["documentation"]["tags"][-len(fields):]
    assert output_tags == fields
    invalid = copy.deepcopy(author)
    comment = next(symbol["documentation"] for symbol in invalid["declarations"] if symbol.get("documentation"))
    duplicate = next(text for text in comment["localizedTexts"] if text["kind"] == "summary" and text["language"] == "en" and text["state"] == "valid")
    comment["localizedTexts"].append(copy.deepcopy(duplicate))
    source = work / "duplicate-field-doc-ir"
    encode_v23_bundle(invalid, source)
    run("reject-duplicate-valid-field", ["render", "--input", str(source), "--format", "json", "--stdout"], expected=2)
    for text in comment["localizedTexts"]:
        if text["fieldId"] == duplicate["fieldId"] and text["language"] == "en":
            text["state"] = "conflict"
    source = work / "duplicate-conflict-doc-ir"
    encode_v23_bundle(invalid, source)
    run("preserve-duplicate-conflict", ["render", "--input", str(source), "--format", "json", "--stdout"])
    for language, fragment, self_fragment in (("en", "details", "usage"), ("zh-CN", "详情", "开始使用")):
        html = (multi / "html" / language / "concepts/guides/start.html").read_text()
        markdown = (multi / "markdown" / language / "concepts/guides/start.md").read_text()
        assert f'reference.html#standalone--doc-{fragment}' in html
        assert f'start.html#standalone--doc-{self_fragment}' in html
        assert f'reference.md#{fragment}' in unquote(markdown)
        assert f'start.md#{self_fragment}' in unquote(markdown)

    # The imported IR must own every author variant and guide used below.
    shutil.rmtree(project)
    run("source-free", ["render", "--input", str(multi / "doc-ir"), *formats,
                        "--all-languages", "--output", str(imported)])
    assert artifacts(multi) == artifacts(imported), "source-free render differs from native generate"
    search = {lang: json.loads((multi / "html" / lang / "search-index.json").read_text())
              for lang in ("en", "zh-CN")}
    for lang, value in search.items():
        assert value["schemaVersion"] == "cjdoc.search-index/12"
        text = json.dumps(value, ensure_ascii=False)
        assert "HiddenArithmeticalKeyword" not in text
        assert "私有中文标记" not in text
        assert ("Sapphire arithmetic marker" in text) == (lang == "en")
    # The projection publishes the entry's own prose and per-block section text.
    # A selected-language fallback therefore shows up as the zh-CN text of the
    # documented `right` parameter inside this entry, not as a `fields` array.
    add = next(item for item in search["en"]["entries"] if item["name"] == "add")
    documented = add["body"] + " " + " ".join(
        section["text"] for section in add["sections"])
    assert "右" in documented, "selected-language parameter text must reach the entry prose"
    # This fixture is far below the static body budget, so any truncation here
    # would mean the projection lost searchable text it should have kept.
    assert add["bodyTruncated"] is False
    assert search["en"]["coverage"]["bodyComplete"] is True
    manifest = json.loads((multi / "site-manifest.json").read_text())
    from publication_ir import project as publication_projection
    published = publication_projection(author)
    publication = work / "publication-doc-ir"
    encode_v23_bundle(published, publication)
    assert "HiddenArithmeticalKeyword" not in json.dumps(published, ensure_ascii=False)
    run("publication-ir", ["render", "--input", str(publication), "--format", "json", "--stdout"])
    assert manifest["defaultLanguage"] == "zh-CN"
    for language in ("en", "zh-CN"):
        contract = check_package_alias_contract(multi / "html" / language)
        check_package_manifest_rows(manifest, multi, language, contract["canonical"])
        assert contract["canonical"] and contract["aliases"], language
    # An alias is real page content, but it never becomes a logical package row
    # or a second manifest section owner.
    package_rows = [row for row in manifest["routes"] if (row["pageId"] or "").startswith("package:")]
    assert {row["language"] for row in package_rows} == {"en", "zh-CN"}
    assert all(row["symbolId"] is None and row["ownerSymbolId"] is None and
               "/packages/package-" not in row["href"] for row in package_rows)
    # A monolingual publication takes its package files from the publisher
    # manifest, never from a directory glob that would also list the alias.
    mono_manifest = json.loads((single / "html/agent/manifest.json").read_text())
    mono_packages = [row for row in mono_manifest["representations"] if row["kind"] == "package"]
    assert len(mono_packages) == 1, mono_packages
    assert mono_packages[0]["html"] == "packages/language_fixture/index.html", mono_packages[0]
    assert (single / "html" / mono_packages[0]["html"]).is_file()
    mono_contract = check_package_alias_contract(single / "html")
    mono_identity = mono_packages[0]["id"].removeprefix("cjdoc:")
    assert set(mono_contract["canonical"]) == {mono_identity}
    mono_alias = mono_contract["aliases"][mono_identity]
    assert (single / "html" / mono_packages[0]["html"]).read_text().count("<script") == 4
    assert mono_alias.name.startswith("package-")
    api_routes = {(item["language"], item["symbolId"]): item["href"]
                  for item in manifest["routes"]
                  if item["symbolId"] and item["pageId"] is None and item["sectionId"] is None}
    assert len(api_routes) == 8
    for (language, identity), href in api_routes.items():
        relative = href.removeprefix("html/" if language == "zh-CN" else "html/en/")
        assert relative.startswith("language_fixture/") and relative.endswith("/index.html"), href
        assert f'data-cjdoc-symbol-id="{identity}"' in (multi / href).read_text()
        if language == "zh-CN":
            scoped = multi / "html/zh-CN" / relative
            assert f'data-cjdoc-symbol-id="{identity}"' in scoped.read_text()
            canonical = "../" * (relative.count("/") + 1) + relative.removesuffix("index.html")
            assert f'<link rel="canonical" href="{canonical}">' in scoped.read_text()
    overload_anchors = {
        page_anchor(symbol["id"]) for symbol in author["declarations"]
        if symbol["qualifiedName"] == "language_fixture.Calculator.increment"
    }
    assert len(overload_anchors) == 2
    for language, prefix in (("zh-CN", "html/"), ("en", "html/en/")):
        choice = next(item for item in manifest["routes"]
                      if item["language"] == language and (item["pageId"] or "").startswith("api-choice:"))
        assert choice["symbolId"] is None
        assert choice["href"] == prefix + "language_fixture/Calculator/increment/index.html"
        content = (multi / choice["href"]).read_text()
        assert "<code>increment(<wbr>Int64)</code>" in content
        assert "<code>increment(<wbr>String)</code>" in content
        assert HtmlPageIdentity(content).choice_entries == overload_anchors
    for route in manifest["routes"]:
        url = urlsplit(route["href"])
        target = multi / unquote(url.path)
        assert target.is_file(), route
        if url.fragment:
            assert unquote(url.fragment) in HtmlIds(target.read_text()).ids, route

    check_page_route_identities(author, manifest, work, run)

    second_project = work / "second-project"
    shutil.copytree(repo / "tests/fixtures/projects/i18n", second_project,
                    ignore=shutil.ignore_patterns("target"))
    config = second_project / "cjdoc.toml"
    config.write_text(config.read_text().replace('languages = ["zh-CN", "en"]', 'languages = ["en"]'))
    with config.open("a") as configuration:
        configuration.write('\n[[docs.pages]]\nid = "reference"\nlanguage = "en"\n' +
                            'source = "docs/en/reference.md"\nroute = "concepts/guides/reference.html"\n')
    (second_project / "docs/en/reference.md").write_text("# Reference\n\nNo matching details section.\n")
    source = second_project / "src/api.cj"
    source.write_text(source.read_text().replace("public func increment(value: String): Int64 { value.size }", ""))
    second = work / "second"
    run("second-version", ["generate", "--project", str(second_project), *formats,
                           "--lint-profile", "off", "--no-cache", "--all-languages", "--output", str(second)])
    composed = work / "composed"
    run("compose", ["versions", "compose", "--version", "v1=" + str(multi),
                    "--version", "v2=" + str(second), "--latest", "v2", "--output", str(composed)])
    versions = json.loads((composed / "versions.json").read_text())
    assert versions["schemaVersion"] == "cjdoc.versions/2"
    assert {v["id"] for v in versions["versions"]} == {"v1", "v2"}
    english_member = next(item for item in search["en"]["entries"]
                          if item["name"] == "increment" and item["parameterTypes"] == ["String"])
    english_integral = next(item for item in search["en"]["entries"]
                            if item["name"] == "increment" and item["parameterTypes"] == ["Int64"])
    removed_page = composed / "v1/html/en" / english_member["href"]
    removed_links = VersionRoutes(removed_page.read_text()).links
    removed = [link for link in removed_links if link["label"] == "v2"]
    assert len(removed) == 1 and removed[0]["state"] == "missing-symbol"
    assert "symbol unavailable" in removed_page.read_text(), "removed overload must have explicit fallback"
    retained_page = composed / "v1/html/en" / english_integral["href"]
    retained_links = [link for link in VersionRoutes(retained_page.read_text()).links
                      if link["label"] == "v2"]
    assert len(retained_links) == 1 and retained_links[0]["state"] == "exact"

    page_links = lambda path: VersionRoutes(path.read_text()).links
    missing_language_page = composed / "v1/html/zh-CN/concepts/guides/start.html"
    language_links = [link for link in page_links(missing_language_page) if link["label"] == "v2"]
    assert len(language_links) == 1 and language_links[0]["state"] == "missing-language"
    reference = composed / "v1/html/zh-CN/concepts/guides/reference.html"
    reference_link = next(link for link in page_links(reference) if link["label"] == "v2")
    reference_section = next(route for route in manifest["routes"]
                             if route["language"] == "zh-CN" and route["sectionId"] == "details"
                             and urlsplit(route["href"]).path == "html/zh-CN/concepts/guides/reference.html")
    section_target = reference_link["routes"].get(unquote(urlsplit(reference_section["href"]).fragment))
    assert section_target and section_target[1] == "missing-section"
    assert section_target[0].endswith("v2/html/en/concepts/guides/reference.html")
    legacy = composed / "v1/html/en/concepts/guides/legacy.html"
    legacy_links = [link for link in page_links(legacy) if link["label"] == "v2"]
    assert len(legacy_links) == 1 and legacy_links[0]["state"] == "missing-page"

    maps = VersionRoutes(reference.read_text()).maps
    assert maps
    targets = [target[0] for mapping in maps for target in mapping.values() if "/v2/" in target[0]]
    assert targets and all(target.endswith("v2/html/en/concepts/guides/reference.html") for target in targets)
    mapped = 0
    for document in composed.rglob("*.html"):
        for routes in VersionRoutes(document.read_text()).maps:
            assert list(routes) == sorted(routes), "version section routes must be serialized in sorted order"
            assert all(len(target) == 2 and target[1] in {
                "exact", "missing-symbol", "missing-language", "missing-section", "missing-page"
            } for target in routes.values()), "version route must carry a serialized state"
            if len(routes) > 1:
                mapped += 1
    assert mapped > 0, "determinism regression needs a real multi-anchor selector"

    compiler = subprocess.run(["cjc", "-v"], text=True, capture_output=True, timeout=30)
    sdk = next((line.strip() for line in compiler.stdout.splitlines() if "Cangjie Compiler:" in line), "unknown")
    result = {"schemaVersion": "cjdoc.i18n-gate/1", "sdk": sdk,
              "binarySha256": hashlib.sha256(binary.read_bytes()).hexdigest(),
              "results": {name: "PASS" for name in timings}, "seconds": timings,
              "cost": {"single": cost(single), "multi": cost(multi)}}
    (work / "evidence.json").write_text(json.dumps(result, ensure_ascii=False, indent=2) + "\n")
    return result


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--binary", type=Path, required=True)
    parser.add_argument("--repo", type=Path, default=Path(__file__).resolve().parent.parent)
    parser.add_argument("--workdir", type=Path, required=True)
    args = parser.parse_args()
    result = run_gate(args.binary.resolve(), args.repo.resolve(), args.workdir.resolve())
    print(json.dumps(result, ensure_ascii=False, indent=2))


if __name__ == "__main__":
    main()
