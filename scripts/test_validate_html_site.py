#!/usr/bin/env python3
"""Focused public-behavior tests for validate_html_site.py."""

from __future__ import annotations

import json
import re
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

if __package__:
    from .accept_api_routes import check_headings
else:
    from accept_api_routes import check_headings


SCRIPT = Path(__file__).with_name("validate_html_site.py")
RENDER_SOURCES = SCRIPT.parent.parent / "src/render"
BROWSER_SOURCES = RENDER_SOURCES / "browser"
CSP = (
    "default-src 'none'; script-src 'self' file:; style-src 'self' file:; img-src 'self' file:; "
    "base-uri 'none'; form-action 'none'"
)


def _decode_script_text(source: str) -> str:
    escapes = {"n": "\n", "r": "\r", "t": "\t", "f": "\f", "v": "\v",
               "b": "\b", "0": "\0", "\\": "\\", '"': '"', "'": "'", "$": "$"}
    result = []
    index = 0
    while index < len(source):
        value = source[index]
        index += 1
        if value != "\\":
            result.append(value)
            continue
        escape = source[index]
        index += 1
        if escape == "u" and source[index] == "{":
            end = source.index("}", index)
            result.append(chr(int(source[index + 1:end], 16)))
            index = end + 1
        else:
            result.append(escapes[escape])
    return "".join(result)


def _script_literal(path: Path, name: str, prefix: str = "") -> str:
    """Reproduce a static Cangjie literal, including its emitted newlines."""
    source = path.read_text(encoding="utf-8")
    raw_marker = f'let {name} = {prefix}#"'
    if raw_marker in source:
        return source.split(raw_marker, 1)[1].split('"#', 1)[0]
    marker = f'let {name} = {prefix}"""\n'
    return _decode_script_text(source.split(marker, 1)[1].split('\n"""', 1)[0]) + "\n"


def canonical_api_route_script() -> str:
    return _script_literal(BROWSER_SOURCES / "html_scripts.cj", "HTML_API_LINK_SCRIPT")


def canonical_sidebar_script() -> str:
    return _script_literal(BROWSER_SOURCES / "html_sidebar_script.cj", "HTML_SIDEBAR_SCRIPT")


def canonical_search_script(comment_fields: bool = False) -> str:
    """Reproduce the canonical reader bundle, including packaging whitespace."""
    fields = (_script_literal(BROWSER_SOURCES / "html_search_controller_fields.cj",
                              "HTML_SEARCH_CONTROLLER_FIELDS_SCRIPT")
              if comment_fields else "const fieldController = null;\n")
    source = (canonical_api_route_script()
              + canonical_sidebar_script()
              + _script_literal(BROWSER_SOURCES / "html_search_kernel.cj", "HTML_SEARCH_KERNEL_PRIMITIVES_SCRIPT")
              + _script_literal(BROWSER_SOURCES / "html_search_kernel_index.cj", "HTML_SEARCH_KERNEL_INDEX_SCRIPT")
              + _script_literal(BROWSER_SOURCES / "html_search_kernel_matching.cj", "HTML_SEARCH_KERNEL_MATCHING_SCRIPT")
              + _script_literal(BROWSER_SOURCES / "html_search_kernel_execution.cj",
                                "HTML_SEARCH_KERNEL_EXECUTION_SCRIPT")
              + _script_literal(BROWSER_SOURCES / "html_search_controller_setup.cj",
                                "HTML_SEARCH_CONTROLLER_SETUP_SCRIPT")
              + _script_literal(BROWSER_SOURCES / "html_search_controller_results.cj",
                                "HTML_SEARCH_CONTROLLER_RESULTS_SCRIPT")
              + fields
              + _script_literal(BROWSER_SOURCES / "html_search_controller_interaction.cj",
                                "HTML_SEARCH_CONTROLLER_INTERACTION_SCRIPT")
              + _script_literal(BROWSER_SOURCES / "html_script_reading.cj", "HTML_READING_OUTLINE_SCRIPT")
              + _script_literal(BROWSER_SOURCES / "html_script_reading_settings.cj", "HTML_READING_SETTINGS_SCRIPT")
              + _script_literal(BROWSER_SOURCES / "html_script_reading_copy.cj", "HTML_READING_COPY_SCRIPT")
              + _script_literal(BROWSER_SOURCES / "html_script_reading_members.cj", "HTML_READING_MEMBERS_SCRIPT")
              + _script_literal(BROWSER_SOURCES / "html_script_language.cj", "LANGUAGE_NAVIGATION_SCRIPT"))
    code = re.sub(r"(?m)^ *//[^\n]*", "", source)
    if "`" in code or "\\\n" in code:
        raise ValueError("the reader bundle must not contain template literals or continued string lines")
    return "".join(line.lstrip(" \t") + "\n" for line in code.split("\n") if line.strip(" \t"))


def canonical_theme_bootstrap_script() -> str:
    return _script_literal(BROWSER_SOURCES / "html_scripts.cj", "HTML_THEME_BOOTSTRAP_SCRIPT")


def canonical_symbol_alias_script() -> str:
    return _script_literal(RENDER_SOURCES / "html/html_routing.cj", "HTML_SYMBOL_ALIAS_SCRIPT")


