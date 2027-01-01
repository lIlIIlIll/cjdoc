"""Download and publication regressions; these do not claim native/browser success."""
from __future__ import annotations

import hashlib
import os
import json
import re
import shutil
from pathlib import Path
import sys
import tempfile
import textwrap
import unittest
import time
import subprocess
import signal
from unittest.mock import patch
from urllib.parse import urlsplit
import zipfile

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))
from showcase_build import homepage
from showcase_build.integration import (cjdoc_reference_subjects, copy_composed_publication,
                                        exported_document, generate_api, install_output,
                                        pin_documentation_links, publish_compatibility,
                                        publish_examples)
from showcase_build.manifest import roots
from showcase_build.navigation import mount
from showcase_build.packaging import copy_sources, source_archive
from showcase_contract.site import ContractError, HtmlDocument, Site
from report_views.reports import UtilityRegion, native_check_view, quality_view
from report_views.pages import Sections, publish as publish_report_pages
from publication_ir import project as publication_projection


class BuildIntegrationTests(unittest.TestCase):
    def setUp(self) -> None:
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name)

    def write(self, relative: str, value: str | dict) -> Path:
        path = self.root / relative
        path.parent.mkdir(parents=True, exist_ok=True)
        # Pin the newline so the bytes under test are identical on every
        # platform; Windows text mode would otherwise turn "\n" into "\r\n".
        path.write_text(json.dumps(value) if isinstance(value, dict) else value,
                        encoding="utf-8", newline="\n")
        return path

    def compatibility_fixture(self) -> tuple[Path, Path, Path, dict]:
        fixture = Path(tempfile.mkdtemp(prefix="compat-", dir=self.root))
        repo = fixture / "repo"
        site = fixture / "site"
        current = fixture / "current"
        demo = fixture / "demo"
        checks = fixture / "checks"
        site.mkdir()

        def write(path: str, value: str | dict) -> Path:
            return self.write((fixture / path).relative_to(self.root).as_posix(), value)

        def source(path: str, value: str | dict) -> Path:
            return write("repo/" + path, value)

        source("README.md", "# cjdoc\n\n[Manual](docs/README.md)\n")
        source("docs/README.md", "# Manual\n\n[Install](getting-started/install.md)\n")
        source("docs/getting-started/install.md", "# Install\n")
        source("docs/tutorials/first-site.md",
               "# First site\n\n[Publish](../how-to/generate-and-publish.md#publish)\n"
               "[Upstream](https://github.com/lIlIIlIll/cjdoc/blob/main/docs/how-to/generate-and-publish.md#publish)\n"
               "[Foreign](https://github.com/example-owner/other/blob/main/README.md)\n")
        source("docs/how-to/generate-and-publish.md", "# Publish\n")
        source("docs/how-to/nested/check-quality.md", "# Quality\n")
        source("docs/reference/configuration.md", "# Configuration\n")
        source("docs/maintainer/README.md", "# Maintainer-only\n")
        source("docs/schema/doc-ir.schema.json", "{}")
        for name in ("mark.svg", "lockup-light.svg", "lockup-dark.svg", "favicon.svg", "favicon.ico"):
            source("docs/assets/brand/" + name, "brand:" + name)
        source("docs/assets/readme/preview-themes.webp", "preview:themes")
        source("docs/assets/unselected/legacy.png", "not published")
        (repo / "docs/assets/readme").mkdir(parents=True, exist_ok=True)

        for name in ("symbol-index.json", "search-index.json",
                     "llms.txt", "agent-full-index.json"):
            write("current/html/" + name, {})
        (current / "markdown").mkdir(parents=True)
        self.author = {
            "schemaVersion": "cjdoc.doc-ir/23", "configuration": {"audience": "external"},
            "packages": [], "diagnostics": [], "assets": [],
            "declarations": [
                {"id": "public", "visibility": "public", "documentation": {
                    "rawText": "https://github.com/lIlIIlIll/cjdoc/blob/main/docs/README.md"}},
                {"id": "hidden", "visibility": "private", "documentation": {"rawText": "internal-only"}},
            ],
        }
        write("current/api-surface/api-surface.json", {})
        write("current/coverage/coverage.json", {})
        write("current/coverage/quality.json", {})
        diff = write("diff.json", {})
        write("checks/native-check.json", {})
        result = {"locales": {"en": {"generated": {"demo-v2": demo}, "diff": diff}},
                  "checks": checks}
        return repo, site, current, result

    def test_exported_document_reuses_native_rendered_doc_ir(self) -> None:
        expected = {"schemaVersion": "cjdoc.doc-ir/23", "readingLanguage": "en"}

        class UnexpectedRunner:
            def run(self, *args, **kwargs):
                raise AssertionError("rendered Doc IR should not be flattened again")

        for root, relative in (
            ("rendered-single", "html/agent/docs.json"),
            ("rendered-all", "html/en/agent/docs.json"),
        ):
            with self.subTest(root=root):
                output = self.root / root
                self.write(f"{root}/{relative}", expected)
                self.assertEqual(exported_document(Path("cjdoc"), output, UnexpectedRunner()), expected)

    def test_self_api_capture_projects_before_flat_export(self) -> None:
        repo = self.root / "repo"
        repo.mkdir()
        work = self.root / "work"
        work.mkdir()
        output = work / "api"
        author = {
            "schemaVersion": "cjdoc.doc-ir/23", "readingLanguage": "en",
            "configuration": {"audience": "external"},
            "modules": [], "packages": [], "declarations": [],
            "diagnostics": [], "assets": [],
        }
        calls = []

        class Runner:
            def run(_self, command, **kwargs):
                calls.append(command)
                if command[1] == "generate":
                    capture = Path(command[command.index("--output") + 1])
                    docs = capture / "html" / "agent" / "docs.json"
                    docs.parent.mkdir(parents=True, exist_ok=True)
                    docs.write_text(json.dumps(author), encoding="utf-8")

        with patch("showcase_build.integration.encode_v23_bundle") as encode:
            generate_api(Path("cjdoc"), repo, output,
                         {"repository": "https://example.test/cjdoc", "revision": "a" * 40},
                         repo, runner=Runner())

        self.assertEqual([command[1] for command in calls], ["generate", "render"])
        self.assertEqual(calls[0][calls[0].index("--format") + 1], "html")
        self.assertEqual(calls[0][calls[0].index("--locale") + 1], "en")
        self.assertEqual(calls[0][calls[0].index("--max-doc-ir-mib") + 1], "64")
        self.assertEqual(encode.call_args.args[0]["readingLanguage"], "en")

    def test_cjdoc_reference_keeps_resolved_facade_exposures_and_not_other_implementation(self) -> None:
        def symbol(identity, package, visibility="public", *, owner=None, module="root"):
            return {"id": identity, "packageName": package, "moduleId": module,
                    "visibility": visibility, "ownerId": owner}

        def reexport(identity, state):
            return {"kind": "single", "state": state, "bindings": [{"targetSymbolIds": [identity]}]}

        hidden, facade = "cjdoc.render.foundation", "cjdoc.render"
        ir = {
            "configuration": {"audience": "external"},
            "modules": [{"id": "root", "role": "root"}, {"id": "dep", "role": "dependency"}],
            "packages": [
                {"name": facade, "moduleId": "root", "symbolIds": ["entry"], "reExports": [
                    reexport("exported", "resolved"), {"kind": "single", "state": "unavailable", "bindings": []}]},
                {"name": hidden, "moduleId": "root", "symbolIds": ["exported", "its_hook",
                    "its_private_field", "helper", "not_proven"], "reExports": []},
            ],
            "declarations": [
                symbol("entry", facade),
                symbol("same_package_name_in_dependency", facade, module="dep"),
                symbol("exported", hidden),
                symbol("its_hook", hidden, "protected", owner="exported"),
                symbol("its_private_field", hidden, "private", owner="exported"),
                symbol("helper", hidden, "protected"),
                symbol("not_proven", hidden),
            ],
            "diagnostics": [{"symbolId": "helper"}, {"symbolId": "its_hook"}],
            "assets": [],
        }
        published = publication_projection(ir, subjects=cjdoc_reference_subjects(ir))
        self.assertEqual([row["id"] for row in published["declarations"]], ["entry", "exported", "its_hook"])
        self.assertEqual(published["declarations"][-1]["visibility"], "protected")
        self.assertEqual(published["packages"][0]["reExports"][0], reexport("exported", "resolved"))
        self.assertEqual(published["packages"][0]["reExports"][1]["bindings"], [])
        self.assertEqual(published["diagnostics"], [{"symbolId": "its_hook"}])

    def test_compatibility_publication_preserves_nested_links_and_pins_only_copied_docs(self) -> None:
        repo, site, current, result = self.compatibility_fixture()
        source_ir = json.dumps(self.author)
        publish_compatibility(repo, site, current, result, author=self.author, demo_author=self.author)
        repository = "https://github.com/example-owner/cjdoc-fork"
        revision = "e" * 40
        pin_documentation_links(site, {"repository": repository, "revision": revision},
                                own_api_index=False)

        for relative in (
                "docs/assets/brand/mark.svg", "docs/assets/brand/favicon.ico",
                "docs/assets/readme/preview-themes.webp"):
            self.assertEqual((site / relative).read_bytes(), (repo / relative).read_bytes())
        self.assertFalse((site / "docs/maintainer").exists())
        self.assertFalse((site / "docs/schema").exists())
        self.assertFalse((site / "docs/assets/unselected").exists())
        self.assertEqual((site / "schemas/doc-ir.schema.json").read_bytes(),
                         (repo / "docs/schema/doc-ir.schema.json").read_bytes())
        self.assertIn('href="doc-ir.schema.json"',
                      (site / "schemas/index.html").read_text(encoding="utf-8"))

        published_docs = (site / "docs").resolve()
        readme = (site / "README.md").read_text(encoding="utf-8")
        manual_link = re.search(r"\[[^]]+\]\(([^)]+)\)", readme)
        self.assertIsNotNone(manual_link)
        manual_index = (site / urlsplit(manual_link.group(1)).path).resolve()
        self.assertTrue(manual_index.is_relative_to(published_docs))
        manual_text = manual_index.read_text(encoding="utf-8")
        install_link = re.search(r"\[[^]]+\]\(([^)]+)\)", manual_text)
        self.assertIsNotNone(install_link)
        target = (manual_index.parent / urlsplit(install_link.group(1)).path).resolve()
        self.assertTrue(target.is_relative_to(published_docs))
        self.assertTrue(target.is_file())
        first_site = site / "docs/tutorials/first-site.md"
        published_text = first_site.read_text(encoding="utf-8")
        self.assertIn(f'[Upstream]({repository}/blob/{revision}/docs/how-to/generate-and-publish.md#publish)',
                      published_text)
        self.assertIn("[Foreign](https://github.com/example-owner/other/blob/main/README.md)",
                      published_text)
        target_link = re.search(r"\[Publish\]\(([^)]+)\)", published_text)
        self.assertIsNotNone(target_link)
        target_path = (first_site.parent / urlsplit(target_link.group(1)).path).resolve()
        self.assertTrue(target_path.is_relative_to(published_docs))
        self.assertIn("# Publish", target_path.read_text(encoding="utf-8"))
        self.assertEqual(json.dumps(self.author), source_ir)
        for name in ("docs.json", "demo-docs.json"):
            artifact_ir = (site / "artifacts" / name).read_bytes()
            self.assertIn(b"lIlIIlIll/cjdoc/blob/main/docs/README.md", artifact_ir)
            self.assertNotIn(b"internal-only", artifact_ir)

    def test_compatibility_publication_rejects_symlinked_files_and_directories(self) -> None:
        for kind in ("file", "directory"):
            with self.subTest(kind=kind):
                repo, site, current, result = self.compatibility_fixture()
                external = self.root / f"outside-{kind}"
                if kind == "file":
                    external.write_text("not a publication input", encoding="utf-8")
                    source = repo / "docs/tutorials/external.md"
                    source.symlink_to(external)
                else:
                    external.mkdir()
                    (external / "foreign.svg").write_text("not a publication input", encoding="utf-8")
                    source = repo / "docs/assets/readme/external"
                    source.symlink_to(external, target_is_directory=True)
                with self.assertRaisesRegex(ContractError, "symlink|unsafe"):
                    publish_compatibility(repo, site, current, result, author=self.author, demo_author=self.author)
                self.assertFalse((site / "docs/assets/readme/external").exists())

    def test_compatibility_publication_requires_the_exact_brand_and_preview_assets(self) -> None:
        for change in ("missing-preview", "extra-asset"):
            with self.subTest(change=change):
                repo, site, current, result = self.compatibility_fixture()
                if change == "missing-preview":
                    (repo / "docs/assets/readme/preview-themes.webp").unlink()
                else:
                    (repo / "docs/assets/brand/unused.svg").write_text("not published", encoding="utf-8")
                with self.assertRaisesRegex(ContractError, "asset inventory mismatch"):
                    publish_compatibility(repo, site, current, result, author=self.author, demo_author=self.author)

    def publish_homepage_fixture(self, template: str, mark: str | None) -> Path:
        repo = self.root / "homepage-repo"
        self.write("homepage-repo/site/index.html", template)
        if mark is not None:
            self.write("homepage-repo/docs/assets/brand/mark.svg", mark)
        output = self.root / "homepage-output"
        output.mkdir(exist_ok=True)
        with patch("showcase_build.homepage.first", return_value={"resolved": {"href": "demo/"}}), patch("showcase_build.homepage.cards", return_value=""), patch("showcase_build.homepage.coverage", return_value=""):
            homepage.publish(repo, output, {"revision": "f" * 40},
                             {"source": {"repository": "https://github.com/example-owner/cjdoc-fork"}})
        return output

    def test_homepage_requires_a_regular_brand_mark(self) -> None:
        template = '<!-- CJDOC_BRAND_MARK --><!-- SHOWCASE_FEATURES -->'
        with self.assertRaisesRegex(ContractError, "brand mark"):
            self.publish_homepage_fixture(template, None)

    def test_homepage_requires_exactly_one_brand_mark_slot_and_hides_inline_svg(self) -> None:
        mark = '<svg xmlns="http://www.w3.org/2000/svg" class="brand-mark"></svg>'
        template = '<!-- CJDOC_BRAND_MARK --><!-- CJDOC_BRAND_MARK --><!-- SHOWCASE_FEATURES -->'
        with self.assertRaisesRegex(ContractError, "exactly one CJDOC_BRAND_MARK"):
            self.publish_homepage_fixture(template, mark)
        template = '<!-- CJDOC_BRAND_MARK --><!-- SHOWCASE_FEATURES -->'
        output = self.publish_homepage_fixture(template, mark)
        for page in ("index.html", "en.html"):
            content = (output / page).read_text(encoding="utf-8")
            self.assertIn('<svg aria-hidden="true" focusable="false" xmlns=', content)
            self.assertNotIn("CJDOC_BRAND_MARK", content)
        shutil.copytree(ROOT / "docs/assets/brand", output / "docs/assets/brand")
        homepage.downloads(output)
        site = Site(output)
        expected_icons = {"docs/assets/brand/favicon.svg", "docs/assets/brand/favicon.ico"}
        for filename in ("downloads/zh-CN.html", "downloads/en.html"):
            links = HtmlDocument((output / filename).read_text(encoding="utf-8")).links
            icons = [href for href in links if Path(urlsplit(href).path).suffix in (".svg", ".ico")]
            resolved = {site.local_link(filename, href)[0] for href in icons}
            self.assertEqual(resolved, expected_icons)

    def test_self_hosted_manual_links_follow_the_fork_revision_without_rewriting_ir(self) -> None:
        source = "https://github.com/lIlIIlIll/cjdoc/blob/main/"
        source_tree = "https://github.com/lIlIIlIll/cjdoc/tree/main/"
        repository = "https://github.com/example-owner/cjdoc-fork"
        revision = "c" * 40
        target = repository + "/blob/" + revision + "/"
        target_tree = repository + "/tree/" + revision + "/"
        foreign = "https://github.com/example-owner/another-project/blob/main/README.md"
        html_content = (
            f'<a href="{source}docs/how-to/generate-and-publish.md#generate">Guide</a>'
            f'<a href="{source}README.md">README</a><a href="{foreign}">Other</a>'
            f'<a href="{source_tree}docs/maintainer#build">Maintainer</a>'
            f'<code>{source}docs/how-to/generate-and-publish.md</code>')
        html_pages = [self.write(path, html_content)
                      for path in ("site/api/index.html", "site/api/concepts/index.html")]
        original_markdown = (f'[Guide]({source}docs/how-to/generate-and-publish.md#generate)\n'
                             f'[Maintainer]({source_tree}docs/maintainer#build)\n[Other]({foreign})\n')
        markdown = [self.write(path, original_markdown)
                    for path in ("site/markdown/concepts/index.md", "site/docs/README.md",
                                 "site/docs/tutorials/publish-languages.md",
                                 "site/docs/how-to/check-quality.md")]
        author_ir = self.write("site/artifacts/docs.json", {"pages": [{"url": source + "docs/how-to/generate-and-publish.md"}]})
        original_ir = author_ir.read_bytes()
        pin_documentation_links(self.root / "site", {"repository": repository, "revision": revision},
                                own_api_index=True)
        for html_page in html_pages:
            with self.subTest(page=html_page.relative_to(self.root).as_posix()):
                published = html_page.read_text(encoding="utf-8")
                self.assertIn(f'href="{target}docs/how-to/generate-and-publish.md#generate"', published)
                self.assertIn(f'href="{target}README.md"', published)
                self.assertIn(f'href="{target_tree}docs/maintainer#build"', published)
                self.assertIn(f'href="{foreign}"', published)
                self.assertIn(f'<code>{source}docs/how-to/generate-and-publish.md</code>', published)
        for path in markdown:
            self.assertEqual(path.read_text(encoding="utf-8"),
                             f'[Guide]({target}docs/how-to/generate-and-publish.md#generate)\n'
                             f'[Maintainer]({target_tree}docs/maintainer#build)\n[Other]({foreign})\n')
        self.assertEqual(author_ir.read_bytes(), original_ir)

    def test_alternate_project_keeps_its_index_but_pins_copied_cjdoc_manuals(self) -> None:
        source = "https://github.com/lIlIIlIll/cjdoc"
        repository = "https://github.com/example-owner/cjdoc-fork"
        revision = "d" * 40
        html_indexes = [self.write(path, f'<a href="{source}/blob/main/README.md">Upstream cjdoc</a>')
                        for path in ("site/api/index.html", "site/api/concepts/index.html")]
        markdown_index = self.write("site/markdown/concepts/index.md",
                                   f'[Upstream cjdoc]({source}/blob/main/README.md)')
        original_indexes = [(path, path.read_bytes()) for path in (*html_indexes, markdown_index)]
        manual = self.write("site/docs/README.md", f'[Guide]({source}/blob/main/docs/how-to/generate-and-publish.md)')
        directory = self.write("site/docs/tutorials/publish-languages.md", f'[Tutorial]({source}/tree/main/docs/tutorials/first-site.md)')
        readme = self.write("site/README.md", f'[First site]({source}/blob/main/docs/tutorials/first-site.md)')
        pin_documentation_links(self.root / "site", {"repository": repository, "revision": revision},
                                own_api_index=False)
        self.assertEqual(manual.read_text(encoding="utf-8"),
                         f'[Guide]({repository}/blob/{revision}/docs/how-to/generate-and-publish.md)')
        self.assertEqual(directory.read_text(encoding="utf-8"),
                         f'[Tutorial]({repository}/tree/{revision}/docs/tutorials/first-site.md)')
        self.assertEqual(readme.read_text(encoding="utf-8"),
                         f'[First site]({repository}/blob/{revision}/docs/tutorials/first-site.md)')
        for path, original in original_indexes:
            self.assertEqual(path.read_bytes(), original)

    def test_source_download_preserves_paths_license_and_exact_configuration(self) -> None:
        inventory = ["examples/pocketkit/LICENSE", "examples/pocketkit/demo-v1/cjdoc.toml"]
        self.addCleanup(patch.stopall)
        patch("showcase_build.packaging.source_inputs", return_value=inventory).start()
        self.write("source/examples/pocketkit/LICENSE", "MIT license")
        configuration = '[external-docs.dep]\nversion="fixed-v1"\n[i18n]\ndefault-language="en"\n'
        self.write("source/examples/pocketkit/demo-v1/cjdoc.toml", configuration)
        self.write("source/examples/pocketkit/demo-v1/target/stale.json", "stale")
        self.write("source/examples/pocketkit/.env", "secret must never be published")
        for version in ("demo-v1", "demo-v2"):
            self.write(f"source/examples/pocketkit/{version}/docs/support-symbol-index.json", '{}')
        site = self.root / "site"
        site.mkdir()
        result = source_archive(self.root / "source", site, {"repository": "https://github.com/o/r", "revision": "a" * 40})
        archive = site / result["path"]
        first = archive.read_bytes()
        with zipfile.ZipFile(archive) as download:
            self.assertEqual(download.read("examples/pocketkit/demo-v1/cjdoc.toml").decode(), configuration)
            self.assertNotIn("examples/pocketkit/demo-v1/target/stale.json", download.namelist())
            self.assertNotIn("examples/pocketkit/.env", download.namelist())
            metadata = json.loads(download.read("source.json"))
            self.assertEqual(metadata["revision"], "a" * 40)
            for name, digest in metadata["files"].items():
                self.assertEqual(hashlib.sha256(download.read(name)).hexdigest(), digest)
        source_archive(self.root / "source", site, {"repository": "https://github.com/o/r", "revision": "a" * 40})
        self.assertEqual(first, archive.read_bytes())

    def test_unowned_output_is_preserved(self) -> None:
        self.write("output/user.txt", "preserve")
        self.write("work/site/index.html", "new")
        with self.assertRaises(ContractError):
            install_output(self.root / "work/site", self.root / "output")
        self.assertEqual((self.root / "output/user.txt").read_text(), "preserve")

    def test_composed_publication_keeps_native_routes_and_only_public_machine_ir(self) -> None:
        self.write("composed/versions.json", {"versions": []})
        self.write("composed/demo-v1/index.html", '<a href="html/en/index.html">en</a>')
        self.write("composed/demo-v1/doc-ir/manifest.json", {"authorOnly": "hidden documentation"})
        self.write("composed/demo-v1/markdown/private.md", "hidden documentation")
        self.write("composed/demo-v1/site-manifest.json", {"routes": []})
        self.write("composed/demo-v1/html/en/index.html", "public page")
        self.write("composed/demo-v1/html/en/machine/docs.json", {"public": True})
        self.write("composed/demo-v2/api-diff.json", {"changes": []})
        self.write("composed/demo-v1/doctest/results.json", {"results": []})
        copy_composed_publication(self.root / "composed", self.root / "published")
        self.assertTrue((self.root / "published/demo-v1/index.html").is_file())
        self.assertTrue((self.root / "published/demo-v2/api-diff.json").is_file())
        self.assertFalse((self.root / "published/demo-v1/doctest").exists())
        self.assertEqual(json.loads((self.root / "published/demo-v1/html/en/machine/docs.json").read_text()),
                         {"public": True})
        self.assertFalse((self.root / "published/demo-v1/doc-ir").exists())
        self.assertFalse((self.root / "published/demo-v1/markdown").exists())
        self.assertFalse((self.root / "published/demo-v1/site-manifest.json").exists())
        self.assertTrue((self.root / "composed/demo-v1/doc-ir/manifest.json").is_file())

    def test_source_copy_rejects_symlink_ancestor_before_copying_bytes(self) -> None:
        self.write("private/src/api.cj", "private contents")
        (self.root / "repo/examples").mkdir(parents=True)
        (self.root / "repo/examples/pocketkit").symlink_to(self.root / "private", target_is_directory=True)
        with patch("showcase_build.packaging.source_inputs", return_value=["examples/pocketkit/src/api.cj"]):
            with self.assertRaisesRegex(ContractError, "symlink"):
                copy_sources(self.root / "repo", self.root / "download")
        self.assertFalse((self.root / "download").exists())

    def test_bilingual_showcase_publishes_the_native_composition_once(self) -> None:
        composed = self.root / "composed"
        records, locales = [], {}
        for version in ("demo-v1", "demo-v2"):
            languages = []
            for locale in ("en", "zh-CN"):
                relative = f"{version}/html/{locale}"
                self.write(f"composed/{relative}/index.html", f"{version}/{locale}")
                languages.append({"language": locale, "root": relative})
            records.append({"id": version, "basePath": version, "languages": languages})
        self.write("composed/versions.json", {"schemaVersion": "cjdoc.versions/2", "versions": records})
        for locale in ("en", "zh-CN"):
            self.write(f"diagnostics/{locale}/html/index.html", "diagnostics")
            locales[locale] = {"composed": composed, "roots": {
                record["id"]: composed / record["languages"][0 if locale == "en" else 1]["root"]
                for record in records}, "diff": self.root / "diff.json",
                "diagnostics": self.root / "diagnostics" / locale}
        site = self.root / "site"
        with patch("showcase_build.integration.publish_reports") as reports:
            publish_examples({"locales": locales}, site, {"revision": "a" * 40})
        self.assertEqual(reports.call_count, 6)
        self.assertEqual(len(list((site / "examples").rglob("index.html"))), 4)
        for locale in ("en", "zh-CN"):
            self.assertFalse((site / "examples" / locale).exists())
            self.assertEqual(roots(site, locale)["demo-v2"], site / "examples/demo-v2/html" / locale)

    def test_failed_replacement_restores_owned_output(self) -> None:
        self.write("output/build.json", {"schemaVersion": "cjdoc.showcase/2"})
        self.write("output/index.html", "old")
        self.write("work/site/index.html", "new")
        import os
        replace = os.replace

        def failing_replace(source, target):
            if Path(source) == self.root / "work/site":
                raise OSError("injected publication failure")
            replace(source, target)

        with patch("showcase_build.integration.os.replace", side_effect=failing_replace):
            with self.assertRaises(OSError):
                install_output(self.root / "work/site", self.root / "output")
        self.assertEqual((self.root / "output/index.html").read_text(), "old")

    def test_legacy_output_marker_is_rejected_without_changing_either_tree(self) -> None:
        marker = self.write("output/build.json", {"schemaVersion": "cjdoc.showcase/1"})
        original = marker.read_bytes()
        self.write("output/index.html", "old")
        self.write("work/site/index.html", "new")
        with self.assertRaisesRegex(ContractError, "unowned output directory"):
            install_output(self.root / "work/site", self.root / "output")
        self.assertEqual(marker.read_bytes(), original)
        self.assertEqual((self.root / "output/index.html").read_text(), "old")
        self.assertEqual((self.root / "work/site/index.html").read_text(), "new")
        self.assertFalse((self.root / "work/previous-output").exists())

    def test_language_switch_uses_native_identity_when_paths_differ(self) -> None:
        for locale, path in (("zh-CN", "symbols/chinese.html"), ("en", "symbols/different-english.html")):
            self.write(f"site/{locale}/navigation-index.json", {"schemaVersion": "cjdoc.navigation-index/1", "pages": [
                {"id": "native-page", "symbolId": "same-native-symbol", "href": path}]})
            self.write(f"site/{locale}/{path}", '<html><head></head><body><h1 id="native-member">API</h1></body></html>')
        mount(self.root / "site/zh-CN", self.root / "site", "zh-CN", self.root / "site/en")
        page = (self.root / "site/zh-CN/symbols/chinese.html").read_text()
        self.assertIn('../../en/symbols/different-english.html', page)
        self.assertIn('data-locale-anchors="[&quot;native-member&quot;]"', page)

    def test_raw_markdown_follows_manifest_without_legacy_heading_or_page_fallback(self) -> None:
        root = self.root / "site/view"
        pages = [
            ("native-symbol", "symbols/entry.html", "agent/symbols/content-key.md", "Complete native declaration"),
            ("native-concept", "concepts/overview.html", "agent/pages/content-key.md", "Complete authored concept"),
            ("unrepresented-report", "report.html", None, None),
        ]
        self.write("site/view/navigation-index.json", {"schemaVersion": "cjdoc.navigation-index/1",
            "pages": [{"id": identity, "href": page} for identity, page, _, _ in pages]})
        self.write("site/view/agent/manifest.json", {"representations": [
            {"id": identity, "html": page, "markdown": markdown}
            for identity, page, markdown, _ in pages if markdown is not None]})
        # Legacy aggregate headings are not unique declaration or page identities.
        legacy = '<a id="same"></a>\n# `fixture.Entry`\n\n```cangjie\npublic class Entry\n```\n'
        self.write("site/view/machine/markdown/one.md", legacy)
        self.write("site/view/machine/markdown/two.md", legacy)
        self.write("site/view/machine/markdown/index.md", "Unrelated aggregate content")
        for _, page, markdown, content in pages:
            self.write("site/view/" + page, "<html><head></head><body>Native page</body></html>")
            if markdown is not None:
                self.write("site/view/" + markdown, content)
        mount(root, self.root / "site", "en")
        for _, page, _, expected in pages:
            origin = root / page
            links = HtmlDocument(origin.read_text(encoding="utf-8")).links
            consumed = [(origin.parent / urlsplit(link).path).resolve().read_text(encoding="utf-8")
                        for link in links if urlsplit(link).path.endswith(".md")]
            self.assertEqual(consumed, [] if expected is None else [expected])

    def test_native_check_evidence_rejects_modified_source(self) -> None:
        self.write("view/check-modes/src/api.cj", "modified")
        self.write("view/check-modes/native-check.json", {"schemaVersion": "cjdoc.showcase-native-check/1", "exitCode": 0,
            "command": ["cjdoc", "check", "--check-examples"],
            "scope": "aggregate command evidence; no per-example result claim", "sources": [
            {"path": "src/api.cj", "sha256": hashlib.sha256(b"original").hexdigest()}]})
        with self.assertRaisesRegex(ContractError, "source hash mismatch"):
            native_check_view(self.root / "view")

    def test_native_check_report_requires_successful_explicit_command_evidence(self) -> None:
        with self.assertRaisesRegex(ContractError, "evidence is required"):
            native_check_view(self.root / "view")
        source = self.write("view/check-modes/src/api.cj", "package checks\n")
        evidence = {"schemaVersion": "cjdoc.showcase-native-check/1", "exitCode": 0,
                    "command": ["cjdoc", "check", "--check-examples"],
                    "scope": "aggregate command evidence; no per-example result claim",
                    "sources": [{"path": "src/api.cj", "sha256": hashlib.sha256(source.read_bytes()).hexdigest()}]}
        for key, value in (("schemaVersion", "unsupported"), ("scope", "per-example results"),
                           ("exitCode", 1), ("command", ["cjdoc", "check"])):
            with self.subTest(key=key):
                self.write("view/check-modes/native-check.json", {**evidence, key: value})
                with self.assertRaises(ContractError):
                    native_check_view(self.root / "view")
        self.write("view/check-modes/native-check.json", evidence)
        rendered = native_check_view(self.root / "view")
        self.assertIn('id="native-check"', rendered)
        self.assertIn("no per-example result claim", rendered)
        self.assertNotIn("data-doctest-status", rendered)

    def test_focused_reports_use_native_check_route_and_keep_diagnostic_evidence_separate(self) -> None:
        sections = "".join(f'<section id="{name}"><p>{name}</p></section>'
                           for name in ("native-check", "api-diff", "coverage", "quality", "diagnostics", "provenance"))
        self.write("view/validation.html", '<html><head><title>Validation</title></head><body>'
                   '<div class="cj-validation"><h1>Validation</h1>' + sections + '</div></body></html>')
        self.write("view/report-provenance.json", {"locale": "en"})
        publish_report_pages(self.root / "view")
        self.assertIn('<section id="native-check">', (self.root / "view/report-native-check.html").read_text())
        self.assertFalse((self.root / "view/report-doctest.html").exists())
        diagnostics = (self.root / "view/report-diagnostics.html").read_text()
        self.assertIn('<section id="diagnostics">', diagnostics)
        self.assertNotIn('<section id="native-check">', diagnostics)

    def test_quality_values_are_copied_and_heuristic_boundary_remains_visible(self) -> None:
        value = {"audience": "external", "assessment": "conservative-placeholder-heuristic",
                 "symbols": {"meaningful": 3, "total": 7, "percent": 42},
                 "parameters": {"meaningful": 1, "total": 3, "percent": 33}, "findings": []}
        rendered = quality_view(value, self.root, {})
        self.assertIn("conservative-placeholder-heuristic", rendered)
        self.assertIn("<td>42</td>", rendered)
        self.assertIn("<td>33</td>", rendered)

    def test_native_report_component_positions_do_not_shadow_htmlparser_offset(self) -> None:
        source = '<html>\n<div class="cj-validation"><section id="coverage"><div>value</div></section></div></html>'
        start, end = UtilityRegion(source).regions[0]
        component = source[start:end]
        left, right = Sections(component).regions["coverage"]
        self.assertEqual(component[left:right], '<section id="coverage"><div>value</div></section>')


class CoordinatorSignalCleanupTests(unittest.TestCase):
    """A cancelled coordinator must not leave an isolated group running.

    Run in a real subprocess: the handler deliberately re-raises the signal once the
    groups are gone, so delivering it in-process would kill the test runner.
    """

    @unittest.skipUnless(os.name == "posix", "POSIX process groups only")
    def test_a_signal_stops_further_launches(self) -> None:
        """No new detached session may start after the handler has run."""
        from showcase_build import parallel

        # Inherit SIG_IGN so the handler returns instead of re-raising into the
        # test runner; the cancellation flag is what this asserts.
        previous = signal.signal(signal.SIGTERM, signal.SIG_IGN)
        try:
            runner = parallel.BranchRunner()
            runner._on_signal(signal.SIGTERM, None)
            self.assertTrue(runner.cancelled)
            with self.assertRaises(parallel.CancelledError):
                runner.run(["/bin/true"])
        finally:
            signal.signal(signal.SIGTERM, previous)

    @unittest.skipUnless(os.name == "posix", "POSIX process groups only")
    def test_a_signal_while_the_lock_is_held_does_not_deadlock(self) -> None:
        """The handler runs on the interrupted thread, which may already hold the lock."""
        helper = textwrap.dedent(
            """
            import signal, subprocess, sys, time
            sys.path.insert(0, sys.argv[1])
            from showcase_build.parallel import BranchRunner
            signal.signal(signal.SIGTERM, signal.SIG_DFL)
            signal.pthread_sigmask(signal.SIG_UNBLOCK, {signal.SIGTERM})
            runner = BranchRunner()
            child = subprocess.Popen(["/bin/bash", "-c", "exec -a marker-%d sleep 30" % __import__("os").getpid()],
                                     start_new_session=True)
            with runner._lock:
                runner._processes.add(child)
                print("held", flush=True)
                # The signal arrives while this thread owns the lock.
                time.sleep(30)
            """)
        coordinator = subprocess.Popen(
            [sys.executable, "-c", helper, str(ROOT / "scripts")],
            stdout=subprocess.PIPE, text=True)
        try:
            self.assertEqual(coordinator.stdout.readline().strip(), "held")
            coordinator.send_signal(signal.SIGTERM)
            coordinator.wait(timeout=10)
            self.assertIsNotNone(coordinator.returncode,
                                 "the coordinator deadlocked instead of cancelling")
        finally:
            if coordinator.poll() is None:
                coordinator.kill()
                coordinator.wait(timeout=10)
            coordinator.stdout.close()

    @unittest.skipUnless(os.name == "posix", "POSIX process groups only")
    def test_an_ignored_signal_is_not_turned_into_a_fatal_one(self) -> None:
        """An inherited SIG_IGN must survive: the coordinator keeps running."""
        helper = textwrap.dedent(
            """
            import signal, sys, time
            sys.path.insert(0, sys.argv[1])
            from showcase_build.parallel import BranchRunner
            signal.signal(signal.SIGINT, signal.SIG_IGN)
            runner = BranchRunner()
            print("ready", flush=True)
            time.sleep(30)
            """)
        coordinator = subprocess.Popen(
            [sys.executable, "-c", helper, str(ROOT / "scripts")],
            stdout=subprocess.PIPE, text=True)
        try:
            self.assertEqual(coordinator.stdout.readline().strip(), "ready")
            coordinator.send_signal(signal.SIGINT)
            # It must still be there: resetting the disposition would have killed it.
            with self.assertRaises(subprocess.TimeoutExpired):
                coordinator.wait(timeout=2)
        finally:
            coordinator.kill()
            coordinator.wait(timeout=10)

    @unittest.skipUnless(os.name == "posix", "POSIX process groups only")
    def test_sigterm_kills_a_registered_group_before_exiting(self) -> None:
        helper = textwrap.dedent(
            """
            import os, subprocess, sys, time
            sys.path.insert(0, sys.argv[1])
            from showcase_build.parallel import BranchRunner
            runner = BranchRunner()
            marker = sys.argv[2]
            child = subprocess.Popen(["/bin/bash", "-c", f"exec -a {marker} sleep 30"],
                                     start_new_session=True)
            with runner._lock:
                runner._processes.add(child)
            print("ready", flush=True)
            time.sleep(30)
            """)
        marker = f"cjdoc-signal-cleanup-{os.getpid()}"
        coordinator = subprocess.Popen(
            [sys.executable, "-c", helper, str(ROOT / "scripts"), marker],
            stdout=subprocess.PIPE, text=True)
        try:
            self.assertEqual(coordinator.stdout.readline().strip(), "ready")
            coordinator.send_signal(signal.SIGTERM)
            self.assertIsNotNone(coordinator.wait(timeout=10),
                                 "the coordinator ignored SIGTERM")
            # The detached child shares the runner's group registration, so if the
            # handler did not kill it, it is still alive now.
            deadline = time.monotonic() + 5
            alive = True
            while time.monotonic() < deadline:
                probe = subprocess.run(["pgrep", "-f", marker],
                                       capture_output=True, text=True)
                alive = bool(probe.stdout.strip())
                if not alive:
                    break
                time.sleep(0.1)
            self.assertFalse(alive, "the registered group survived the coordinator")
        finally:
            if coordinator.poll() is None:
                coordinator.kill()
                coordinator.wait(timeout=10)
            subprocess.run(["pkill", "-f", marker], check=False)


if __name__ == "__main__":
    unittest.main()