class ValidateHtmlSiteTest(unittest.TestCase):
    def write_site(self, root: Path) -> None:
        index = (
            "<!doctype html><html><head>"
            f'<meta http-equiv="Content-Security-Policy" content="{CSP}">'
            "</head><body data-cjdoc-route=\"overview\" data-cjdoc-page=\"home\">"
            '<main id="top"><h1>Fixture</h1><a href="#top">top</a></main>'
            '<header class="cj-header">'
            '<button type="button" data-cjdoc-search-trigger data-cjdoc-root-prefix=""'
            ' aria-haspopup="dialog" aria-expanded="false" hidden></button>'
            '<button type="button" data-cjdoc-theme-toggle'
            ' aria-haspopup="dialog" aria-expanded="false" hidden></button>'
            '</header>'
            '<script src="theme-bootstrap.js"></script>'
            '<script defer src="search-index.js"></script>'
            '<script defer src="sidebar-index.js"></script>'
            '<script defer src="search.js"></script></body></html>'
        )
        (root / "index.html").write_text(index, encoding="utf-8", newline="\n")
        (root / "agent").mkdir()
        (root / "agent/manifest.json").write_text(
            '{"fullReference":null,"representations":[]}', encoding="utf-8")
        for name in ("symbol-index.json", "navigation-index.json"):
            (root / name).write_text("{}", encoding="utf-8")
        (root / "llms.txt").write_text(
            "# Fixture\n\n## Start here\n\n- [API](index.html)\n- [Navigation](navigation-index.json)\n"
            "- [Symbols](symbol-index.json)\n- [Search](search-index.json)\n- [Manifest](agent/manifest.json)\n",
            encoding="utf-8", newline="\n")
        (root / "theme-bootstrap.js").write_text(
            canonical_theme_bootstrap_script(), encoding="utf-8", newline="\n"
        )
        (root / "search.js").write_text(
            canonical_search_script(), encoding="utf-8", newline="\n"
        )
        (root / "symbol-alias.js").write_text(
            canonical_symbol_alias_script(), encoding="utf-8", newline="\n"
        )
        canonical_id = "cjdoc:v2:fixture:example"
        declaration_path = "Fixture/example/index.html"
        declaration = root / declaration_path
        declaration.parent.mkdir(parents=True)
        body = index.replace('data-cjdoc-route="overview" data-cjdoc-page="home"',
                             f'data-cjdoc-route="api" data-cjdoc-page="symbol" data-cjdoc-symbol-id="{canonical_id}"')
        body = body.replace('src="', 'src="../../').replace(
            'data-cjdoc-root-prefix=""', 'data-cjdoc-root-prefix="../../"')
        declaration.write_text(body, encoding="utf-8")
        entry = {
            "id": canonical_id,
            "canonicalId": canonical_id,
            "snapshotId": "fixture-snapshot",
            "scope": 0,
            "concept": False,
            "genericArity": 0,
            "ownerId": None,
            "name": "example",
            "qualifiedName": "Fixture.example",
            "kind": "function",
            "packageName": "Fixture",
            "ownerName": None,
            "ownerQualifiedName": None,
            "symbolKey": None,
            "parameterTypes": ["String"],
            "returnType": "Unit",
            "returnCanonical": "std.core.Unit",
            "summary": "A fixture summary.",
            "summaryDisplay": "A fixture summary.",
            "body": "A fixture summary.",
            "bodyTruncated": False,
            "href": declaration_path,
            "exposures": [],
            "sections": [],
            "externalDocs": [],
            "bindings": [],
            "classification": {"group": None, "tags": []},
            "commentFields": [],
        }
        search_text = json.dumps(
            {
                "schemaVersion": "cjdoc.search-index/12",
                "profile": "bounded-static",
                "contract": {"version": "cjdoc.search-contract/3"},
                "projectionId": "fixture-projection",
                "scope": {
                    "snapshotId": "fixture-snapshot",
                    "sourceSnapshotId": "fixture-source-snapshot",
                    "publicationRevision": "",
                    "project": "Fixture",
                    "language": "en",
                    "audience": "external",
                    "cfgProfile": "",
                    "apiCollectionState": "resolved",
                },
                "coverage": {
                    "profile": "bounded-static",
                    "projectionId": "fixture-projection",
                    "bodyTextLimit": 2000,
                    "bodyComplete": True,
                    "truncatedEntries": 0,
                },
                "modules": [{
                    "moduleId": "fixture-module",
                    "moduleName": "Fixture",
                    "documentSet": None,
                    "dependency": None,
                    "dependencyInstanceState": "not_applicable",
                }],
                "tags": [],
                "commentFields": [],
                "entries": [entry],
            },
            separators=(",", ":"),
        )
        (root / "search-index.json").write_text(
            search_text + "\n", encoding="utf-8", newline="\n"
        )
        signature_text = json.dumps({canonical_id: "func example(String)"}, separators=(",", ":"))
        (root / "search-index.js").write_text(
            "globalThis.__CJDOC_SEARCH_INDEX__ = " + search_text
            + ";\nglobalThis.__CJDOC_SEARCH_SIGNATURES__ = " + signature_text + ";\n",
            encoding="utf-8", newline="\n",
        )
        sidebar = {
            "version": 3,
            "packages": [{
                "id": "index.html", "label": "Fixture", "href": "index.html",
                "types": [canonical_id],
            }],
            "types": {canonical_id: {
                "label": "example", "kind": "function", "kindLabel": "function",
                "href": declaration_path, "members": [canonical_id + ":member"],
            }},
            "members": {canonical_id + ":member": {
                "label": "example()", "kind": "function", "kindLabel": "function",
                "anchor": "top", "ownerId": None,
            }},
        }
        (root / "sidebar-index.js").write_text(
            "globalThis.__CJDOC_SIDEBAR_INDEX__=" + json.dumps(sidebar) + ";\n",
            encoding="utf-8", newline="\n",
        )

    def validate(self, root: Path) -> subprocess.CompletedProcess[str]:
        return subprocess.run(
            [sys.executable, str(SCRIPT), str(root)],
            check=False,
            capture_output=True,
            text=True,
        )

    def rewrite_search(self, root: Path, search: dict) -> None:
        search_text = json.dumps(search, separators=(",", ":"))
        (root / "search-index.json").write_text(
            search_text + "\n", encoding="utf-8", newline="\n"
        )
        signatures = {
            entry["canonicalId"]: "func example(String)" for entry in search["entries"]
        }
        signature_text = json.dumps(signatures, separators=(",", ":"))
        (root / "search-index.js").write_text(
            "globalThis.__CJDOC_SEARCH_INDEX__ = " + search_text
            + ";\nglobalThis.__CJDOC_SEARCH_SIGNATURES__ = " + signature_text + ";\n",
            encoding="utf-8", newline="\n",
        )


    def write_package_pair(self, root: Path) -> tuple[Path, Path]:
        """Write the readable package page and its compatibility body."""
        directory = root / "packages" / "fixture"
        directory.mkdir(parents=True)
        identity = "package:fixture:example"
        symbol = "cjdoc:v2:fixture:example"
        anchor = "symbol-" + symbol.encode("utf-8").hex()
        head = (
            "<!doctype html><html lang=\"en\"><head>"
            f'<meta http-equiv="Content-Security-Policy" content="{CSP}">'
            "<title>Package example</title>"
        )
        shell = (
            '<header><button type="button" data-cjdoc-search-trigger'
            ' data-cjdoc-root-prefix="../../" aria-haspopup="dialog"'
            ' aria-expanded="false" hidden></button>'
            '<button type="button" data-cjdoc-theme-toggle aria-haspopup="dialog"'
            ' aria-expanded="false" hidden></button></header>'
        )
        table = (
            '<section class="cj-decl-group"><h2 id="declarations"'
            ' data-cjdoc-toc-role="group">Functions (1)</h2>'
            '<table><tbody><tr class="cj-decl-table__row" id="' + anchor + '"'
            ' data-cjdoc-member data-member-symbol-id="' + symbol + '"'
            ' data-member-name="example" data-member-kind="function">'
            '<td><a class="cj-decl-table__link" data-cjdoc-api-link'
            ' href="../../index.html"><code>example()</code></a>'
            '</td></tr></tbody></table></section>'
        )
        canonical = directory / "index.html"
        canonical.write_text(
            head
            + '<link rel="canonical" href="../fixture/">'
            + '<script src="../../theme-bootstrap.js"></script>'
            + '<script defer src="../../search-index.js"></script>'
            + '<script defer src="../../sidebar-index.js"></script>'
            + '<script defer src="../../search.js"></script></head>'
            + '<body data-cjdoc-route="api" data-cjdoc-page="package"'
            f' data-cjdoc-page-id="{identity}">' + shell
            + '<main id="cjdoc-main"><h1>Package example</h1>' + table + '</main></body></html>',
            encoding="utf-8", newline="\n",
        )
        alias = root / "packages" / "package-fixture.html"
        alias_shell = shell.replace('data-cjdoc-root-prefix="../../"',
                                    'data-cjdoc-root-prefix="../"')
        alias.write_text(
            head
            + '<link rel="canonical" href="fixture/">'
            + '<script src="../theme-bootstrap.js"></script>'
            + '<script defer src="../symbol-alias.js"></script>'
            + '<script defer src="../search-index.js"></script>'
            + '<script defer src="../sidebar-index.js"></script>'
            + '<script defer src="../search.js"></script></head>'
            + '<body data-cjdoc-route="package-alias" data-cjdoc-page="package"'
            f' data-cjdoc-package-alias-for="{identity}">' + alias_shell
            + '<main id="cjdoc-main"><h1>Package example</h1>'
            + '<p><a data-cjdoc-alias-target href="fixture/index.html">Canonical</a></p>'
            + table.replace('href="../../', 'href="../').replace('src="../../', 'src="../')
            + '</main></body></html>',
            encoding="utf-8", newline="\n",
        )
        return canonical, alias

    def test_discovery_rejects_missing_links_aliases_and_nonpages(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            self.write_site(root)
            self.write_package_pair(root)
            declaration = root / "Fixture/example/index.html"
            declaration.write_text(declaration.read_text(encoding="utf-8").replace(
                "</head>", '<link rel="canonical" href="../../Fixture/example/"></head>'), encoding="utf-8")
            (root / "agent/manifest.json").write_text(json.dumps({
                "fullReference": None,
                "representations": [{"kind": "package", "html": "packages/fixture/index.html"}],
            }), encoding="utf-8")
            llms = root / "llms.txt"
            directory_text = (llms.read_text(encoding="utf-8") +
                              "\n## API packages\n\n- [Fixture](<packages/fixture/index.html>)\n")
            llms.write_text(directory_text, encoding="utf-8", newline="\n")
            sitemap = root / "sitemap.xml"
            prefix = "https://docs.example.test/lib/"
            xml = ('<urlset xmlns="http://www.sitemaps.org/schemas/sitemap/0.9">' +
                   "".join(f"<url><loc>{prefix}{route}</loc></url>"
                           for route in ("Fixture/example/", "index.html", "packages/fixture/")) +
                   "</urlset>")
            sitemap.write_text(xml, encoding="utf-8")
            result = self.validate(root)
            self.assertEqual(result.returncode, 0, result.stderr)
            for replacement in ("packages/package-fixture.html", "search-index.json", "index.html",
                                "../outside", "missing.html", "https://other.example.test/"):
                with self.subTest(replacement=replacement):
                    url = replacement if "://" in replacement else prefix + replacement
                    sitemap.write_text(xml.replace(prefix + "packages/fixture/", url), encoding="utf-8")
                    self.assertIn("sitemap.xml", self.validate(root).stderr)
            sitemap.write_text(xml, encoding="utf-8")
            for link in ("- [Manifest](agent/manifest.json)\n", "- [Fixture](<packages/fixture/index.html>)\n"):
                llms.write_text(directory_text.replace(link, ""), encoding="utf-8", newline="\n")
                self.assertIn("llms.txt", self.validate(root).stderr)

    def test_accepts_bound_package_compatibility_body(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            self.write_site(root)
            canonical, alias = self.write_package_pair(root)
            result = self.validate(root)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertIn("1 package pages, 1 compatibility aliases", result.stdout)

    def test_reused_dependency_package_keeps_its_own_compatibility_body(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            self.write_site(root)
            mounts = [root / "dependencies" / instance for instance in ("first", "second")]
            for mount in mounts:
                mount.mkdir(parents=True)
                self.write_site(mount)
                self.write_package_pair(mount)

            result = self.validate(root)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertIn("2 package pages, 2 compatibility aliases", result.stdout)

            alias = mounts[0] / "packages" / "package-fixture.html"
            alias.write_text(
                alias.read_text(encoding="utf-8").replace(
                    'data-cjdoc-alias-target href="fixture/index.html"',
                    'data-cjdoc-alias-target href="../../second/packages/fixture/index.html"'),
                encoding="utf-8",
            )
            result = self.validate(root)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("package alias target does not name its canonical body", result.stderr)

    def test_rejects_package_without_compatibility_body(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            self.write_site(root)
            _, alias = self.write_package_pair(root)
            alias.unlink()
            result = self.validate(root)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("canonical package page has no compatibility body", result.stderr)

    def test_rejects_package_rows_without_anchors_even_if_bodies_match(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            self.write_site(root)
            anchor = "symbol-" + b"cjdoc:v2:fixture:example".hex()
            for page in self.write_package_pair(root):
                page.write_text(page.read_text(encoding="utf-8").replace(f' id="{anchor}"', ""),
                                encoding="utf-8")
            result = self.validate(root)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("package declaration row must publish its SymbolId and stable anchor", result.stderr)

    def test_rejects_package_alias_that_claims_generated_identity(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            self.write_site(root)
            _, alias = self.write_package_pair(root)
            alias.write_text(
                alias.read_text(encoding="utf-8").replace(
                    'data-cjdoc-package-alias-for="package:fixture:example"',
                    'data-cjdoc-package-alias-for="package:fixture:example"'
                    ' data-cjdoc-page-id="package:fixture:example"'),
                encoding="utf-8",
            )
            result = self.validate(root)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("must not carry generated page or symbol identity", result.stderr)

    def test_rejects_package_alias_without_shared_alias_script(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            self.write_site(root)
            _, alias = self.write_package_pair(root)
            alias.write_text(
                alias.read_text(encoding="utf-8").replace(
                    '<script defer src="../symbol-alias.js"></script>', ""),
                encoding="utf-8",
            )
            result = self.validate(root)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("exact canonical script references", result.stderr)

    def test_rejects_package_alias_targeting_another_page(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            self.write_site(root)
            _, alias = self.write_package_pair(root)
            alias.write_text(
                alias.read_text(encoding="utf-8").replace(
                    'data-cjdoc-alias-target href="fixture/index.html"',
                    'data-cjdoc-alias-target href="../index.html"'),
                encoding="utf-8",
            )
            result = self.validate(root)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("package alias target does not name its canonical body", result.stderr)

    def test_rejects_package_alias_that_drops_declarations(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            self.write_site(root)
            _, alias = self.write_package_pair(root)
            symbol = "cjdoc:v2:fixture:example"
            anchor = "symbol-" + symbol.encode("utf-8").hex()
            alias.write_text(
                alias.read_text(encoding="utf-8").replace(
                    'id="' + anchor + '"', 'id="symbol-other"'),
                encoding="utf-8",
            )
            result = self.validate(root)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("must render every canonical declaration", result.stderr)

    def test_rejects_package_page_that_links_a_directory(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            self.write_site(root)
            canonical, _ = self.write_package_pair(root)
            canonical.write_text(
                canonical.read_text(encoding="utf-8").replace(
                    'href="../../index.html"',
                    'href="../../Fixture/"'),
                encoding="utf-8",
            )
            result = self.validate(root)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("must address a generated file", result.stderr)

    def test_rejects_member_owner_that_is_not_a_published_type(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            self.write_site(root)
            source = root / "sidebar-index.js"
            prefix = "globalThis.__CJDOC_SIDEBAR_INDEX__="
            sidebar = json.loads(source.read_text(encoding="utf-8")[len(prefix):-2])
            sidebar["members"]["cjdoc:v2:fixture:example:member"]["ownerId"] = "cjdoc:v2:absent"
            source.write_text(prefix + json.dumps(sidebar) + ";\n", encoding="utf-8")
            result = self.validate(root)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("member owner must name a published type", result.stderr)

    def test_accepts_well_formed_external_script_site(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            self.write_site(root)
            result = self.validate(root)
            self.assertEqual(result.returncode, 0, result.stderr)

    def test_rejects_local_paths_and_identifies_the_page(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            self.write_site(root)
            page = root / "Fixture/example/index.html"
            original = page.read_text(encoding="utf-8")
            for path in ("/home/example/cjdoc", "/tmp/cjdoc", "/Users/example/cjdoc",
                         "/root/checkout/api.cj", "/var/lib/build/api.cj", "//root/checkout", "//var/lib/build",
                         "file:///root/build", "file:///var/lib/build", "/va<em>r</em>/lib/build",
                         "&#47;root&#47;checkout", "https://example.test/?src=%2Fvar%2Flib%2Fbuild",
                         r"C:\Users\example-user\project", r"source:C:\Users\example-user\project",
                         r"C:\Users\RUNNER~1\cjdoc", r"D:\users\EXAMPL~1\project",
                         r"C:\Users\runneradmin\cjdoc", r"C:\Users.\example-user\project",
                         r"D:\work\..\USERS.\example-user\file", "C:/Users./example-user/project",
                         "https://example.test/?source=C%3A%5CUsers.%5Cexample-user%5Cfile",
                         r"C:\Windows\..\Users\example-user\project", "D:/Box/A/../../users/example/build",
                         r"C:\Users\example-user\..\..\assets\image.png",
                         r"C:\Other\..\Users\example\..\..\assets\file",
                         "D:/Users/<em>example</em>/../../assets/manual",
                         "<p>Output<code>&#47;ho</code>me/example/src.cj</p>",
                         r"C:\assets D:\Users\example-user\project", r"C:/Program Files/assets D:\x\..\Users\example",
                         r"C:\assets '/home/example'", r"C:\assets [/home/example]", r"C:\assets “/var/build”",
                         r"C:\assets;OUT=/home/example",
                         r'"C:\Work - Copy\..\Users\example"', r"'C:\Work -Data=stage\..\Users\example'",
                         "<code>build C:/assets --out=/home/example</code>", "C:/assets OUT=/var/build",
                         "<code>gcc C:/assets -I/home/example -L/var/lib</code>",
                         "<code>gcc C:/assets -I'/home/example'</code>", "C:/assets -isystem‘/var/build’",
                         r"'C:\O'Brien\..\Users\example'",
                         r"C:\assets -ID:\Users\example\include", r"https://example.test/guide/C:\data\..\Users\example",
                         r"C:\Program Files\..\Users\example-user\project", "C:/./Users/example/dir",
                         "D:/../../Us<em>ers</em>/example/build", "C:/assets /var/build",
                         r"cl /IC:\other\..\USERS\example\include",
                         r"<code>cl /IC:\Users\example-user\include</code>",
                         r"<code>cl /IC<em>:</em>&#92;Users&#92;example-user&#92;include</code>",
                         r"cl /FoD:\Users\example-user\build", r"gcc -IX:\users\example-user\include",
                         "cl /IC:/Users/example-user/include", "cl /FoD<em>:</em>/users/example-user/build",
                         r'<code>cl "/IC:\Users\Example User\include"</code>',
                         r"<code>gcc '-ID:\Users\Example User\include'</code>",
                         "cl &quot;/IC<em>:</em>&#92;Users&#92;Example User&#92;include&quot;",
                         r"<code>gcc -<em>L</em>d:&#92;Us<strong>er</strong>s&#92;example-user</code>",
                         r"C:\\Users\example-user\project", r"d:/\uSeRs/example-user/project",
                         r"X:\\/USERS\\example-user", "D:&#92;<em>&#92;users</em>/example-user",
                         "https://example.test/?src=C%3A%5C%5CUsers%5Cexample-user",
                         r"位于C:\Users\example-user\project", "位置d:/users/EXAMPL~1/project",
                         "source:d:/users/EXAMPL~1/project", r"Path...C:\Users\example-user\project",
                         "C:&#92;Users&#92;example-user&#92;project",
                         "&#67;&colon;&bsol;Users&bsol;example-user&bsol;project",
                         "file:&sol;&sol;&sol;d:&sol;users&sol;example-user&sol;project",
                         "&#x2f;home&#x2f;example-user&#x2f;project",
                         "Path-d:/users/example-user/project",
                         "位置：d:/users/example-user/project",
                         "file:///C:/users/example-user/project",
                         "/C:/Users/example-user/project", "&#47;d:/users/example-user/project",
                         "///C:/Users/example-user/project",
                         "FILE://localhost/d:/users/example-user/project",
                         "file:&#47;&#47;&#47;home&#47;example-user&#47;project",
                         "https://example.test/guide?source=&#47;home&#47;example-user&#47;project",
                         "https://example.test/guide#source=&#47;Users&#47;example-user&#47;project",
                         "file:/d:/users/example-user/project",
                         "https://example.test/guide-d:/users/reference, Path-d:/users/example-user/project",
                         "https://example.test/guide?source=d:/users/example-user/project",
                         "https://example.test/guide#source=d:/users/example-user/project",
                         "https://example.test/alice's-guide?source=/home/example/project",
                         "https://example.test/alice's-guide#source=C:/users/example/project",
                         "'https://example.test/guide'/home/example/project",
                         "'https://example.test/alice's-guide'/home/example/project",
                         "'https://example.test/guide'/home/example's-guide",
                         "'https://example.test/guide'C:/Users/example-user's-guide",
                         "'https://example.test/guide'file:/home/example/project",
                         "'https://example.test/guide'FILE://localhost/tmp/example/project",
                         "'https://example.test/guide'custom:/home/example/project",
                         "'https://example.test/guide'notes/home/example/project",
                         "'https://example.test/alice's-guide?topic=reader's&amp;source=%2Ftmp%2Fexample%2Fproject'",
                         r"https://example.test/guide-d:\users\example-user\project",
                         r"https://example.test/guide/C:\Users\example-user\project",
                         "See [https://example.test/guide]/home/example-user/project",
                         "See [https://example.test]/tmp/example-user/project",
                         "(https://docs.example.test/manual)/home/example-user/project",
                         "参考（https://docs.example.test/guide）/home/example-user/project",
                         "参考【https://docs.example.test/guide】/Users/example-user/project",
                         r"参考（\\files.example.test\share/Users/manual）/tmp/example-user",
                         "{https://docs.example.test/manual}/tmp/example-user/project",
                         "[https://[2001:db8::1]:8443/Users/manual]/home/example-user/project",
                         r"[\\files.example.test\share/Users/manual]/home/example-user/project",
                         r"\\files.example.test\share\C:\Users\example-user\project",
                         r"\\localhost/share\docs/Users/example-user",
                         r"\\files.example.test\Team Share /Users/example-user/project",
                         r"\\files.example.test\share\Team Folder /Users/example-user/project",
                         r"\\files.example.test\share\O'Brien '/Users/example-user/project'",
                         r"'\\files.example.test\share\O'Brien/Users/manual'/home/example-user/project",
                         r"‘\\files.example.test\share\O'Brien/Users/manual’/tmp/example-user",
                         r"\\files.example.test\O'Brien\docs/Users/manual?source=%2Fhome%2Fexample-user",
                         r"\\files.example.test\share\Team Folder C:\Users\example-user",
                         r"[\\files.example.test\Team Share/Users/manual]/home/example-user/project",
                         "//home/share/folder",
                         "//Users/example-user/project"):
                with self.subTest(path=path):
                    page.write_text(original.replace("</main>", f"<p>{path}</p></main>"), encoding="utf-8")
                    result = self.validate(root)
                    self.assertNotEqual(result.returncode, 0)
                    self.assertIn("absolute filesystem path leaked", result.stderr)
                    self.assertIn(str(page.relative_to(root)), result.stderr)
            # An ordinary UNC share is the comparison, not a host profile path.
            for reference in (r"C:\assets\image.png", r"\\example.test\share\docs\intro.cj",
                              r"C:\UsersGuide.\example\file", "https://example.test/C:/Users./manual",
                              r"cl /IC:\assets\include", "https://example.test/IC:/Users/manual",
                              "C:/assets/home/manual.png", "C:/assets/var/manual.png",
                              "C:/Program Files/var/manual.png", r"C:\Program Files\assets/home/manual.txt",
                              r"C:\assets D:\public\Users\manual", "C:/Program Files/assets D:/data/var/manual",
                              "<code>build C:/assets --out=docs/home/manual</code>",
                              '"C:/Work -Data/var/manual.txt"', "'C:/Work -I/var/manual.txt'",
                              "gcc C:/assets -I'../guide/var/manual'", r"'C:\O'Brien\..\assets\project'",
                              "C:/User Data/../assets/home/file", "D:/Windows/../UsersGuide/home/ref",
                              "C:/Users/../assets/home/file", "https://example.test/C:/Windows/../Users/example",
                              "https://example.test/guide/C:/Users/example/../../assets/image.png",
                              "C:/Users/./../assets/image.png",
                              "D:/assets/Users/manual.html", r"D:\assets/root/info.txt",
                              r'cl "/IC:\assets\My Library\include"', '"https://example.test/IC:/Users/manual"',
                              r"\\files.example.test\share\Users\manual",
                              r"\\home\share/Users/manual",
                              r"//home\share/Users/manual",
                              "//files.example.test/share/Users/manual",
                              "//build_server/share/Users/manual",
                              r"\\files.example.test\share/Users/manual",
                              r"\\files.example.test\Team Share/Users/manual",
                              r"\\files.example.test\share\O'Brien/Users/manual",
                              r"\\files.example.test\O&apos;Brien Share/home/manual",
                              r"Read '\\files.example.test\share\O'Brien/Users/manual' for details.",
                              r"‘\\files.example.test\share\O'Brien/tmp/manual’",
                              r"//files.example.test/O'Brien/Team Folder/Users/manual",
                              r"file://files.example.test/O'Brien/Users/manual",
                              r"<code>\\files.example.test\share\Team Folder/Users/manual</code>",
                              r"\\files.example.test\Team Share\Nested Folder/Other Folder/Users/manual",
                              "//files.example.test/share/Team Folder/home/manual",
                              r"//files.example.test\Team  Share/Users/manual",
                              r"//files.example.test/share\docs/Users/manual",
                              "[https://example.test/guide/home/manual]",
                              "(https://docs.example.test/guide(detail)/home/manual)",
                              "参考（https://docs.example.test/guide（详情）/home/manual）",
                              "参考【https://docs.example.test/guide/Users/manual】",
                              r"参考（\\files.example.test\share/Users/manual）",
                              "{https://docs.example.test/guide{detail}/home/manual}",
                              "[https://[2001:db8::1]:8443/Users/manual]",
                              "[https://example.test/guide[detail]/home/manual]",
                              r"[\\files.example.test\share/Users/manual]",
                              "https://example.test/guide/C:/Users/manual",
                              "https://example.test/C:/Users/manual", "guide/C:/Users/manual",
                              "https://example.test/d:/users/", "https://example.test/guide-d:/users/reference",
                              "链接：https://example.test/guide-d:/users/reference",
                              "https://example.test/guide-C:&#47;users&#47;reference",
                              "See https://example.test&#47;home&#47;guide",
                              "See https://example.test/Users/guide or https://example.test/tmp/guide",
                              "https://example.test/root/docs", "https://example.test/var/reference",
                              r"\\files.example.test\share/root/docs", "//files.example.test/share/var/reference",
                              "https://example.test/alice's-guide/home/manual",
                              "https://example.test/alice&apos;s-guide-C:/users/reference",
                              "'https://example.test/guide/home/manual'",
                              "'https://reader's-id@example.test/home/manual'",
                              "'https://example.test/alice's-guide/home/manual'",
                              "'https://example.test/alice&apos;s-guide&#47;home&#47;manual'",
                              "'https://example.test/alice's-guide/home/manual?topic=reader's-guide'",
                              "'https://example.test/alice's-guide'https://example.test/home/manual",
                              "'https://example.test/alice&apos;s-guide/home/manual'",
                              "'https://example.test/alice&apos;s-guide-C:/users/reference'",
                              "'https://example.test/alice'/home/manual'",
                              "Read 'https://example.test/alice&apos;/home/manual', then continue.",
                              "The URL 'https://example.test/alice'/home/manual' is public.",
                              "The URL 'https://example.test/alice'/D:/Users/manual' is public.",
                              "<code>C:&amp;#92;Users&amp;#92;example-user</code>",
                              "https://example.test/guide-C:/uSeRs/reference",
                              "guide/ref-C:/users/reference", "(guide/ref-C:/users/reference)",
                              "../guide-d:/users/example", "/guide-d:/users/reference", "../d:/users/example",
                              "file:///usr/share/doc", r"wordC:\Users\example-user\project"):
                with self.subTest(reference=reference):
                    page.write_text(original.replace("</main>", f"<p>{reference}</p></main>"), encoding="utf-8")
                    result = self.validate(root)
                    self.assertEqual(result.returncode, 0, result.stderr)

            for title, should_reject in (
                ("Notes: C:&#x5c;Users&#x5c;example-user&#x5c;project", True),
                ("C:/Program Files/var/manual.png", False),
                (r"D:\Program Files\..\Users\example\work", True),
                ("https://example.test/guide-C:&sol;users&sol;reference", False),
                ("https://example.test/alice&apos;s-guide/Users/manual", False),
                (r"\\files.example.test\share\O&apos;Brien/Users/manual", False),
                (r"'\\files.example.test\share\O'Brien'/tmp/example-user", True),
            ):
                with self.subTest(title=title):
                    page.write_text(original.replace("</main>", f'<p title="{title}">Readme</p></main>'),
                                    encoding="utf-8")
                    result = self.validate(root)
                    if should_reject:
                        self.assertNotEqual(result.returncode, 0)
                        self.assertIn("absolute filesystem path leaked", result.stderr)
                        self.assertIn(str(page.relative_to(root)), result.stderr)
                    else:
                        self.assertEqual(result.returncode, 0, result.stderr)

    def test_windows_profile_normalization_keeps_filename_punctuation(self) -> None:
        from html import escape
        from urllib.parse import quote

        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            self.write_site(root)
            page = root / "index.html"
            original = page.read_text(encoding="utf-8")
            for name in ("R&D", "Work, Inc", "O'Brien", "a;b", "a=b", "a#b", "C#", "End,", "End;",
                         "Work - Copy", "Work - Interim Files"):
                for value, reject in ((f"C:/{name}/var/manual.txt", False),
                                      (f"C:\\{name}\\..\\Users\\example\\api.cj", True)):
                    for markup in (f"<p>{escape(value)}</p>",
                                   f'<a href="https://example.test/?source={quote(value, safe="")}">Guide</a>',
                                   f'<code>https://example.test/#source={quote(value, safe="")}</code>'):
                        with self.subTest(markup=markup):
                            page.write_text(original.replace("</main>", markup + "</main>"), encoding="utf-8")
                            result = self.validate(root)
                            self.assertEqual(result.returncode, int(reject), result.stderr)
                            if reject:
                                self.assertIn("absolute filesystem path leaked into index.html", result.stderr)

    def test_file_uri_paths_are_decoded_once_without_reinterpreting_web_paths(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            self.write_site(root)
            page = root / "Fixture/example/index.html"
            original = page.read_text(encoding="utf-8")
            for url, local in (
                ("file:///%68ome/example-user/cjdoc", True),
                ("file&#58;///%55sers/example-user/cjdoc?view=1", True),
                ("FILE://localhost/%74mp/example-user#part", True),
                ("file:///D:/%75sers/example-user", True),
                ("file:///C%3A%5CUsers%5Cexample-user", True),
                ("file:///C%3A%5C%5Cusers%5Cexample-user", True),
                ("https://docs.example.test/D://Users/manual", False),
                ("https://docs.example.test/C%3A%5C%5CUsers%5Cmanual", False),
                ("file:%2Fhome%2Fexample-user", True),
                ("file:///usr/share/doc?source=%2Fhome%2Fexample-user", True),
                ("file:///%2568ome/example-user", False),
                ("file:///usr/share/doc?source=%252Fhome%252Fexample-user", False),
                ("file://home/share/manual", False),
                ("file://tmp/share", False),
                ("FILE://Users/share/guide", False),
                ("file://root/share/Users/manual", False),
                ("file://var/share/%68ome/manual", False),
                ("file://home/share/manual?source=%2Fhome%2Fexample", True),
                ("file://localhost/home/example", True),
                ("file:///home/example", True),
                ("//home/example/project", True),
                ("file://files.example.test/share/%55sers/manual", False),
                ("file://files.example.test/share/Users/manual", False),
                ("https://docs.example.test/%68ome/manual", False),
                ("https://docs.example.test/docs/file:///%68ome/manual", False),
                ("https://docs.example.test/guide/C%3A%2FUsers%2Fmanual", False),
            ):
                for markup in (f'<blockquote cite="{url}">Guide</blockquote>', f"<p>See <code>{url}</code></p>",
                               f"<code>{url}</code>"):
                    with self.subTest(markup=markup):
                        page.write_text(original.replace("</main>", markup + "</main>"), encoding="utf-8")
                        result = self.validate(root)
                        self.assertEqual(result.returncode, int(local), result.stderr)
                        if local:
                            self.assertIn("absolute filesystem path leaked", result.stderr)
                            self.assertIn(str(page.relative_to(root)), result.stderr)

    def test_query_and_fragment_paths_are_checked_after_one_url_decode(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            self.write_site(root)
            page = root / "Fixture/example/index.html"
            original = page.read_text(encoding="utf-8")
            for href, should_reject in (
                ("https://example.test/guide?source=C%3A%5CUsers%5Cexample%5Cproject", True),
                ("https://example.test/?file=%2FC%3A%2FUsers%2Fexample-user", True),
                ("https://example.test/?source=%5B%2Fhome%2Fexample-user%2Fproject%5D", True),
                ("https://example.test/?source=%28%2Fhome%2Fexample-user%2Fproject%29", True),
                ("https://example.test/#source=%7B%2Ftmp%2Fexample-user%7D", True),
                ("https://example.test/#source=from%3D%5B%2FC%3A%2FUsers%2Fexample-user%5D", True),
                ("https://example.test/?source=from%3D%5B%2Fhome%2Fexample-user%5D", True),
                ("https://example.test/?source=prefix%2Ffile%3D%28%2FUsers%2Fexample-user%29", True),
                ("https://example.test/?source=“%2Fhome%2Fexample-user”", True),
                ("https://example.test/?source=%5Bhelp%2Fhome%2Fmanual%5D", False),
                ("https://example.test/#source=%28guide%2FUsers%2Fmanual%29", False),
                ("https://example.test/?source=%5Bhttps%3A%2F%2Fdocs.example.test%2Fhome%2Fmanual%5D", False),
                ("https://example.test/?source=guide%5Bdetail%5D%2Fhome%2Fmanual", False),
                ("https://example.test/?source=from+%2Fhome%2Fexample-user%2Fcheckout", True),
                ("https://example.test/?source=from+%2FC%3A%2FUsers%2Fexample-user", True),
                ("https://example.test/#source=from+%2Ftmp%2Fexample-user", True),
                ("https://example.test/?source=from%2B%2Fhome%2Fmanual", False),
                ("https://example.test/?source=from+help%2Fhome%2Fmanual", False),
                ("https://example.test/?next=https%3A%2F%2Fdocs.example.test%2Fdocs+%2Fhome%2Fmanual", False),
                ("https://example.test/view?file=.%2Fmanual%3B%2Fhome%2Fguide.html", False),
                ("https://example.test/view#file=../manual;/var/guide.html", False),
                ("https://example.test/view?file=manual%3Bname%3D%2Fhome%2Fexample", True),
                ("https://example.test/view?file=C%3A%2FProgram%20Files%2Fvar%2Fmanual.png", False),
                ("https://example.test/view?file=C%3A%2Fother%2F..%2Fusers%2Fexample", True),
                ("https://example.test/?next=https%3A%2F%2Fdocs.example.test%2Fguide%23section%2Fhome%2Fmanual", False),
                ("https://example.test/?next=https%3A%2F%2Fdocs.example.test%2Fguide%3Fsection%2Fvar%2Fmanual", False),
                ("https://example.test/?next=https%3A%2F%2Fdocs.example.test%2Fguide%23%2Fhome%2Fexample", True),
                ("https://example.test/?next=https%3A%2F%2Fdocs.example.test%2Fguide%3Ffile%3D%2Ftmp%2Fbuild", True),
                ("https://example.test/?next=https%3A%2F%2Fdocs.example.test%2Fguide%23%252Fhome%252Fexample", False),
                ("https://example.test/?next=https://docs.example.test/docs+/home/manual", False),
                ("https://example.test/docs/file:/C:/users/guide", False),
                ("https://example.test/docs/file&#58;/C:/users/guide", False),
                ("http://example.test/docs/FILE:///d:/Users/guide", False),
                ("https://example.test/docs/file://localhost/C:/Users/guide", False),
                ("https://example.test/?to=https%3A%2F%2Fdocs.example.test%2Ffile%3A%2FC%3A%2Fusers%2Fguide", False),
                ("https://example.test/docs/file:/C:/users/guide?source=file:/C:/users/example-user", True),
                ("https://example.test/docs/file:/C:/users/guide#source=file%3A%2F%2FC%3A%2Fusers%2Fexample-user", True),
                ("https://example.test/docs/file:/C:/users/guide?source=file&#58;/C:/Users/example-user", True),
                ("https://example.test/#file=/d:/users/example-user", True),
                ("https://example.test/?next=https%3A%2F%2Fdocs.example.test%2FC%3A%2FUsers%2Fmanual", False),
                ("https://example.test/#file=guide%2FC%3A%2FUsers%2Fmanual", False),
                ("https://example.test#source=%2Ftmp%2Fexample%2Fproject", True),
                ("https://example.test/guide#source=%2Fhome%2Fexample%2Fproject", True),
                ("https://example.test/?next=https://docs.example.test/intro&amp;source=/home/example/project", True),
                ("https://example.test/?next=https%3A%2F%2Fdocs.example.test%2Fintro"
                 "&amp;source=C%3A%5CUsers%5Cexample%5Cproject", True),
                ("https://example.test/#next=https://docs.example.test/intro&amp;source=%2Ftmp%2Fexample%2Fproject", True),
                ("https://reader's-id@example.test/home/manual?source=%2Ftmp%2Fexample%2Fproject", True),
                ("https://reader&apos;s-id@example.test/#source=C%3A%5CUsers%5Cexample%5Cproject", True),
                ("./index.html?source=%2Fhome%2Fexample%2Fproject", True),
                ("index.html?next=https://example.test/tmp/manual&amp;source=%2Fhome%2Fexample%2Fproject", True),
                ("?source=C%3A%5CUsers%5Cexample%5Cproject", True),
                ("#source=%2Ftmp%2Fexample%2Fproject", True),
                ("https://docs.example.test/view?file=help/home/index.html&amp;source=/home/example-user/project", True),
                ("https://docs.example.test/view?file=help%2Fhome%2Findex.html#source=%2Ftmp%2Fexample%2Fproject", True),
                ("https://docs.example.test/view?file=help/home/index.html", False),
                ("https://example.test/?next=file%3D%2Fhome%2Fexample-user", True),
                ("https://example.test/guide?mode=full;source=/home/example-user/project", True),
                ("https://example.test/?next=https%3A%2F%2Fdocs.example.test%2Fintro;source=%2Fhome%2Fexample", True),
                ("https://example.test/?next=https://docs.example.test/intro;source=C%3A%5CUsers%5Cexample", True),
                ("https://example.test/#next=https://docs.example.test/intro;source=%2Froot%2Fbuild", True),
                ("https://example.test/?next=https://docs.example.test/intro;source=docs/home/manual", False),
                ("https://example.test/?next=https://docs.example.test/intro;/home/manual", False),
                ("https://example.test/?next=https://docs.example.test/intro%3Bsource%3D%2Fhome%2Fmanual", False),
                ("https://example.test/guide?mode=./docs;source=/home/example", True),
                ("https://example.test/guide#mode=../docs;source=%2Froot%2Fbuild", True),
                ("https://example.test/guide?mode=./docs;source=help/home/manual", False),
                ("https://example.test/view?next=file%3Dhelp%2Fhome%2Fmanual", False),
                ("https://example.test/view?mode=full;file=help/home/manual", False),
                ("https://docs.example.test/view?file=help%2Fhome%2Findex.html", False),
                ("https://docs.example.test/view#file=help%2FUsers%2Findex.html", False),
                ("https://docs.example.test/view#file=help/tmp/index.html", False),
                ("https://example.test/guide?redirect=https%3A%2F%2Fexample.test%2Fhome%2Fguide", False),
                ("https://example.test/?next=https://docs.example.test/home/intro"
                 "&amp;see=https%3A%2F%2Fdocs.example.test%2FUsers%2Fmanual", False),
                ("https://reader's-id@example.test/home/manual", False),
                ("https://reader&apos;s-id@example.test/a;C:/users/public", False),
                ("https://reader%27s-id@example.test/Users/manual", False),
                ("https://example.test/a&amp;source=/home/remote/manual?view=1", False),
                ("https://example.test/encoded%2FUsers%2Fguide?name=public%20guide", False),
                ("https://example.test/guide?search=C%253A%255CUsers%255Cexample", False),
                ("./index.html?next=https%3A%2F%2Fexample.test%2Fhome%2Fmanual#document", False),
                ("?search=ho%23me%26project", False),
                ("#document", False),
            ):
                for markup in (f'<a href="{href}">Guide</a>', f"<code>{href}</code>"):
                    with self.subTest(reference=href, markup=markup):
                        link = f'<p id="document">{markup}</p>'
                        page.write_text(original.replace("</main>", link + "</main>"), encoding="utf-8")
                        result = self.validate(root)
                        self.assertEqual(result.returncode, int(should_reject), result.stderr)
                        if should_reject:
                            self.assertIn("absolute filesystem path leaked", result.stderr)
                            self.assertIn(str(page.relative_to(root)), result.stderr)
            for suffix, should_reject in (
                ("?source=&#32;%2Fhome%2Fexample%2Fproject", True),
                ("?source=&#160;C%3A%5CUsers%5Cexample%5Cproject", True),
                ("#source=&#32;%2Ftmp%2Fexample%2Fproject", True),
                ("?name=public&#32;guide&amp;source=%2Fhome%2Fexample%2Fproject", True),
                ("?source=&#32;https%3A%2F%2Fdocs.example.test%2Fhome%2Fguide", False),
            ):
                with self.subTest(attribute_suffix=suffix):
                    link = f'<p><a href="https://example.test/{suffix}">Guide</a></p>'
                    page.write_text(original.replace("</main>", link + "</main>"), encoding="utf-8")
                    result = self.validate(root)
                    self.assertEqual(result.returncode, int(should_reject), result.stderr)
                    if should_reject:
                        self.assertIn("absolute filesystem path leaked", result.stderr)
                        self.assertIn(str(page.relative_to(root)), result.stderr)

    def test_decoded_url_fields_bound_nested_links_without_decoding_again(self) -> None:
        from urllib.parse import quote

        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            self.write_site(root)
            page = root / "Fixture/example/index.html"
            original = page.read_text(encoding="utf-8")
            for tail, reject in (
                ("?next=https://cdn.test/a&source=/tmp/build/api.cj", True),
                ("?next=https://cdn.test/a;source=/tmp/build/api.cj", True),
                ("#next=https://cdn.test/a&mode=full;source=C:/Users/example/api.cj", True),
                ("?next=https://cdn.test/a#next=https://assets.test/b&source=/var/build", True),
                ("&source=/tmp/manual;file=/home/manual?mode=full", False),
                ("?next=https://cdn.test/a;/home/manual&source=docs/tmp/manual", False),
                ("#next=https://cdn.test/Users/manual;source=../guide/root/manual", False),
                ("?next=https://cdn.test/a&source=%2Ftmp%2Fbuild%2Fapi.cj", False),
            ):
                nested = quote("https://inner.test/doc" + tail, safe="")
                for markup in (f'<a href="https://example.test/?to={nested}">Guide</a>',
                               f"<code>https://example.test/#to={nested}</code>"):
                    with self.subTest(tail=tail, markup=markup):
                        page.write_text(original.replace("</main>", markup + "</main>"), encoding="utf-8")
                        result = self.validate(root)
                        self.assertEqual(result.returncode, int(reject), result.stderr)
                        if reject:
                            self.assertIn("absolute filesystem path leaked", result.stderr)
                            self.assertIn(str(page.relative_to(root)), result.stderr)

    def test_relative_uri_punctuation_does_not_start_a_filesystem_root(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            self.write_site(root)
            page = root / "index.html"
            original = page.read_text(encoding="utf-8")
            punctuation_cases = [";", ",", "=", "&", "(", "[", "'"]
            if sys.platform != "win32":
                punctuation_cases.extend(["/C:", "/local:"])
            for punctuation in punctuation_cases:
                for component in ("root", "var"):
                    path = f"manual{punctuation}/{component}/guide.txt"
                    (root / path).parent.mkdir(parents=True, exist_ok=True)
                    (root / path).write_text("Guide", encoding="utf-8")
                    uri = path.replace("&", "&amp;")
                    with self.subTest(path=path):
                        link = f'<a href="{uri}">{uri}</a>'
                        page.write_text(original.replace("</main>", link + "</main>"), encoding="utf-8")
                        result = self.validate(root)
                        self.assertEqual(result.returncode, 0, result.stderr)
            for directory in ("华为", "位于"):
                target = root / directory / "var/guide.txt"
                target.parent.mkdir(parents=True)
                target.write_text("Guide", encoding="utf-8")
            for markup, reject in (
                ("<p>See docs/var/guide.html for details.</p>", False),
                ('<p title="docs/var/guide.txt">Guide</p>', False),
                ('<p data-note="See docs/root/guide.txt for details.">Guide</p>', False),
                ("<!-- docs/var/guide.txt -->", False),
                ('<p title="docs/var/guide.txt /var/log/build.log">Guide</p>', True),
                ('<p data-note="src=/var/log/build.log">Guide</p>', True),
                ("<!-- docs/var/guide.txt /tmp/build.cj -->", True),
                ("<p>华为/var/guide.txt</p>", False),
                ('<a href="华为/var/guide.txt">华为/var/guide.txt 下载</a>', False),
                ('<a href="位于/var/guide.txt">位于/var/guide.txt 下载</a>', False),
                ('<a href="位于/var/guide.txt">位于/var/guide.txt <code>/tmp/file.cj</code></a>', True),
                ('<a href="华为/var/guide.txt">请打开/var/log/build.log</a>', True),
                ("<p>请打开/var/log/build.log</p>", True),
                ("<p>指南/var/reference.html</p>", False),
                ("<p>See 资料/<em>root</em>/guide.txt.</p>", False),
                ("<p>équipe/docs/var/guide</p>", False),
                ("<pre>PATH=./bin:/home/example/work/bin</pre>", True),
                ("<pre>PATH=./x:/home/example/work/bin</pre>", True),
                ('<pre>export PATH="./x:/home/example/bin"</pre>', True),
                ("<pre>PATH='../lib/y:/var/build'</pre>", True),
                ('<pre>PATH="./x:../lib/var/tools"</pre>', False),
                ("<p>./guide/C:/home/manual</p>", False),
                ("<code>guide/C:/home/manual</code>", False),
                ("<code>guide/C:/Users/manual</code>", False),
                ("<code>./bin:/home/example/work/bin</code>", True),
                ("<code>../bin:<em>/root</em>/tools</code>", True),
                ("<code>PATH=../bin:<em>/var</em>/build</code>", True),
                ("<code>PATH=./bin:../lib/var/tools</code>", False),
                ("<p>https://docs.example.test/docs:/home/manual</p>", False),
                ("<p>PATH=C:/assets/home/guide;D:/Users/example/work</p>", True),
                ('<a href="https://example.test/guide-file:/home/manual">'
                 'https://example.test/guide-<em>file:/home/manual</em></a>', False),
                ("<p>https://example.test/guide-<em>file:///var/manual</em></p>", False),
                ("<code>https://example.test/guide-<em>file:/Users/manual</em></code>", False),
                ('<a href="https://example.test/guide-">https://example.test/guide-</a>'
                 '<code>file:///home/example</code>', True),
                ('<a href="https://example.test/guide-">https://example.test/guide-</a>'
                 '<code>file://home/share/manual</code>', False),
                ("<p>C:/assets<em>/var/manual.png</em></p>", False),
                (r"<p>C:\assets<strong>/home/manual.png</strong></p>", False),
                ("<p>C:/assets<em>/../Users/example</em></p>", True),
                ("<p>C:/assets <em>/var/build</em></p>", True),
                ("<code>C:/assets</code><code>/var/build</code>", True),
                ("<p>See docs/<em>root</em>/guide.html after <a href=\"#top\">this</a>.</p>", False),
                ("<p>Read <a href=\"#top\">this</a> first, then api/v1/home/guide.txt.</p>", False),
                ("<p>See docs/var/guide.html?source=%2Froot%2Fsrc</p>", True),
                ("<p>See /var/guide.html for details.</p>", True),
                ("<p>位置：/root/build</p>", True),
                ("<p>位于/home/example/project</p>", True),
                ("<p>位于/home/example/project.cj</p>", True),
                ("<p>在/tmp/file.cj</p>", True),
                ("<p>文件位于/tmp/guide.html</p>", True),
                ("<p>复制到/root/docs/guide.md</p>", True),
                ("<p>See 资料/<em>root</em>/v1/guide.txt.</p>", False),
                ("<p>资料/root/v1/guide.txt</p>", False),
                ("<p>https://docs.example.test/位于/home/example/project.cj</p>", False),
                ("<p>文件在/Us<em>ers</em>/example/docs/guide.html</p>", True),
                ("<p>位于/var/lib/build.log</p>", True),
                ("<p>./指南/home/example/project.cj</p>", False),
                ("<p><code>资料/home/example/project.cj</code></p>", False),
                ("<p>https://docs.example.test/指南/home/example/project.cj</p>", False),
                ("<p>gcc -I/home/example/include demo.c</p>", True),
                ("<p>gcc <code>-L/var/lib</code> demo.c</p>", True),
                ("<p><code>clang -isystem/tmp/headers demo.c</code></p>", True),
                ("<p>See project-src/api/v1.2+extra/var/guide.html.</p>", False),
                ("<p>See <em>docs</em>/var/guide.html.</p>", False),
                ("<p>docs<em>&#47;home/guide.html</em></p>", False),
                ("<p>Read api/v1<strong>/var/guide</strong>.md here.</p>", False),
                ("<p>资料<span>/root/v1/guide.txt</span></p>", False),
                ("<p>See<code>/home/guide.html</code></p>", True),
                ('<p>See<a href="#top">/var/guide.html</a></p>', True),
                ("<p>位于<em>/home/guide.html</em></p>", True),
                ("<p>See ../..<em>/var/guide.txt</em></p>", False),
                ("<p>See .<strong>/root/guide.txt</strong></p>", False),
                ("<p>See ./docs<code>/home/guide.txt</code></p>", False),
                ("<p>../run;OUT=<em>/var/build</em></p>", True),
                ("<p>See x/docs<code>/var/build</code></p>", True),
                ("<p>See<code>/var/build</code></p>", True),
                ("<p>Read<strong>/ro</strong>ot/build</p>", True),
                ("<p>See <code>docs<em>/var/guide.html</em></code> now.</p>", False),
                ("<p>See docs/var/guide.html, then /home/example.</p>", True),
                ("<code>docs/var/guide.html</code>", False),
                ("<code>docs/root/guide.html</code>", False),
                ("<code>docs/<em>home</em>/guide.html</code>", False),
                ("https://docs.example.test/<code>api/v1</code>/home/manual", False),
                ("https://docs.example.test/<code>api/var/v1</code>/home/manual", False),
                ("<code>https://docs.example.test/<kbd>api/v1</kbd>/home/manual</code>", False),
                ("https://docs.example.test/<code>api/v1</code>/home/manual?src=%2Ftmp%2Fbuild", True),
                ("https://docs.example.test/<code>api/v1</code><code>/home/manual</code>", True),
                ("<code>docs/var/guide.html</code><code>/root/build</code>", True),
                ("<code>docs/root/guide.html?file=%2Fvar%2Fbuild</code>", True),
                ("<code>run;OUT=/var/build</code>", True),
                ("<code>file:///root/build</code>", True),
                ("<code>./docs/var/guide.html</code>", False),
                ("<code>../docs/root/guide.html</code>", False),
                ("<code>./manual;/home/guide.html</code>", False),
                ("<code>./run;OUT='/root/build'</code>", True),
                ("<code>../run;OUT=/home/example</code>", True),
                ("<code>./run;OUT=../docs/root/guide.html</code>", False),
                ("<code>['./docs','/root/build']</code>", True),
                ("<code>['../docs','/var/build']</code>", True),
                ("<code>['./docs','../docs/root/guide.html']</code>", False),
                ("<code>/var/guide.html</code>", True),
                ("<code>./docs/var/guide.html</code><code>/root/build</code>", True),
                ('<a href="manual;/var/guide.txt?src=%2Froot%2Fbuild">Guide</a>', True),
                ('<a href="manual;/var/guide.txt">/var/build</a>', True),
            ):
                with self.subTest(markup=markup):
                    page.write_text(original.replace("</main>", markup + "</main>"), encoding="utf-8")
                    result = self.validate(root)
                    self.assertEqual(result.returncode, int(reject), result.stderr)
                    if reject:
                        self.assertIn("absolute filesystem path leaked into index.html", result.stderr)

    def test_reader_routes_distinguish_root_members_from_local_paths(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            self.write_site(root)
            page = root / "index.html"
            original = page.read_text(encoding="utf-8")
            for attributes, reject in (
                ('data-cjdoc-copy-link="../../pkg/Config/root/index.html"', False),
                ('data-cjdoc-current-page="pkg/Config/root/index.html"', False),
                ('data-cjdoc-tree-key="packages/var/index.html" data-cjdoc-tree-item="package"', False),
                ('data-cjdoc-copy-link="/root/checkout"', True),
                ('data-cjdoc-copy-link="pkg/Config/root/index.html?src=%2Fvar%2Fbuild"', True),
                ('data-cjdoc-current-page="file:///var/build"', True),
                ('data-cjdoc-tree-item="package" data-cjdoc-tree-key="C:/Users/example-user"', True),
                ('data-cjdoc-tree-item="member" data-cjdoc-tree-key="note/root/checkout"', True),
            ):
                with self.subTest(attributes=attributes):
                    page.write_text(original.replace("</main>", f"<span {attributes}></span></main>"),
                                    encoding="utf-8")
                    result = self.validate(root)
                    self.assertEqual(result.returncode, int(reject), result.stderr)
                    if reject:
                        self.assertIn("absolute filesystem path leaked into index.html", result.stderr)

    def test_prose_delimiters_cannot_shorten_a_displayed_link(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            self.write_site(root)
            page = root / "index.html"
            original = page.read_text(encoding="utf-8")
            for opening, closing in (("(", ")"), ("[", "]"), ("‘", "’"), ("'", "'")):
                for suffix in ("/home/manual", "/var/manual", "/C:/Users/manual"):
                    url = f"https://docs.example.test/guide{closing}{suffix}"
                    link = f'{opening}<a href="{url}">{url}</a>{closing}'
                    for markup, reject in ((link, False), (link + "/root/build", True),
                                           (link.replace(suffix, suffix + "?src=%2Ftmp%2Fbuild"), True)):
                        with self.subTest(markup=markup):
                            page.write_text(original.replace("</main>", f"<p>{markup}</p></main>"), encoding="utf-8")
                            result = self.validate(root)
                            self.assertEqual(result.returncode, int(reject), result.stderr)
                            if reject:
                                self.assertIn("absolute filesystem path leaked into index.html", result.stderr)

    def test_link_labels_keep_uri_context_without_hiding_adjacent_paths(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            self.write_site(root)
            page = root / "index.html"
            original = page.read_text(encoding="utf-8")
            for name in ("docs/var/guide.txt", "docs/root/guide.txt", "docs/home/guide.txt", "me/var/guide.txt",
                         "docs/guide.txt", "localhost/home/guide.txt"):
                target = root / name
                target.parent.mkdir(parents=True, exist_ok=True)
                target.write_text("Guide", encoding="utf-8")
            link = '<a href="https://example.test/guide">Read https://example.test/guide</a>'
            for markup, reject in (
                (link + "<code>/home/example/project</code>", True),
                (link + "<code>C:/Users/example/project</code>", True),
                ('<a href="#top">top</a><code>D:/Windows/../UsersGuide/home/ref</code>', False),
                ('<a href="#top">top</a><code>D:/Windows/../Users/example/ref</code>', True),
                (link + "<span>/ro<em>ot</em>/checkout</span>", True),
                ("<code>docs/var/guide.html?file=C:/assets/image.png</code>", False),
                ("<code>docs/var/guide.html?file=C:/assets/image.png</code><code>/root/build</code>", True),
                ("<code>docs/var/guide.html#file=C:/assets/image.png</code><code>/root/build</code>", True),
                ("<samp>See <code>https://example.test/guide</code><code>C:/Users/example/project</code></samp>", True),
                ("<code>GET https://example.test/?src=C:</code><em>&#92;Users&#92;example</em>", True),
                ("<code>GET https://example.test/?src=C:</code><br><em>&#92;Users&#92;example</em>", False),
                ("<code>GET https://example.test/?src=%2Fho</code><em>me%2Fexample</em>", True),
                ("<code>GET https://example.test/?src=%2Fho</code><br><em>me%2Fexample</em>", False),
                ('<a href="docs/home/guide.txt?view=full">docs/home/guide.txt?view=full</a>', False),
                ('<a href="docs/home/guide.txt?view=full">docs/home/guide.txt?view=full</a>'
                 '<code>/home/example/project</code>', True),
                ('<a href="docs/var/guide.txt?view=full">docs/var/guide.txt?view=full</a>'
                 '<em>/va</em>r/example/project', True),
                ('<a href="index.html#top">index.html#top</a><code>/root/build</code>', True),
                (link + '<a href="docs/var/guide.txt">docs/var/guide.txt</a>', False),
                ('<a href="https://example.test/guide">Read <code>https://example.test</code>/home/doc</a>', False),
                ('<a href="docs/var/guide.txt">docs/var/guide.txt</a>', False),
                ('<a href="docs/var/guide.txt">Read docs/var/guide.txt.</a>', False),
                ('<a href="docs/var/guide.txt">See (docs/var/guide.txt).</a>', False),
                ('<a href="docs/root/guide.txt">参见《docs/<em>root</em>/guide.txt》。</a>', False),
                ('<a href="docs/var/guide.txt">/tmp/build Read docs/var/guide.txt.</a>', True),
                ('<a href="docs/var/guide.txt">Read docs/var/guide.txt.</a>/home/example', True),
                ('<a href="docs/var/guide.txt">Read /var/guide.txt.</a>', True),
                ('<a href="docs/var/guide.txt">docs/var/guide.txt</a><code>D:/users/example/project</code>', True),
                ('<a href="docs/guide.txt">Read docs/guide.txt</a><code>D:/users/example</code>', True),
                ('<a href="docs/guide.txt?view=full">Read docs/guide.txt?view=full</a><code>/home/example</code>', True),
                ('<a href="docs/root/guide.txt?next=https://example.test/guide">'
                 'Read docs/root/guide.txt?next=https://example.test/guide</a>', False),
                ('<a href="docs/var/guide.txt">/home/example docs/var/guide.txt</a>', True),
                ('<a href="localhost/home/guide.txt">localhost/home/guide.txt</a>', False),
                ('file://<a href="localhost/home/guide.txt">localhost/home/guide.txt</a>', True),
                ('<a href="https://example.test/redirect">Read <code>https://example.test/guide</code>'
                 '<code>D:/users/example/project</code></a>', True),
                ('See<a href="https://example.test/redirect"><em>https</em>://example.test/home/manual</a>', False),
                ('See<a href="https://example.test/redirect"><em>https</em>://example.test/?src=%2Fhome%2Fexample</a>', True),
                ('See<code>h<em>tt</em>ps://example.test/C:/Users/manual</code>', False),
                ('See<code>h<em>tt</em>ps://example.test/#src=%2Fvar%2Fbuild</code>', True),
                ('<a href="https://example.test"><code>https://example.test</code>?file=docs/home/guide.txt</a>', False),
                ('<a href="https://example.test/redirect"><code>https://example.test</code>'
                 '<code>#file=docs/var/guide.txt</code></a>', False),
                ('<a href="https://example.test"><code>https://example.test</code>?file=%2Fhome%2Fexample</a>', True),
                ('<a href="https://example.test"><code>https://example.test</code>?file=docs/home/guide.txt</a>'
                 '<code>/var/build</code>', True),
                ('<code>https://example.test</code>?file=docs<a href="#top">/home/example</a>', True),
                ('<code>GET https://example.test/?a=1</code>&amp;file=docs/home/manual', False),
                ('<code>GET https://example.test/?a=1</code>&amp;file=%2Fhome%2Fmanual', True),
                ('<code>GET https://example.test/?a=1</code>&amp;file=docs<a href="#top">/home/example</a>', True),
                ('<code>GET https://example.test/?a=1</code>&amp;file=docs/home/manual <code>/var/build</code>', True),
                ('<code>GET https://example.test/?file=</code><em>docs/home/manual</em>', False),
                ('<code>GET https://example.test/?file=</code><em>/home/manual</em>', True),
                ('<code>GET https://example.test/?file=do</code><em>cs/home/manual</em>', False),
                ('<code>GET https://example.test/?file=docs</code><em>%2Fhome%2Fmanual</em>', False),
                ('<code>GET https://example.test/?file=docs</code><em>/home/manual</em>', False),
                ('<code>GET https://example.test/?file=h</code><em>ttps%3A%2F%2Fexample.test%2Fvar%2Fmanual</em>', False),
                ('<code>GET https://example.test/?file=docs</code><code>/home/manual</code>', True),
                ('<code>https://example.test/</code><code>?file=docs</code><code>/home/manual</code>', True),
                ('<code>https://example.test/</code><code>?file=docs</code><em>/home/manual</em>', False),
                ('<code>https://example.test/</code><code>?file=docs</code><code></code><em>/home/manual</em>', False),
                ('<code>https://example.test/?file=docs</code><a href="#top"></a><em>/home/manual</em>', False),
                ('<code>https://example.test/?file=docs</code><samp hidden></samp><em>/home/manual</em>', False),
                ('<code>https://example.test/?file=docs</code><code><kbd></kbd>/home/manual</code>', True),
                ('<code>https://example.test/</code><em>?a=1</em><code>&amp;file=docs</code>'
                 '<code>/home/manual</code>', True),
                ('<a href="#top">返回</a> 参考（https://example.test/<code>guide</code>/home/manual）', False),
                ('<code>https://example.test/old</code> https://example.test/?file=<code>docs</code>/home/manual', False),
                ('<a href="#top">返回</a> https://example.test/?file=<code>/ho</code>me/manual', True),
                ('(<a href="https://example.test/C:/Users/manual">https://example.test/<em>C:</em>/Users/manual</a>)', False),
                ('‘<a href="https://example.test/C:/Users/manual">https://example.test/<em>C:</em>/Users/manual</a>’'
                 '<code>D:/users/example</code>', True),
                ('<a href="docs/root/guide.txt">docs/root/guide.txt</a><em>D:</em>/users/example', True),
                ('<a href="https://example.test/guide">Read <code>https://example.test/guide</code>'
                 '<code hidden>C:/Users/example/project</code></a>', True),
                ('<a href="https://example.test/guide">Read <code>https://example.test/guide</code>'
                 '<code>D:/users/example/project</code></a>', True),
                ('<a href="https://example.test/guide/home/manual">Read <code>https://example.test/guide</code>'
                 '<code>/home/manual</code></a>', False),
                ('<a href="https://example.test/guide">https://example.test/guide'
                 '<span hidden>/va<em>r</em>/build</span></a>', True),
                ('<a href="https://example.test/guide">https://example.test/guide'
                 '<span hidden>https://example.test/var/build</span></a>', False),
                ('<a href="docs/root/guide.txt">docs/<em>root</em>/guide.txt</a>', False),
                ('<a href="docs/var/guide.txt">/var/guide.txt</a>', True),
                ('<a href="docs/root/guide.txt">docs/root/guide.txt</a><code>/var/build</code>', True),
                ('/ho<a href="me/var/guide.txt">me/var/guide.txt</a>', True),
                ('参考（<code>https://example.test/?v=1</code>）/home/example/project', True),
                ('(<code>https://example.test/guide)/home/manual?name=docs</code>)/var/build', True),
                ('(<code>https://example.test/guide)/home/manual?name=docs</code>)', False),
            ):
                with self.subTest(markup=markup):
                    page.write_text(original.replace("</main>", f"<p>{markup}</p></main>"), encoding="utf-8")
                    result = self.validate(root)
                    self.assertEqual(result.returncode, int(reject), result.stderr)
                    if reject:
                        self.assertIn("absolute filesystem path leaked into index.html", result.stderr)

    def test_checks_joined_inline_path_text_without_crossing_rendered_breaks(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            self.write_site(root)
            page = root / "Fixture/example/index.html"
            original = page.read_text(encoding="utf-8")
            for markup, should_reject in (
                (r"<p><strong>C:</strong>\Users\example-user\project</p>", True),
                ("<p><code>C</code>:<wbr>&#92;Us<em>ers</em>&#92;example-user</p>", True),
                ("<p>Path<code>C:</code><code>&#92;Users&#92;example-user&#92;project</code></p>", True),
                ("<p>Path<strong>C:</strong><em>&#92;Users&#92;example-user</em></p>", True),
                ("<p><strong>Path</strong>C:<em>&#92;Users&#92;example-user</em></p>", True),
                ("<p>Path<span hidden>separator</span>C:<em>&#92;Users&#92;example-user</em></p>", True),
                ("<p>Path<code>C:</code><br><code>&#92;Users&#92;example-user</code></p>", False),
                ("<p>https://example.test/guide-<strong>C:</strong>/Users/manual</p>", False),
                ("<p>/<strong>ho</strong>me/example-user/project</p>", True),
                ('<p>&#47;ho<em>m</em><input type="hidden">e/example-user/project.cj</p>', True),
                ('<p>C:&#92;Us<input TYPE="HID&#68;EN"/>ers&#92;example-user</p>', True),
                ('<p>/ho<meta itemprop="name" content="note">me/example-user</p>', True),
                ('<p>/ho<datalist><option>other</option></datalist>me/example-user</p>', True),
                ('<p>C:&#92;<em>Us</em><noscript>offline</noscript>ers&#92;example-user</p>', True),
                ('<p>/ho<noscript><strong>offline</strong><br></noscript>me/example-user</p>', True),
                ('<noscript>/ho<span hidden>x</span>me/example-user</noscript>', True),
                ('<noscript>/ho<span hidden>x</span><br>me/example-user</noscript>', False),
                ('<p>/ho<noembed>offline</noembed>me/example-user</p>', True),
                ('<p>C:&#92;Us<template>unused</template>ers&#92;example-user</p>', True),
                ('<p>/ho<noframes>offline</noframes>me/example-user</p>', True),
                ('<p>/ho<noscript>offline</noscript><br>me/example-user</p>', False),
                ('<p>https://example.test/ho<noscript>offline</noscript>me/manual</p>', False),
                ('<p>https://example.test/<noscript>/home/example-user</noscript>guide</p>', True),
                ('<p>/ho<input type="text">me/example-user</p>', False),
                ('<p>/ho<input>me/example-user</p>', False),
                ('<p>https://example.test/ho<input type="hidden">me/manual</p>', False),
                ('<p><input type="hidden" value="/home/example-user/project"></p>', True),
                ("<p>C:<output>&#92;Users&#92;example-user&#92;project</output></p>", True),
                ("<p>C:<span hidden>separator</span>&#92;Users&#92;example-user&#92;project</p>", True),
                ("<p>C:<span hidden><em>separator</em></span><br hidden>&#92;Users&#92;example-user</p>", True),
                (r"<p hidden>C:\Users\example-user\project</p>", True),
                ("<p>C:<span>separator</span>&#92;Users&#92;example-user</p>", False),
                ("<p>C:<span hidden>separator</span><br>&#92;Users&#92;example-user</p>", False),
                ("<p>C:<span aria-hidden='true'>separator</span>&#92;Users&#92;example-user</p>", False),
                (r"<!-- C:\Users\example-user\project -->", True),
                ("<!-- /home/example-user/project -->", True),
                ("<!-- https://example.test/Users/manual -->", False),
                ("<p><strong>C:</strong><br>&#92;Users&#92;example-user</p>", False),
                ("<p><strong>C:</strong></p><p>&#92;Users&#92;example-user</p>", False),
                ("<p><strong>C:</strong>&amp;#92;Users&amp;#92;example-user</p>", False),
                ('<p><a href="https://example.test&#47;Users&#47;guide">Guide</a></p>', False),
                ('''<p><a href="https://docs'archive.example/home/manual">Guide</a></p>''', False),
                ("<p>'https://docs&apos;archive.example/Users/manual'</p>", False),
                ("<p>'https://example.test'/home/example-user/manual</p>", True),
                ("<p>“https://docs.example.test/guide”/home/example-user/project</p>", True),
                ("<p>参考（https://docs.example.test/guide）<code>/ho</code>me/example-user/project</p>", True),
                ("<p>参考《https://docs.example.test/guide》<em>C:</em>&#92;Users&#92;example-user</p>", True),
                ("<p>参考（https://docs.example.test/<code>guide</code>/home/manual）</p>", False),
                ("<p>‘https://docs.example.test/guide/path’C:/Users/example-user</p>", True),
                ("<p>&laquo;https://docs.example.test/path&raquo;/tmp/example-user</p>", True),
                ("<p>“https://docs.example.test/guide/home/manual”</p>", False),
                ("<p>“https://docs.example.test/guide?topic=manual#home”</p>", False),
                ("<p>https://docs.example.test/Reader’s-guide/home/manual</p>", False),
                ("<p>See<code>https://docs.example.test/home/manual</code></p>", False),
                ("<p>See<code>https://docs.example.test/<em>Users</em>/manual</code></p>", False),
                ("<p>See<code>https://docs.example.test/<em>C:</em>/Users/manual</code></p>", False),
                ("<p>See<strong>https://docs.example.test/var/manual</strong></p>", False),
                ("<p>参考（<strong>https://example.test/a</strong>）/home/example-user</p>", True),
                ("<p>‘<em>https://example.test/Reader’s/home/manual</em>’/var/build</p>", True),
                ('<p><a href="https://example.test/home/doc"><code>https://example.test</code>/home/doc</a></p>', False),
                ('<p>See<a href="https://example.test/home/doc"><code>https://example.test</code>/home/doc</a>'
                 '/root/checkout</p>', True),
                ('<p><blockquote cite="./root/guide.html">Relative</blockquote></p>', False),
                ('<p><blockquote cite="docs/var/guide.html">Relative</blockquote></p>', False),
                ("<p>See<kbd>https://docs.example.test/root/manual</kbd></p>", False),
                ("<p>See<code>https://docs.example.test/home/manual</code>/var/lib/build</p>", True),
                ("<p>See<code>https://docs.example.test/tmp/manual?src=%2Froot%2Fsrc</code></p>", True),
                ('<p>See<a href="https://example.test/"><code>https://example.test/home/manual</code></a>'
                 '<code>/root/build</code></p>', True),
                ("<p>See<code>https://example.test/home/manual</code><code>C:/Users/example-user</code></p>", True),
                ("<p>C:<code>/Us</code>ers/example-user</p>", True),
                ("<p>/ro<code>ot</code>/checkout</p>", True),
                ("<p>‘https://docs.example.test/Reader’s-guide/home/manual’</p>", False),
                ("<p>参考‘https://docs.example.test/Reader&rsquo;s/Users/manual’。</p>", False),
                ("<p>‘https://docs.example.test/Reader<em>’s</em>/tmp/manual’</p>", False),
                ("<p>‘https://docs.example.test/Reader’s/home/manual’/tmp/example-user</p>", True),
                ("<p>‘https://docs.example.test/Reader’s/home/manual’C:/Users/example-user</p>", True),
                ("<p>‘https://docs.example.test/Reader’s?source=%2Ftmp%2Fexample-user’</p>", True),
                ("<p>‘https://docs.example.test/a’、‘C:/Users/example-user’</p>", True),
                ("<p>‘https://docs.example.test/Reader’s/home/manual&rsquo;、‘/tmp/example-user’</p>", True),
                ("<p>'https://example.test/reader's-guide','/home/example-user'</p>", True),
                ("<p>‘https://example.test/a’、‘https://docs.example.test/Reader’s/home/manual’</p>", False),
                (r"<p>‘\\files.example.test\Reader’s Share/Users/manual’</p>", False),
                (r"<p>‘\\files.example.test\Reader’s Share/Users/manual’/home/example-user</p>", True),
                ('<p><a href="https://example.test/?source=C%3A&#9;%5CUsers%5Cexample%5Cproject">'
                 'Reference</a></p>', True),
                ('<p><a href="https://example.test/#source=%2Fhome%0D%2Fexample&#10;%2Fproject">'
                 'Reference</a></p>', False),
                ('<p><a href="https://example.test/#source=%2Fhome&#13;%2Fexample&#10;%2Fproject">'
                 'Reference</a></p>', True),
                ('<p><a href="https://example.test/?next=https%3A%2F%2Fdocs.example.test%2Fhome&#9;%2Fguide">'
                 'Reference</a></p>', False),
                ('<p><a href="https://example.test/guide">https://example.test/guide</a>'
                 '<code>/home/example-user/project</code></p>', True),
                ('<p><a href="https://example.test/redirect">https://example.test/guide</a>'
                 '<code>/tmp/example-user/project</code></p>', True),
                ('<p><a href="https://example.test/guide">https://example.test/<strong>guide</strong></a>'
                 '<code>/Users/example-user/project</code></p>', True),
                ('<p>C:&#92;Us<a href="https://example.test/guide">ers</a>&#92;example-user</p>', True),
                ('<p><a href="https://example.test/home/guide">https://example.test/home/guide</a>'
                 '<span>reference</span></p>', False),
                ('<p>See<a href="https://example.test/home/guide">'
                 'https://example.test/home/guide</a></p>', False),
                ('<p>See<a href="https://example.test/Users/guide">'
                 'https://example.test/<strong>Users</strong>/guide</a>'
                 '<code>/tmp/example-user/project</code></p>', True),
                ('<p>/home/example-user/<a href="https://example.test/guide">'
                 'https://example.test/guide</a></p>', True),
                ("<p>https://example.test/<strong>home</strong>&#47;guide</p>", False),
                ('<p><a href="https&colon;//example.test/Users/guide">Guide</a></p>', False),
                ('<p><a href="https:&sol;&sol;example.test/home/guide">Guide</a></p>', False),
                ('<p><a href="https:&#47;&#47;example.test/Users/guide">Guide</a></p>', False),
                ("<p>https://example.test/<strong>guide</strong>/Users/docs</p>", False),
                ("<p><code>index.html?</code>source=%2F<em>home</em>%2Fexample%2Fproject</p>", True),
                ("<p><code>index.html?</code>source=%2Fho<br>me%2Fexample%2Fproject</p>", False),
                ("<p>https://example.test/guide-<strong>C:</strong>&#47;users&#47;reference</p>", False),
                ("<p>https://example.test/guide/<strong>C:</strong>&#92;Users&#92;example-user</p>", True),
            ):
                with self.subTest(markup=markup):
                    page.write_text(original.replace("</main>", markup + "</main>"), encoding="utf-8")
                    result = self.validate(root)
                    self.assertEqual(result.returncode, int(should_reject), result.stderr)
                    if should_reject:
                        self.assertIn("absolute filesystem path leaked", result.stderr)
                        self.assertIn(str(page.relative_to(root)), result.stderr)

    def test_text_only_elements_do_not_supply_page_headings(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            self.write_site(root)
            page = root / "index.html"
            original = page.read_text(encoding="utf-8")
            for tag in ("textarea", "title", "xmp"):
                for present in (False, True):
                    text = f"<{tag}><h1>Example</h1><h4>Text</h4></{tag}>"
                    if present:
                        text += "<h1>Fixture</h1><h2>Section</h2>"
                    with self.subTest(tag=tag, present=present):
                        failures = []
                        check_headings("index.html", text, failures)
                        diagnostic = "index.html: expected exactly one h1, found 0"
                        self.assertEqual(failures, [] if present else [diagnostic])
                        page.write_text(original.replace("<h1>Fixture</h1>", text), encoding="utf-8")
                        result = self.validate(root)
                        self.assertEqual(result.returncode, int(not present), result.stderr)
                        if not present:
                            self.assertIn(diagnostic, result.stderr)
            for markup in ("<textarea>&#47;tmp/build.cj</textarea>",
                           '<noscript><span title="&#47;tmp/build.cj">Fallback</span></noscript>'):
                page.write_text(original.replace("</main>", markup + "</main>"), encoding="utf-8")
                self.assertIn("absolute filesystem path leaked", self.validate(root).stderr)
            for markup in (
                "<template><h1>Unused</h1></template><h1>Page</h1>",
                "<h1>Page</h1><template><p><em hidden><section>x</section></em></p></template>",
                "<form hidden><template><form><form></form></form><h1>x</h1></template></form><h1>Page</h1>",
            ):
                failures = []
                check_headings("index.html", markup, failures)
                self.assertEqual(failures, [], markup)
            failures = []
            check_headings(
                "index.html",
                "<h1>Page</h1><form><template><form></form></template><form hidden><h1>x</h1></form></form>",
                failures,
            )
            self.assertEqual(failures, ["index.html: expected exactly one h1, found 2"])

    def test_inactive_headings_cannot_supply_or_interrupt_the_outline(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            self.write_site(root)
            page = root / "index.html"
            original = page.read_text(encoding="utf-8")
            for body, diagnostic in (
                ("<h1 hidden>Page</h1>", "expected exactly one h1, found 0"),
                ("<noscript><h1>Fallback only</h1></noscript>", "expected exactly one h1, found 0"),
                ("<h1>Page</h1><noscript><h1>Fallback</h1></noscript>", "expected exactly one h1, found 2"),
                ("<h1>Page</h1><noscript><h3>Fallback</h3></noscript>", "heading level skips from h1 to h3"),
                ("<h1>Page</h1><noscript><h2>Fallback</h2><h3>Detail</h3></noscript>", ""),
                ("<h1>Page</h1><noscript hidden><h4>Hidden</h4></noscript><h2>Detail</h2>", ""),
                ("<div hidden/><h1>Only</h1>", "non-void HTML element <div> cannot self-close"),
                ("<textarea/><h1>Only</h1></textarea>", "non-void HTML element <textarea> cannot self-close"),
                ("<h1>Page</h1><section inert/><h2>Hidden</h2><h3>Detail</h3>",
                 "non-void HTML element <section> cannot self-close"),
                ('<svg aria-hidden="true"><path d="M0 0"/></svg><br/><h1>Page</h1>', ""),
                ("<h1>Page</h1><h2 hidden>Hidden</h2><h3>Detail</h3>", "heading level skips from h1 to h3"),
                ("<h1>Page</h1><p hidden>Note<h3>Details</h3></p>",
                 "heading level skips from h1 to h3"),
                ("<h1>Page</h1><p inert><em><section><h3>Details</h3></section></em></p>",
                 "heading level skips from h1 to h3"),
                ('<h1>Page</h1><h2 aria-hidden="true"><h3>Details</h3></h2>',
                 "heading level skips from h1 to h3"),
                ("<h1>Page</h1><p><em hidden><section>x<h2>Section</h2></section></em></p><h3>Detail</h3>",
                 "<section> implicitly closes <p> across inert <em>"),
                ("<h1>Page</h1><div hidden><p><em hidden><section>x</section></em></p></div>", ""),
                ("<h1>Page</h1><p><em><section><h2>Section</h2></section></em></p><h3>Detail</h3>", ""),
                ("<h1>Page</h1><p><em hidden>Note</em></p><h2>Section</h2>", ""),
                ("<h1>Page</h1><p hidden><h1>Extra</h1></p>",
                 "expected exactly one h1, found 2"),
                ("<h1>Page</h1><p hidden><em>Note</em></p><h2>Details</h2>", ""),
                ("<h1>Page</h1><p><blockquote cite='./root/guide.html'>Relative</blockquote></p>", ""),
                ("<h1>Page</h1><div hidden><p>Note</p><h3>Details</h3></div><h2>More</h2>", ""),
                ("<h1>Page</h1><div hidden><p>Note<h3>Details</h3></p></div><h2>More</h2>", ""),
                ("<h1>Page</h1><p hidden><button><h3>Details</h3></button></p>", ""),
                ("<form><p hidden><form><button><h1>Hidden</h1></button></form></p></form>",
                 "expected exactly one h1, found 0"),
                ("<form><button hidden><form></form><h1>Hidden</h1></button></form>",
                 "expected exactly one h1, found 0"),
                ("<h1>Page</h1><form><button hidden><form></form><h2>Hidden</h2></button></form><h3>Detail</h3>",
                 "heading level skips from h1 to h3"),
                ("<form><button><form></form><form hidden><h1>Hidden</h1></form></button></form>",
                 "expected exactly one h1, found 0"),
                ("<h1>Page</h1><form><button><form></form><form hidden><h2>Hidden</h2></form></button></form><h3>Detail</h3>",
                 "heading level skips from h1 to h3"),
                ("<form hidden><div><form></form></div><h1>A</h1></form><p hidden><h1>B</h1></p>",
                 "expected exactly one h1, found 2"),
                ("<h1>Page</h1><form hidden><button><form></form><h1>X</h1></button><h1>Y</h1></form>",
                 "expected exactly one h1, found 2"),
                ("<h1>Page</h1><form hidden><marquee><form></form></marquee><h1>X</h1></form>", ""),
                ("<form hidden><table><td><form></form></td></table><h1>X</h1></form>",
                 "expected exactly one h1, found 0"),
                ("<form hidden><noscript><form></form></noscript><h1>X</h1></form>",
                 "expected exactly one h1, found 0"),
                ("<h1>Page</h1><form hidden><noscript><form></form></noscript><h3>Skip</h3></form>",
                 "heading level skips from h1 to h3"),
                ("<form hidden><form><marquee><form></form></marquee></form><h1>X</h1></form>",
                 "expected exactly one h1, found 0"),
                ("<h1>Page</h1><form hidden><form><marquee><form></form></marquee></form><h1>X</h1></form>", ""),
                ("<table><form hidden></form><tr><td><h1>B</h1></td></tr></table>", ""),
                ("<h1>A</h1><table><form hidden><tr><td><form></form></td></tr></form><tr><td><h1>B</h1></td></tr></table>",
                 "expected exactly one h1, found 2"),
                ("<table><caption><form hidden><h1>B</h1></form></caption><tr><td><h1>C</h1></td></tr></table>", ""),
                ("<h1>Page</h1><form><p hidden><form><button></button></form><h2>Section</h2></p></form>", ""),
                ("<p hidden><marquee><h1>Extra</h1></marquee></p>", "expected exactly one h1, found 0"),
                ("<h1>Page</h1><p hidden><applet><h2>Hidden</h2></applet></p><h3>Detail</h3>",
                 "heading level skips from h1 to h3"),
                ("<h1>Page</h1><p hidden><datalist><h1>A</h1></datalist><h1>B</h1></p>",
                 "expected exactly one h1, found 3"),
                ('<h1>Page</h1><h2 aria-hidden="true"><span><h3>Details</h3></span></h2>', ""),
                ("<h1>Page</h1><em hidden><p><em><hr></em></p><h2>Hidden</h2></em><h3>Detail</h3>",
                 "heading level skips from h1 to h3"),
                ("<h1>Page</h1><em hidden><p><em><hr></em></p><h2>Hidden</h2></em><h2>Section</h2>", ""),
                ('<h1>Page</h1><div aria-hidden="TRUE"><span><h2>Hidden</h2></span></div><h3>Detail</h3>',
                 "heading level skips from h1 to h3"),
                ('<section inert><h4>Hidden</h4></section><input hidden><h1>Page</h1><h2>Detail</h2>', ""),
                ('<h1>Page</h1><div aria-hidden="false"><h2>Section</h2></div><h3>Detail</h3>', ""),
            ):
                with self.subTest(body=body):
                    failures = []
                    check_headings("index.html", body, failures)
                    self.assertEqual(failures, [f"index.html: {diagnostic}"] if diagnostic else [])
                    page.write_text(original.replace("<h1>Fixture</h1>", body), encoding="utf-8")
                    result = self.validate(root)
                    self.assertEqual(result.returncode, int(bool(diagnostic)), result.stderr)
                    if diagnostic:
                        self.assertIn(f"index.html: {diagnostic}", result.stderr)

    def test_enforces_page_heading_structure(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            self.write_site(root)
            page = root / "index.html"
            original = page.read_text(encoding="utf-8")
            valid = ("<!-- <h3>Not a heading</h3> --><h1>Fixture</h1>"
                     "<h2>Section</h2><h3>Detail</h3><h2>Next section</h2>")
            page.write_text(original.replace("<h1>Fixture</h1>", valid), encoding="utf-8")
            result = self.validate(root)
            self.assertEqual(result.returncode, 0, result.stderr)
            failures = []
            check_headings("index.html", valid, failures)
            self.assertEqual(failures, [])
            for headings, diagnostic in (
                ("", "expected exactly one h1, found 0"),
                ("<h1>Fixture</h1><h1>Second title</h1>", "expected exactly one h1, found 2"),
                ("<h1>Fixture</h1><h3>Detail</h3>", "heading level skips from h1 to h3"),
                ("<h1>Fixture</h1><noscript><h2>Fallback</h2></noscript><h3>Detail</h3>",
                 "heading level skips from h1 to h3"),
                ("<h2>Section</h2><h1>Fixture</h1>", "heading level skips from page start to h2"),
            ):
                with self.subTest(headings=headings):
                    page.write_text(original.replace("<h1>Fixture</h1>", headings), encoding="utf-8")
                    result = self.validate(root)
                    self.assertNotEqual(result.returncode, 0)
                    self.assertIn(f"index.html: {diagnostic}", result.stderr)
                    failures = []
                    check_headings("index.html", headings, failures)
                    self.assertIn(f"index.html: {diagnostic}", failures)


    def test_accepts_classification_with_nullable_group_identity(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            self.write_site(root)
            search = json.loads((root / "search-index.json").read_text(encoding="utf-8"))
            search["tags"] = [{"scope": 0, "id": "stream", "title": "Streaming"}]
            search["entries"][0]["classification"] = {
                "group": {
                    "id": "api", "packageName": "Fixture", "ownerId": None,
                    "title": "API", "order": None,
                },
                "tags": [{"id": "stream", "title": "Streaming"}],
            }
            self.rewrite_search(root, search)
            result = self.validate(root)
            self.assertEqual(result.returncode, 0, result.stderr)

    def test_rejects_unknown_classification_fields(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            self.write_site(root)
            search = json.loads((root / "search-index.json").read_text(encoding="utf-8"))
            search["entries"][0]["classification"]["extra"] = None
            self.rewrite_search(root, search)
            result = self.validate(root)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("classification has an invalid shape", result.stderr)

    def test_rejects_classification_titles_over_utf8_byte_limit(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            self.write_site(root)
            search = json.loads((root / "search-index.json").read_text(encoding="utf-8"))
            title = "é" * 129
            search["tags"] = [{"scope": 0, "id": "stream", "title": title}]
            search["entries"][0]["classification"]["tags"] = [
                {"id": "stream", "title": title}
            ]
            self.rewrite_search(root, search)
            result = self.validate(root)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("search tag identity or title is invalid", result.stderr)

    def test_alias_requires_canonical_script_and_valid_target(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            self.write_site(root)
            alias = root / "api.html"
            alias.write_text(
                f'<!doctype html><html><head><meta http-equiv="Content-Security-Policy" content="{CSP}">'
                '</head><body data-cjdoc-route="symbol-alias">'
                '<h1>API</h1>'
                '<a data-cjdoc-alias-target href="Fixture/example/index.html">API</a>'
                '<script src="symbol-alias.js" defer></script></body></html>', encoding="utf-8")
            self.assertEqual(self.validate(root).returncode, 0)
            alias.write_text(alias.read_text(encoding="utf-8").replace(
                'href="Fixture/example/index.html"', 'href="missing.html"'), encoding="utf-8")
            self.assertIn("broken local link", self.validate(root).stderr)
            (root / "symbol-alias.js").write_text("location.replace('https://evil.test')", encoding="utf-8")
            alias.unlink()
            self.assertIn("symbol-alias.js differs", self.validate(root).stderr)

    def test_rejects_missing_structured_search_metadata(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            self.write_site(root)
            search = json.loads((root / "search-index.json").read_text(encoding="utf-8"))
            entry = search["entries"][0]
            del entry["parameterTypes"]
            search_text = json.dumps(search, separators=(",", ":"))
            (root / "search-index.json").write_text(search_text + "\n", encoding="utf-8")
            signatures = json.dumps({entry["canonicalId"]: "func example(String)"}, separators=(",", ":"))
            (root / "search-index.js").write_text(
                "globalThis.__CJDOC_SEARCH_INDEX__ = " + search_text
                + ";\nglobalThis.__CJDOC_SEARCH_SIGNATURES__ = " + signatures + ";\n",
                encoding="utf-8",
            )
            result = self.validate(root)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("invalid search entry fields", result.stderr)


    def test_accepts_shell_with_only_hidden_lazy_dialog_triggers(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            self.write_site(root)
            page = (root / "index.html").read_text(encoding="utf-8")
            self.assertNotIn("<dialog", page)
            self.assertNotIn("<template", page)
            # A created dialog is a runtime state; the static page keeps only
            # its trigger, so no server-side dialog control id can be required.
            self.assertNotIn("cjdoc-search-input", page)
            result = self.validate(root)
            self.assertEqual(result.returncode, 0, result.stderr)

    def test_rejects_eager_dialog_or_template(self) -> None:
        for mutation, message in (
            ('<dialog id="cjdoc-search-dialog"></dialog>', "not served statically"),
            ('<template data-cjdoc-theme-popover></template>', "hidden dialog templates"),
        ):
            with self.subTest(mutation=mutation), tempfile.TemporaryDirectory() as directory:
                root = Path(directory)
                self.write_site(root)
                page = (root / "index.html").read_text(encoding="utf-8")
                (root / "index.html").write_text(
                    page.replace("</main>", "</main>" + mutation), encoding="utf-8"
                )
                result = self.validate(root)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn(message, result.stderr)

    def test_rejects_trigger_that_pretends_its_dialog_exists(self) -> None:
        mutations = (
            ('data-cjdoc-root-prefix="" aria-haspopup="dialog"',
             'data-cjdoc-root-prefix="" aria-controls="cjdoc-search-dialog"'
             ' aria-haspopup="dialog"',
             "aria-controls must not reference cjdoc-search-dialog before first creation"),
            ('data-cjdoc-theme-toggle aria-haspopup="dialog" aria-expanded="false"',
             'data-cjdoc-theme-toggle aria-haspopup="dialog" aria-expanded="true"',
             "must start with aria-expanded=false"),
            ('data-cjdoc-theme-toggle aria-haspopup="dialog"',
             'data-cjdoc-theme-toggle aria-haspopup="menu"',
             "must declare aria-haspopup=dialog"),
        )
        for original, replacement, message in mutations:
            with self.subTest(message=message), \
                    tempfile.TemporaryDirectory() as directory:
                root = Path(directory)
                self.write_site(root)
                page = (root / "index.html").read_text(encoding="utf-8")
                self.assertIn(original, page)
                (root / "index.html").write_text(
                    page.replace(original, replacement, 1), encoding="utf-8"
                )
                result = self.validate(root)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn(message, result.stderr)

    def test_rejects_unhidden_or_missing_trigger_and_wrong_root_prefix(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            self.write_site(root)
            page = (root / "index.html").read_text(encoding="utf-8")
            (root / "index.html").write_text(
                page.replace(' hidden></button>', '></button>', 1),
                encoding="utf-8",
            )
            result = self.validate(root)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("must stay hidden", result.stderr)

        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            self.write_site(root)
            page = (root / "index.html").read_text(encoding="utf-8")
            (root / "index.html").write_text(
                page.replace(' data-cjdoc-root-prefix=""', "", 1), encoding="utf-8"
            )
            result = self.validate(root)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("data-cjdoc-root-prefix", result.stderr)

        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            self.write_site(root)
            page = (root / "index.html").read_text(encoding="utf-8")
            (root / "index.html").write_text(
                page.replace("data-cjdoc-theme-toggle", "data-cjdoc-theme-toggl"),
                encoding="utf-8",
            )
            result = self.validate(root)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("expected one settings trigger", result.stderr)

    def test_rejects_dangling_and_dialog_internal_id_references(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            self.write_site(root)
            page = (root / "index.html").read_text(encoding="utf-8")
            (root / "index.html").write_text(
                page.replace(
                    '<body data-cjdoc-route="overview"',
                    '<body aria-describedby="cjdoc-search-results" data-cjdoc-route="overview"',
                ),
                encoding="utf-8",
            )
            result = self.validate(root)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("before first creation", result.stderr)

        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            self.write_site(root)
            page = (root / "index.html").read_text(encoding="utf-8")
            (root / "index.html").write_text(
                page.replace("<main id=\"top\">", "<main id=\"top\" aria-labelledby=\"absent\">"),
                encoding="utf-8",
            )
            result = self.validate(root)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("dangling aria-labelledby reference absent", result.stderr)

    def test_rejects_broken_local_link_inside_noscript(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            self.write_site(root)
            page = (root / "index.html").read_text(encoding="utf-8")
            (root / "index.html").write_text(
                page.replace("</body>", '<noscript><a href="missing.html">Fallback</a></noscript></body>'),
                encoding="utf-8",
            )
            result = self.validate(root)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("broken local link", result.stderr)

    def test_rejects_mismatched_real_tags(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            self.write_site(root)
            page = (root / "index.html").read_text(encoding="utf-8")
            (root / "index.html").write_text(
                page.replace("</main>", "</section>"), encoding="utf-8"
            )
            result = self.validate(root)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("mismatched end tag", result.stderr)

    def test_rejects_inline_style_and_non_exact_csp(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            self.write_site(root)
            page = (root / "index.html").read_text(encoding="utf-8")
            (root / "index.html").write_text(
                page.replace('<main id="top">', '<main id="top" style="color:red">'),
                encoding="utf-8",
            )
            result = self.validate(root)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("inline style attribute is forbidden", result.stderr)

        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            self.write_site(root)
            page = (root / "index.html").read_text(encoding="utf-8")
            (root / "index.html").write_text(
                page.replace("form-action 'none'", "form-action 'self'"),
                encoding="utf-8",
            )
            result = self.validate(root)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("expected one exact CSP", result.stderr)

    def test_rejects_duplicate_attributes_and_csp_outside_head(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            self.write_site(root)
            page = (root / "index.html").read_text(encoding="utf-8")
            (root / "index.html").write_text(
                page.replace('<main id="top">', '<main id="top" ID="other">'),
                encoding="utf-8",
            )
            result = self.validate(root)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("duplicate attribute 'id'", result.stderr)

        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            self.write_site(root)
            page = (root / "index.html").read_text(encoding="utf-8")
            meta = f'<meta http-equiv="Content-Security-Policy" content="{CSP}">'
            (root / "index.html").write_text(
                page.replace(meta, "").replace("<body", meta + "<body", 1),
                encoding="utf-8",
            )
            result = self.validate(root)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("CSP meta must be a direct child of head", result.stderr)

    def test_rejects_percent_encoded_dot_segments_before_resolution(self) -> None:
        encoded_paths = [
            "%2e%2e/outside.html",
            "%2E./outside.html",
            ".%2e/outside.html",
            "%2e/same.html",
            "safe%2f..%2foutside.html",
        ]
        for encoded_path in encoded_paths:
            with self.subTest(encoded_path=encoded_path), \
                    tempfile.TemporaryDirectory() as directory:
                root = Path(directory)
                self.write_site(root)
                page = (root / "index.html").read_text(encoding="utf-8")
                (root / "index.html").write_text(
                    page.replace(
                        '<a href="#top">top</a>',
                        f'<a href="{encoded_path}">encoded</a>',
                    ),
                    encoding="utf-8",
                )
                result = self.validate(root)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("percent-encoded dot segment", result.stderr)

    def test_rejects_search_script_payload_drift(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            self.write_site(root)
            script = (root / "search-index.js").read_text(encoding="utf-8")
            marker = "\"entries\":["
            self.assertIn(marker, script)
            (root / "search-index.js").write_text(
                script.replace(marker, "\"entries\":[{\"extra\":true},", 1),
                encoding="utf-8",
            )
            result = self.validate(root)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("payload differs", result.stderr)

    def test_rejects_executable_sidebar_payload_and_escaped_targets(self) -> None:
        for mutation in ("statement", "escaped-target", "unknown-member", "prototype",
                        "broken-anchor"):
            with self.subTest(mutation=mutation), tempfile.TemporaryDirectory() as directory:
                root = Path(directory)
                self.write_site(root)
                source = root / "sidebar-index.js"
                prefix = "globalThis.__CJDOC_SIDEBAR_INDEX__="
                text = source.read_text(encoding="utf-8")
                payload = json.loads(text[len(prefix):-2])
                if mutation == "statement":
                    text = text[:-2] + ";globalThis.injected=true;\n"
                else:
                    if mutation == "escaped-target":
                        payload["types"]["cjdoc:v2:fixture:example"]["href"] = "../outside.html"
                    elif mutation == "unknown-member":
                        payload["types"]["cjdoc:v2:fixture:example"]["members"] = ["missing"]
                    elif mutation == "prototype":
                        payload["types"]["__proto__"] = payload["types"].pop(
                            "cjdoc:v2:fixture:example")
                    else:
                        payload["members"]["cjdoc:v2:fixture:example:member"]["anchor"] = "missing"
                    text = prefix + json.dumps(payload) + ";\n"
                source.write_text(text, encoding="utf-8")
                result = self.validate(root)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("sidebar-index.js", result.stderr)

    def test_deprecation_table_only_reaches_safe_visible_targets(self) -> None:
        canonical = "cjdoc:v2:fixture:example"
        good = {canonical: {"label": "Library.modern()", "kind": "exact",
                           "href": "https://docs.example.test/Library/modern/index.html"}}
        for records, expected in [
            ({canonical: None}, True),
            (good, True),
            ({"__proto__": None}, False),
            ({"cjdoc:v2:hidden": None}, False),
            ({canonical: {"label": "self", "kind": "api", "href": "Fixture/example/index.html"}}, False),
            ({canonical: {"label": "bad", "kind": "compatible", "href": "javascript:void(0)"}}, False),
            ({canonical: {"label": "escape", "kind": "api", "href": "%2e%2e/outside.html"}}, False),
        ]:
            with self.subTest(records=records), tempfile.TemporaryDirectory() as directory:
                root = Path(directory)
                self.write_site(root)
                source = root / "sidebar-index.js"
                prefix = "globalThis.__CJDOC_SIDEBAR_INDEX__="
                sidebar = json.loads(source.read_text(encoding="utf-8")[len(prefix):-2])
                sidebar["deprecated"] = records
                source.write_text(prefix + json.dumps(sidebar) + ";\n", encoding="utf-8")
                result = self.validate(root)
                self.assertEqual(result.returncode == 0, expected, result.stderr)
                if not expected:
                    self.assertIn("sidebar-index.js", result.stderr)

    def test_rejects_noncanonical_script_set_and_content(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            self.write_site(root)
            (root / "extra.js").write_text("// extra\n", encoding="utf-8")
            result = self.validate(root)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("canonical script set", result.stderr)

        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            self.write_site(root)
            with (root / "search.js").open("a", encoding="utf-8") as stream:
                stream.write("// drift\n")
            result = self.validate(root)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("differs from the canonical", result.stderr)

    def test_rejects_script_before_csp_or_unexpected_reference(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            self.write_site(root)
            page = (root / "index.html").read_text(encoding="utf-8")
            script = '<script defer src="search-index.js"></script>'
            page = page.replace(script, "", 1).replace("<head>", "<head>" + script)
            (root / "index.html").write_text(page, encoding="utf-8")
            result = self.validate(root)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("CSP must precede", result.stderr)

        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            self.write_site(root)
            page = (root / "index.html").read_text(encoding="utf-8")
            (root / "index.html").write_text(
                page.replace('src="search.js"', 'src="./search.js"'),
                encoding="utf-8",
            )
            result = self.validate(root)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("canonical script references", result.stderr)

        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            self.write_site(root)
            page = (root / "index.html").read_text(encoding="utf-8")
            (root / "index.html").write_text(
                page.replace(
                    '<script defer src="search.js">',
                    '<script defer defer src="search.js">',
                ),
                encoding="utf-8",
            )
            result = self.validate(root)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("only defer and src attributes", result.stderr)


if __name__ == "__main__":
    unittest.main()
