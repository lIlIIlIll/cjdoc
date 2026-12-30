#!/usr/bin/env python3
"""Contract tests for the CI routing, gate and diagnostic-bundle scripts."""

from __future__ import annotations

import json
import ast
import re
from pathlib import Path
import shutil
import signal
import subprocess
import os
import sys
import time
import tempfile
import textwrap
import unittest
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent))

import ci_changes
import ci_diagnostics
import ci_stage
import check_test_suite as suite
import check_native_environment as native_env
import measure_paired_samples as paired
from paired_sample_report import unrecorded_axes
from release_build_parameters import usable_shell
import ci_required


class NativeDegradationContractTest(unittest.TestCase):
    def test_strict_log_requires_the_cases_and_suite_count_to_agree(self) -> None:
        with tempfile.TemporaryDirectory() as work:
            log = Path(work) / "native.log"
            command = [sys.executable, native_env.__file__, "--requirement-log", str(log), "--require-total"]
            zero = "CJDOC_TEST_VERIFIED_TOTAL 0\nCJDOC_TEST_DEGRADED_TOTAL 0\n"
            for text, expected, diagnostic in (
                ("status: " + zero, "0 0", ""),
                ("CJDOC_TEST_VERIFIED presentWorker\nCJDOC_TEST_VERIFIED_TOTAL 1\n"
                 "CJDOC_TEST_DEGRADED missingAdapter: missing adapter\nCJDOC_TEST_DEGRADED_TOTAL 1\n"
                 + zero, "1 1", ""),
                ("CJDOC_TEST_VERIFIED_TOTAL 1\nCJDOC_TEST_DEGRADED_TOTAL 0\n", None,
                 "the suites reported 1 verification(s) but printed 0 record(s)"),
                ("CJDOC_TEST_DEGRADED_TOTAL 0\n", None,
                 "native suites did not report both verified and degraded counts"),
                ("CJDOC_TEST_VERIFIED_TOTAL 0\nCJDOC_TEST_DEGRADED_TOTAL 1\n", None,
                 "the suites reported 1 degradation(s) but printed 0 record(s)"),
                ("PASSED: 2, SKIPPED: 0, ERROR: 0\n", None, "reported its own degradation count"),
            ):
                with self.subTest(text=text):
                    log.write_text(text, encoding="utf-8")
                    result = subprocess.run(command, capture_output=True, text=True, timeout=10)
                    if expected is None:
                        self.assertNotEqual(result.returncode, 0)
                        self.assertIn(diagnostic, result.stderr)
                    else:
                        self.assertEqual(result.returncode, 0, result.stderr)
                        self.assertEqual(result.stdout.strip(), expected)

    @unittest.skipUnless(os.name == "posix", "POSIX executable fixture")
    def test_cwd_comparison_rejects_degradation_on_the_repository_side(self) -> None:
        with tempfile.TemporaryDirectory() as work:
            root = Path(work)
            repo, elsewhere, target = (root / name for name in ("repo", "elsewhere", "target"))
            bin_dir = repo / "target/release/bin"
            bin_dir.mkdir(parents=True)
            (bin_dir / "chir-worker-main").touch()
            elsewhere.mkdir()
            test = target / "release/unittest_bin/cjdoc"
            test.parent.mkdir(parents=True)
            clean = ("printf '%s\\n' 'CJDOC_TEST_VERIFIED fixture' 'CJDOC_TEST_VERIFIED_TOTAL 1'"
                     " 'CJDOC_TEST_DEGRADED_TOTAL 0'\n")
            summary = "printf '%s\\n' 'PASSED: 2, SKIPPED: 0, ERROR: 0'\n"
            test.write_text("#!/bin/sh\n" + clean + summary, encoding="utf-8")
            test.chmod(0o700)
            native_env.qualify_direct(repo, target, elsewhere)
            for records, message in (
                (("CJDOC_TEST_VERIFIED_TOTAL 0", "CJDOC_TEST_DEGRADED fixture: missing dependency",
                  "CJDOC_TEST_DEGRADED_TOTAL 1"), "repository-cwd run"),
                (("CJDOC_TEST_VERIFIED fixture", "CJDOC_TEST_VERIFIED_TOTAL 1", "CJDOC_TEST_DEGRADED_TOTAL 0",
                  "CJDOC_TEST_PLATFORM_REFUSAL case: no execution"), "different platform refusals"),
                (("CJDOC_TEST_VERIFIED_TOTAL 0", "CJDOC_TEST_DEGRADED_TOTAL 0"), "different verified counts"),
            ):
                with self.subTest(records=records):
                    lines = "".join(f"printf '%s\\n' '{record}'\n" for record in records)
                    test.write_text("#!/bin/sh\nif [ \"${PWD##*/}\" = repo ]; then\n"
                                    f"{lines}else\n{clean}fi\n" + summary, encoding="utf-8")
                    with self.assertRaisesRegex(ValueError, message):
                        native_env.qualify_direct(repo, target, elsewhere)


class ChangesRoutingTest(unittest.TestCase):
    def test_docs_only_changes_skip_native_work(self) -> None:
        planned = ci_changes.classify_paths(["docs/how-to/generate-and-publish.md",
                                             "docs/tutorials/first-site.md"])
        self.assertTrue(planned["docs"])
        self.assertFalse(planned["native"])
        self.assertEqual({name for name, needed in planned["jobSet"].items() if needed}, set())

    def test_never_documentation_only_paths_force_native_work(self) -> None:
        for path in ("docs/schema/doc-ir.schema.json", "tools/chir-worker/src/main.cj",
                     "site/index.html", "tests/fixtures/projects/basic/cjpm.toml",
                     "src/main.cj", "cjpm.lock"):
            with self.subTest(path=path):
                planned = ci_changes.classify_paths([path])
                self.assertTrue(planned["native"], f"{path} must require native work")

    def test_a_document_a_gate_reads_is_not_documentation_only(self) -> None:
        """The skill reference is compared against its sources by `python-tools`.

        `docs/reference/doc-comments.md` and `README.md` feed
        `sync_api_comment_skill.py --check`, which only runs in the job a
        documentation-only change skips. Treating them as prose therefore made a
        stale skill reference unobservable.
        """
        for path in ("docs/reference/doc-comments.md", "README.md"):
            with self.subTest(path=path):
                planned = ci_changes.classify_paths([path])
                self.assertTrue(planned["jobSet"]["linux-acceptance"],
                                f"{path} is a gate input; the stage that reads it must run")

    def test_every_declared_tool_input_is_routed_to_native_work(self) -> None:
        """A new entry in a synchronizer's sources is covered without editing the table."""
        self.assertIn("docs/reference/doc-comments.md", ci_changes.tool_inputs())
        self.assertIn("README.md", ci_changes.tool_inputs())
        # The union with the showcase inventory is what keeps an example source from
        # being classified as documentation once it also becomes a gate input.
        self.assertTrue(ci_changes.tool_inputs())
        for path in sorted(ci_changes.tool_inputs()):
            with self.subTest(path=path):
                planned = ci_changes.classify_paths([path])
                self.assertTrue(planned["native"],
                                f"{path} is a tool input but classified as documentation only")

    def test_the_tool_input_inventory_is_not_a_second_list(self) -> None:
        """Growth happens in the synchronizers, so the classifier must follow them."""
        # Compare the actual maintainers' inventories to the independent static scan.
        try:
            from scripts.showcase_inputs import source_inputs
            from scripts.sync_api_comment_skill import SOURCES
        except ImportError:
            from showcase_inputs import source_inputs
            from sync_api_comment_skill import SOURCES

        self.assertLessEqual(set(SOURCES), ci_changes.tool_inputs())
        self.assertLessEqual(set(source_inputs()), ci_changes.tool_inputs())
        for path in ("docs/release-notes.md", "docs/reference/artifacts.md"):
            self.assertIn(path, ci_changes.tool_inputs(),
                          f"{path} is asserted against source truth but not routed to it")

    def test_inventory_comes_from_the_supplied_checkout_without_imports(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            repo = Path(temporary)
            scripts = repo / "scripts"
            scripts.mkdir()
            skill = scripts / "sync_api_comment_skill.py"
            showcase = scripts / "showcase_inputs.py"
            for name in ("first", "other"):
                skill.write_text(f"SOURCES = {{'docs/' + '{name}-skill.md': {{}}}}\n"
                                 "raise RuntimeError('do not import')\n", encoding="utf-8")
                showcase.write_text(f"def source_inputs(): return ['docs/{name}-site.md']\n"
                                    "raise RuntimeError('do not import')\n", encoding="utf-8")
                for path in (f"docs/{name}-skill.md", f"docs/{name}-site.md"):
                    self.assertTrue(ci_changes.classify_paths([path], repo=repo)["jobSet"]["linux-acceptance"])
                for path in ("README.md", "docs/reference/doc-comments.md", "docs/ordinary.md"):
                    self.assertFalse(ci_changes.classify_paths([path], repo=repo)["native"])
            self.assertFalse(ci_changes.classify_paths(["docs/first-site.md"], repo=repo)["native"])
            showcase.write_text("def source_inputs(): return read_config()\n", encoding="utf-8")
            with self.assertRaisesRegex(LookupError, "showcase_inputs.py"):
                ci_changes.classify_paths(["docs/other-site.md"], repo=repo)

    def test_the_page_a_stage_executes_is_not_documentation_only(self) -> None:
        """`smoke` parses the OOM page and runs the command it finds there.

        The page reads like ordinary prose, so the directory rule classified it as
        documentation-only and skipped `linux-acceptance` -- the only job that runs
        `smoke`, and therefore the only job that could notice the remedy stopped
        working. The ordinary how-to beside it stays documentation.
        """
        planned = ci_changes.classify_paths(["docs/how-to/troubleshoot.md"])
        self.assertTrue(planned["native"],
                        "the executed page is a gate input, not reader-only prose")
        for job in ci_changes.ALL_JOBS:
            with self.subTest(job=job):
                self.assertTrue(planned["jobSet"][job],
                                f"{job} must run for a change to the executed remedy")
        ordinary = ci_changes.classify_paths(["docs/how-to/generate-and-publish.md"])
        self.assertFalse(ordinary["native"])
        self.assertEqual({name for name, needed in ordinary["jobSet"].items() if needed}, set())

    def test_heap_guide_changes_run_the_smoke_stage(self) -> None:
        for path in ("docs/how-to/troubleshoot.md", "docs/reference/states-and-limits.md"):
            with self.subTest(path=path):
                self.assertIn(path, ci_changes.declared_tool_inputs())
                self.assertTrue(ci_changes.classify_paths([path])["jobSet"]["linux-acceptance"])

    def test_a_new_gate_tool_routes_its_declared_docs_without_importing_it(self) -> None:
        guide = "docs/how-to/new-guide.md"
        self.assertFalse(ci_changes.classify_paths([guide])["native"], "a fixture name alone is not a gate input")
        with tempfile.TemporaryDirectory() as temporary:
            scripts = Path(temporary)
            (scripts / "new_gate_tool.py").write_text(
                f"DOC_INPUTS: tuple[str, ...] = ({guide!r},)\nraise RuntimeError('do not import')\n",
                encoding="utf-8")
            nested = scripts / "showcase_contract" / "checks"
            nested.mkdir(parents=True)
            other = "docs/how-to/nested-guide.md"
            (nested / "guide.py").write_text(
                f"DOC_INPUTS = [{other!r}]\nraise RuntimeError('do not import')\n", encoding="utf-8")
            with mock.patch.object(ci_changes, "__file__", str(scripts / "ci_changes.py")):
                for path in (guide, other):
                    with self.subTest(path=path):
                        self.assertTrue(ci_changes.classify_paths([path])["jobSet"]["linux-acceptance"])
                self.assertFalse(ci_changes.classify_paths(
                    ["docs/how-to/generate-and-publish.md"])["jobSet"]["linux-acceptance"])

    def test_showcase_contract_routes_registered_and_checkout_reads_not_fixture_copies(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            repo = Path(temporary)
            scripts = repo / "scripts"
            scripts.mkdir()
            checks = repo / "tests/showcase_contract"
            checks.mkdir(parents=True)
            (checks / "test_policy.py").write_text(textwrap.dedent("""\
                from pathlib import Path
                import tempfile
                ROOT = Path(__file__).resolve().parents[2]
                DOC_INPUTS = ('docs/registered.md',)
                DOCS = ROOT / 'docs'
                class Policy:
                    def fixture(self):
                        folder = Path(tempfile.mkdtemp())
                        return folder / 'repo', folder / 'site'
                    def test_policy(self):
                        repo, site = self.fixture()
                        (repo / 'docs/fixture.md').read_text()
                        page = site / 'docs/tutorials/first-site.md'
                        (page.parent / link).read_bytes()
                        directory = DOCS / 'reference'
                        (directory / 'checkout.md').read_text()
                        Path('docs/direct.md').read_bytes()
                raise RuntimeError('do not import')
            """), encoding="utf-8")
            with mock.patch.object(ci_changes, "__file__", str(scripts / "ci_changes.py")):
                for path, required in (("docs/registered.md", True), ("docs/reference/checkout.md", True),
                                       ("docs/direct.md", True), ("docs/fixture.md", False),
                                       ("docs/tutorials/first-site.md", False)):
                    with self.subTest(path=path), mock.patch.object(ci_changes, "diff_paths", return_value=[path]):
                        plan = ci_changes.plan_for(repo, "base", "head", "pull_request", "")
                        self.assertEqual(plan["mode"], "classified")
                        for result in (ci_changes.classify_paths([path]), plan):
                            self.assertEqual(result["jobSet"]["linux-acceptance"], required)

    def test_showcase_helpers_route_checkout_reads_not_fixture_paths(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            repo = Path(temporary)
            checks = repo / "tests/showcase_contract"
            checks.mkdir(parents=True)
            scripts = repo / "scripts"
            scripts.mkdir()
            (scripts / "guide_reader.py").write_text(
                "DOC_INPUTS = ('docs/other.md',)\ndef read(path): return path.read_bytes()\n", encoding="utf-8")
            (scripts / "test_script.py").write_text(textwrap.dedent("""\
                from pathlib import Path
                class Policy:
                    def check(self, path):
                        return Path(path).read_text()
                    def test_page(self):
                        def load(path): return Path(path).read_bytes()
                        self.check('docs/reference/script-method.md')
                        load('docs/reference/script-nested.md')
            """), encoding="utf-8")
            (checks / "support.py").write_text(textwrap.dedent("""\
                from pathlib import Path
                ROOT = Path(__file__).resolve().parents[2]
                GUIDE = ROOT / 'docs/reference/constant.md'
                def load(path):
                    return path.read_bytes()
                raise RuntimeError('do not import')
            """), encoding="utf-8")
            (checks / "test_guide.py").write_text(textwrap.dedent("""\
                from pathlib import Path
                from support import load
                ROOT = Path(__file__).resolve().parents[2]
                def read_guide(path):
                    return path.read_text()
                def forward(page):
                    load(path=page)
                read_guide(ROOT / 'docs/reference/new-guide.md')
                read_guide(path=ROOT / 'docs/reference/keyword.md')
                (Path.cwd() / 'docs/reference/cwd.md').read_text()
                read_guide(Path() / 'docs/reference/relative-root.md')
                import os
                read_guide(Path(os.getcwd()) / 'docs/reference/getcwd.md')
                forward(ROOT / 'docs/reference/imported.md')
                for page in ('docs/reference/relative.md',):
                    read_guide(Path(page))
                read_guide(temporary / 'docs/reference/fixture.md')
                forward(Path('https://example.test/docs/reference/url.md'))
                print(ROOT / 'docs/reference/message.md')
                (ROOT / 'docs/reference/output.md').open('w')
                open('docs/reference/written.md', mode='wb')
                Path('docs/reference/created.md').write_text('fixture')
                list((temporary / 'docs/reference').iterdir())
            """), encoding="utf-8")
            (checks / "test_alias.py").write_text(
                "from .support import ROOT, load\nload(ROOT / 'docs/reference/alias.md')\n", encoding="utf-8")
            (checks / "test_constant.py").write_text("from .support import GUIDE\nGUIDE.read_text()\n",
                                                     encoding="utf-8")
            (checks / "test_methods.py").write_text(textwrap.dedent("""\
                from support import ROOT
                from scripts.guide_reader import read
                class Example:
                    def test_guide(self):
                        def inner(path): return path.read_bytes()
                        inner(ROOT / 'docs/reference/nested.md')
                        self.check(ROOT / 'docs/reference/method.md')
                        self.load(ROOT / 'docs/reference/static.md')
                        read(ROOT / 'docs/reference/tool.md')
                    def check(self, path): return path.read_text()
                    @staticmethod
                    def load(path): return path.read_text()
            """), encoding="utf-8")
            inputs = ("new-guide", "keyword", "imported", "relative", "alias", "constant",
                      "nested", "method", "static", "tool", "cwd", "relative-root", "getcwd",
                      "script-method", "script-nested")
            for name in (*inputs, "fixture", "url", "message", "output", "written", "created"):
                path = f"docs/reference/{name}.md"
                with self.subTest(path=path), mock.patch.object(ci_changes, "diff_paths", return_value=[path]):
                    plan = ci_changes.plan_for(repo, "base", "head", "pull_request", "")
                    self.assertEqual(plan["mode"], "classified")
                    self.assertEqual(plan["jobSet"]["linux-acceptance"], name in inputs)
            (checks / "test_inventory.py").write_text(
                "from support import ROOT\nlist((ROOT / 'docs/reference').iterdir())\n", encoding="utf-8")
            with self.assertRaisesRegex(LookupError, "dynamic documentation read"):
                ci_changes.classify_paths(["docs/reference/deleted.md"], repo=repo)

    def test_subprocess_file_arguments_are_gate_inputs(self) -> None:
        for folder in ("scripts", "tests/showcase_contract"):
            with self.subTest(folder=folder), tempfile.TemporaryDirectory() as temporary:
                repo = Path(temporary)
                tests = repo / folder
                tests.mkdir(parents=True)
                (tests / "test_consumer.py").write_text(textwrap.dedent("""\
                    import subprocess as sp
                    from subprocess import check_output as capture
                    from pathlib import Path
                    DOC_INPUTS = ('docs/other.md',)
                    def test_files():
                        capture(['grep', 'required', 'docs/guide.md'])
                        sp.run(['tool', '--input=docs/option.md', '-i=docs/a=b.md'])
                        capture(['tool', '--input=docs/fixture.md'], cwd='build')
                        sp.call(['tool', f'--input={Path.cwd()}/docs/absolute.md'], cwd='build')
                        command = ['cat', 'docs/nested.md']
                        sp.run(args=command, cwd=Path.cwd(), check=True)
                        sp.check_call(['cat', 'docs/fixture.md'], cwd='build')
                        sp.Popen(['tool'], env={'LABEL': 'docs/label.md'})
                """), encoding="utf-8")
                # No other docs literal or declaration should be needed to trigger the scan.
                (tests / "test_option.py").write_text(
                    "import subprocess\nsubprocess.run(['tool', '--input=docs/only.md'])\n", encoding="utf-8")
                inputs = ("guide", "nested", "option", "a=b", "absolute", "only")
                for filename in (*inputs, "fixture", "label", "unrelated"):
                    path = f"docs/{filename}.md"
                    plan = ci_changes.classify_paths([path], repo=repo)
                    self.assertEqual(plan["jobSet"]["linux-acceptance"], filename in inputs)

    def test_shell_document_inputs_include_redirects_and_quoted_names(self) -> None:
        for folder in ("scripts", "tests/showcase_contract"):
            with self.subTest(folder=folder), tempfile.TemporaryDirectory() as temporary:
                repo = Path(temporary)
                scripts = repo / "scripts"
                scripts.mkdir()
                (scripts / "inventory.py").write_text("DOC_INPUTS = ('docs/other.md',)", encoding="utf-8")
                tests = repo / folder
                tests.mkdir(parents=True, exist_ok=True)
                (tests / "test_shell.py").write_text(textwrap.dedent("""\
                    import subprocess
                    from pathlib import Path
                    subprocess.run(['sh', '-c', 'cat "$1"', 'sh', f'{Path.cwd()}/docs/with spaces.md'], cwd='tests')
                    subprocess.run(f'cat < "{Path.cwd()}/docs/from-root.md"', cwd='tests', shell=True)
                    subprocess.run('cat < docs/new.md', shell=True)
                    subprocess.run('cat \\x5c\\ndocs/continued.md', shell=True)
                    subprocess.run('# docs/ignored.md \\x5c\\ncat docs/after.md', shell=True)
                    subprocess.check_output(['sh', '-c', 'cat <"docs/quoted name.md"'])
                    subprocess.run(['bash', '-lc', 'cat ../docs/up.md'], cwd='tests')
                    subprocess.run('cat docs/fixture.md', cwd='tests', shell=True)
                    subprocess.run(['tool', 'not a file docs/message.md'])
                """), encoding="utf-8")
                inputs = ("new", "quoted name", "up", "with spaces", "from-root", "continued", "after")
                for name in (*inputs, "fixture", "message", "unrelated", "with", "ignored"):
                    plan = ci_changes.classify_paths([f"docs/{name}.md"], repo=repo)
                    self.assertEqual(plan["jobSet"]["linux-acceptance"], name in inputs, name)
                (tests / "test_variable.py").write_text(
                    "import subprocess\nsubprocess.run('cat docs/$name.md', shell=True)\n", encoding="utf-8")
                with self.assertRaisesRegex(LookupError, "dynamic documentation read"):
                    ci_changes.classify_paths(["docs/deleted.md"], repo=repo)

    def test_shell_stages_route_inputs_without_executing_the_gate(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            repo = Path(temporary)
            scripts = repo / "scripts"
            scripts.mkdir()
            (scripts / "inventory.py").write_text("DOC_INPUTS = ('docs/other.md',)\n", encoding="utf-8")
            (repo / "docs").mkdir()
            for name in ("policy", "two words", "third", "fourth"):
                (repo / f"docs/{name}.md").write_text(name + "\n", encoding="utf-8")
            stage = scripts / "check_cli.sh"
            stage.write_text(textwrap.dedent("""\
                set -eu
                repo=$PWD
                cat docs/policy.md  # docs/comment.md
                cat < "${repo}/docs/two words.md"
                guide=./docs/third.md
                cat "$guide"
                guide_dir="${repo}/docs"
                cat "${guide_dir}/fourth.md"
                touch executed
            """), encoding="utf-8")
            for name in ("policy", "two words", "third", "fourth", "comment", "ordinary"):
                plan = ci_changes.classify_paths([f"docs/{name}.md"], repo=repo)
                self.assertEqual(plan["jobSet"]["linux-acceptance"], name not in ("comment", "ordinary"), name)
            self.assertFalse((repo / "executed").exists())
            if shell := usable_shell():
                output = subprocess.check_output([shell, "scripts/check_cli.sh"], cwd=repo, text=True)
                self.assertEqual(output.splitlines(), ["policy", "two words", "third", "fourth"])
            stage.write_bytes(b"true # docs/comment.md \\\ncat docs/po\\\nlicy.md\n")
            if shell:
                output = subprocess.check_output([shell, "scripts/check_cli.sh"], cwd=repo, text=True)
                self.assertEqual(output, "policy\n")
            self.assertTrue(ci_changes.classify_paths(["docs/policy.md"], repo=repo)["native"])
            self.assertFalse(ci_changes.classify_paths(["docs/comment.md"], repo=repo)["native"])
            stage.write_text('guide_dir="${repo}/docs"\ncat "$guide_dir/fourth.md"\n', encoding="utf-8")
            (repo / "docs/fourth.md").unlink()
            self.assertTrue(ci_changes.classify_paths(["docs/fourth.md"], repo=repo)["native"])
            stage.write_text('cat docs/policy.md\n', encoding="utf-8")
            (repo / "docs/policy.md").unlink()
            self.assertTrue(ci_changes.classify_paths(["docs/policy.md"], repo=repo)["native"])
            stage.write_text('cat "docs/$name.md"\n', encoding="utf-8")
            with self.assertRaisesRegex(LookupError, "dynamic documentation read"):
                ci_changes.classify_paths(["docs/new.md"], repo=repo)

    def test_shell_directory_operands_cover_relative_reads_and_deletions(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            repo = Path(temporary)
            scripts = repo / "scripts"
            scripts.mkdir()
            (scripts / "inventory.py").write_text("DOC_INPUTS = ('docs/other.md',)\n", encoding="utf-8")
            page = repo / "docs/guide/policy.md"
            page.parent.mkdir(parents=True)
            page.write_text("required\n", encoding="utf-8")
            stage = scripts / "check_cli.sh"
            stage.write_text('dir=docs/guide\n(cd "$dir" && grep -Fxq required policy.md)\n', encoding="utf-8")
            if shell := usable_shell():
                subprocess.run([shell, "scripts/check_cli.sh"], cwd=repo, check=True)
            for present in (True, False):
                if not present:
                    page.unlink()
                with self.subTest(present=present):
                    self.assertTrue(ci_changes.classify_paths(["docs/guide/policy.md"], repo=repo)["native"])
                    self.assertFalse(ci_changes.classify_paths(["docs/guides/policy.md"], repo=repo)["native"])
            for script in (
                "bash -c 'cd docs/guide && grep -Fxq required policy.md'",
                '''env sh -ec 'cat "docs/guide/policy.md"' ''',
                '''true && bash --norc -c "sh -c 'cd docs/guide && cat policy.md'"''',
            ):
                with self.subTest(script=script):
                    stage.write_text(script + "\n", encoding="utf-8")
                    page.write_text("required\n", encoding="utf-8")
                    if shell:
                        subprocess.run([shell, "scripts/check_cli.sh"], cwd=repo, check=True, capture_output=True)
                    page.unlink()
                    self.assertTrue(ci_changes.classify_paths(["docs/guide/policy.md"], repo=repo)["native"])
                    self.assertFalse(ci_changes.classify_paths(["docs/guides/policy.md"], repo=repo)["native"])
            for separator in ("", "';'", '"&&"', r"\|"):
                stage.write_text(f"printf '%s' {separator} bash -c 'cd docs && cat policy.md'\n", encoding="utf-8")
                self.assertFalse(ci_changes.classify_paths(["docs/guide/policy.md"], repo=repo)["native"])
            stage.write_text("(cd docs && grep -Fxq required policy.md)\n", encoding="utf-8")
            self.assertTrue(ci_changes.classify_paths(["docs/policy.md"], repo=repo)["native"])
            stage.unlink()
            (scripts / "test_child.py").write_text(
                "import subprocess\nsubprocess.run('cd docs && cat policy.md', shell=True)\n", encoding="utf-8")
            self.assertTrue(ci_changes.classify_paths(["docs/policy.md"], repo=repo)["native"])

    def test_inline_python_reads_route_relative_to_the_child(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            repo = Path(temporary)
            (repo / "scripts").mkdir()
            (repo / "docs/how-to").mkdir(parents=True)
            (repo / "tests/docs").mkdir(parents=True)
            consumer = repo / "scripts/driver.py"
            consumer.write_text(textwrap.dedent("""\
                import subprocess, sys
                DOC_INPUTS = ('docs/other.md',)
                code = "from pathlib import Path; Path('docs/how-to/policy.md').read_text()"
                subprocess.run([sys.executable, '-c', code], check=True)
                subprocess.run([sys.executable, '-X', 'dev', '-W', 'ignore', '-c',
                                "from pathlib import Path; Path('docs/options.md').read_text()"], check=True)
                subprocess.run([sys.executable, '-c', "open('../docs/input.md').read(); open('docs/local.md').read()"],
                               cwd='tests', check=True)
                subprocess.run([sys.executable, '-c', "print('docs/label.md')", "open('docs/argument.md')"], check=True)
            """), encoding="utf-8")
            for path in ("docs/how-to/policy.md", "docs/input.md", "docs/options.md", "tests/docs/local.md"):
                (repo / path).write_text("content", encoding="utf-8")
            subprocess.run([sys.executable, consumer], cwd=repo, check=True, capture_output=True)
            (repo / "docs/how-to/policy.md").unlink()
            failed = subprocess.run([sys.executable, consumer], cwd=repo, capture_output=True)
            self.assertNotEqual(failed.returncode, 0)
            for name in ("how-to/policy", "input", "options", "local", "label", "argument", "ordinary"):
                plan = ci_changes.classify_paths([f"docs/{name}.md"], repo=repo)
                self.assertEqual(plan["native"], name in ("how-to/policy", "input", "options"), name)

    def test_child_cwd_only_rebases_relative_document_arguments(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            repo = Path(temporary)
            checks = repo / "tests/showcase_contract"
            checks.mkdir(parents=True)
            (repo / "docs").mkdir()
            (repo / "tests/docs").mkdir()
            (checks / "test_consumer.py").write_text(textwrap.dedent("""\
                import os, subprocess, sys
                from pathlib import Path
                DOC_INPUTS = ('docs/other.md',)
                root = Path(__file__).resolve().parents[2]
                files = [str(Path.cwd() / 'docs/absolute.md'), root / 'docs/root.md',
                         str(Path.cwd().resolve() / 'docs/policy.md'),
                         Path('docs/resolved.md').resolve(), os.path.abspath('docs/abspath.md'),
                         '../docs/parent.md', 'docs/local.md',
                         (Path.cwd() / 'docs/relative.md').relative_to(Path.cwd())]
                subprocess.run([sys.executable, '-c',
                    'import sys; print(*(open(p).read() for p in sys.argv[1:]))', *files],
                    cwd='tests', check=True)
            """), encoding="utf-8")
            checkout = ("absolute", "root", "policy", "resolved", "abspath", "parent")
            local = ("local", "relative")
            for name in (*checkout, *local):
                for base, label in ((repo, "checkout"), (repo / "tests", "child")):
                    (base / f"docs/{name}.md").write_text(label, encoding="utf-8")
            output = subprocess.check_output([sys.executable, checks / "test_consumer.py"], cwd=repo, text=True)
            self.assertEqual(output.split(), ["checkout"] * len(checkout) + ["child"] * len(local))
            for name in (*checkout, *local):
                path = f"docs/{name}.md"
                self.assertEqual(ci_changes.classify_paths([path], repo=repo)["jobSet"]["linux-acceptance"],
                                 name in checkout, path)

    def test_normalized_checkout_paths_still_select_linux_acceptance(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            repo = Path(temporary)
            for folder in ("scripts", "tests/showcase_contract"):
                tests = repo / folder
                tests.mkdir(parents=True)
                (tests / "test_reads.py").write_text(textwrap.dedent(f"""\
                    import os
                    from os.path import realpath as resolve
                    from os import fspath as filename, open as descriptor
                    from io import open as open_text
                    from pathlib import Path
                    DOC_INPUTS = ('docs/other.md',)
                    def check_directory(path):
                        current = Path(path.anchor)
                        for part in path.parts:
                            current = current / part
                            current.lstat()
                    def read():
                        check_directory(Path(os.path.abspath('docs/schema')))
                        Path(os.path.abspath('docs/{tests.name}/absolute.md')).read_text()
                        open(filename(Path('docs/{tests.name}/filename.md')))
                        path = Path.cwd() / 'docs/{tests.name}'
                        open((path / 'posix.md').as_posix())
                        open((path / 'bytes.md').as_posix().encode())
                        open_text('docs/{tests.name}/alias.md', encoding='utf-8')
                        open((path / 'native.md').__fspath__())
                        open(os.fsencode((path / 'encoded.md').relative_to(Path.cwd())))
                        descriptor('docs/{tests.name}/descriptor.md', os.O_RDONLY)
                        open(resolve('docs/{tests.name}/resolved.md'))
                        open(os.path.normpath('docs/{tests.name}/sub/../normalized.md'))
                """), encoding="utf-8")
                for name in ("absolute", "resolved", "normalized", "filename", "descriptor",
                             "posix", "native", "encoded", "bytes", "alias"):
                    path = f"docs/{tests.name}/{name}.md"
                    self.assertTrue(ci_changes.classify_paths([path], repo=repo)["jobSet"]["linux-acceptance"])
            self.assertFalse(ci_changes.classify_paths(["docs/how-to/generate-and-publish.md"], repo=repo)["native"])

    def test_copied_inputs_include_removed_children_but_not_copy_destinations(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            repo = Path(temporary)
            tests = repo / "tests/showcase_contract"
            tests.mkdir(parents=True)
            (tests / "test_copy.py").write_text(textwrap.dedent("""\
                from pathlib import Path
                import shutil as files
                from shutil import copyfile as copy
                DOC_INPUTS = ('docs/other.md',)
                def test_copy(self):
                    copy(src=Path.cwd() / 'docs/source.md', dst=self.output)
                    files.copytree(Path('docs/assets/brand'), self.output)
                    files.copy2(self.output, Path('docs/destination.md'))
                    files.copytree(self.output / 'docs/fixture', self.other)
            """), encoding="utf-8")
            for path, required in (("source.md", True), ("assets/brand/nested/removed.svg", True),
                                   ("assets/brand-old/other.svg", False), ("destination.md", False),
                                   ("fixture/item.md", False), ("how-to/generate-and-publish.md", False)):
                with self.subTest(path=path):
                    result = ci_changes.classify_paths(["docs/" + path], repo=repo)
                    self.assertEqual(result["jobSet"]["linux-acceptance"], required)

    def test_bound_readers_route_only_called_checkout_inputs(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            repo = Path(temporary)
            checks = repo / "tests/showcase_contract"
            checks.mkdir(parents=True)
            policy = checks / "test_policy.py"
            policy.write_text(textwrap.dedent("""\
                from pathlib import Path
                from tempfile import TemporaryDirectory
                DOC_INPUTS = ('docs/other.md',)
                read_guide = (Path.cwd() / 'docs/how-to/new-guide.md').read_text
                read_guide()
                path = Path('docs/how-to/captured.md')
                capture = path.read_text
                path = Path('docs/how-to/generate-and-publish.md')
                capture()
                unused = Path('docs/how-to/unused.md').read_bytes
                reader = Path('docs/how-to/replaced.md').read_text
                reader = Path('docs/how-to/bytes.md').read_bytes
                reader()
                def test_page():
                    page = Path('docs/how-to/stream.md')
                    stream = page.open
                    page = Path('docs/how-to/other.md')
                    with stream('rb') as source:
                        source.read()
                    output = page.open
                    output(mode='wb')
                    read = Path('docs/how-to/update.md').open
                    read('w+')
                    read = Path('docs/how-to/alias.md').open
                    alias = read
                    read = Path('docs/how-to/discarded.md').read_text
                    read = print
                    read('message')
                    alias()
                    with TemporaryDirectory() as tmp:
                        load = (Path(tmp) / 'docs/how-to/fixture.md').read_text
                        load()
            """), encoding="utf-8")
            inputs = ("new-guide", "bytes", "stream", "update", "alias", "captured")
            for name in (*inputs, "unused", "replaced", "other", "discarded", "fixture", "generate-and-publish"):
                with self.subTest(name=name):
                    plan = ci_changes.classify_paths([f"docs/how-to/{name}.md"], repo=repo)
                    self.assertEqual(plan["jobSet"]["linux-acceptance"], name in inputs)
            with policy.open("a", encoding="utf-8") as source:
                source.write("read = (Path('docs/how-to') / name).read_bytes\nread()\n")
            with self.assertRaisesRegex(LookupError, "dynamic documentation read"):
                ci_changes.classify_paths(["docs/how-to/deleted.md"], repo=repo)

    def test_showcase_navigation_checks_presence_not_page_content(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            repo = Path(temporary)
            (repo / "scripts").mkdir()
            (repo / "scripts/inputs.py").write_text("DOC_INPUTS = ('docs/other.md',)\n", encoding="utf-8")
            checks = repo / "tests/showcase_contract"
            checks.mkdir(parents=True)
            reader = Path(__file__).resolve().parents[1] / "tests/showcase_contract/test_reader_ui.py"
            shutil.copyfile(reader, checks / reader.name)
            for path in ("docs/how-to/generate-and-publish.md", "docs/tutorials/first-site.md",
                         "docs/getting-started/install.md"):
                page = repo / path
                page.parent.mkdir(parents=True, exist_ok=True)
                page.write_text("new text", encoding="utf-8")
                with self.subTest(path=path), mock.patch.object(ci_changes, "diff_paths", return_value=[path]):
                    for missing in (False, True):
                        if missing:
                            page.rename(page.with_suffix(".moved"))
                        plan = ci_changes.plan_for(repo, "base", "head", "pull_request", "")
                        self.assertEqual(plan["mode"], "classified")
                        for result in (ci_changes.classify_paths([path], repo=repo), plan):
                            self.assertEqual(result["jobSet"]["linux-acceptance"], missing)
                            self.assertEqual(result["native"], missing)

    def test_unregistered_presence_checks_cannot_miss_deleted_inputs(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            repo = Path(temporary)
            (repo / "scripts").mkdir()
            checks = repo / "tests/showcase_contract"
            checks.mkdir(parents=True)
            (repo / "docs").mkdir()
            policy = repo / "docs/policy.md"
            policy.write_text("required", encoding="utf-8")
            test = checks / "test_policy.py"
            test.write_text(textwrap.dedent("""\
                import os
                from os.path import isfile as present
                from pathlib import Path
                DOC_INPUTS = ('docs/other.md',)
                DOC_FILE_TARGETS = ('docs/link.md', 'docs/bytes.md')
                root = Path.cwd()
                assert (root / 'docs' / 'policy.md').is_file()
                assert not (root / 'docs/absent.md').exists()
                assert not os.path.exists('docs/exists.md')
                assert not present('docs/alias.md')
                probe = Path('docs/bound.md').is_file
                assert not probe()
                assert Path('docs/link.md').is_file()
                assert Path('docs/bytes.md').stat().st_size > 0
            """), encoding="utf-8")
            for name in ("link", "bytes"):
                (repo / f"docs/{name}.md").write_text(name, encoding="utf-8")
            subprocess.run([sys.executable, str(test)], cwd=repo, check=True)
            policy.unlink()
            failed = subprocess.run([sys.executable, str(test)], cwd=repo, capture_output=True, text=True)
            self.assertIn("AssertionError", failed.stderr)
            for name in ("policy", "absent", "exists", "alias", "bound", "link", "bytes", "ordinary"):
                with self.subTest(name=name):
                    job = ci_changes.classify_paths([f"docs/{name}.md"], repo=repo)["jobSet"]
                    self.assertEqual(job["linux-acceptance"], name not in ("link", "ordinary"))
            directory = repo / "docs/check-inputs"
            directory.mkdir()
            only = directory / "only.md"
            only.touch()
            test.write_text(textwrap.dedent("""\
                from pathlib import Path
                from os.path import isdir as present
                DOC_INPUTS = ('docs/other.md',)
                assert Path('docs/check-inputs').is_dir()
                probe = Path('docs/missing').is_dir
                assert not probe()
                assert not present('docs/absent')
                assert not Path('docs/reference/samples').exists()
                assert not Path('docs/reference/removed').exists()
            """), encoding="utf-8")
            subprocess.run([sys.executable, str(test)], cwd=repo, check=True)
            only.unlink()
            directory.rmdir()
            failed = subprocess.run([sys.executable, str(test)], cwd=repo, capture_output=True, text=True)
            self.assertIn("AssertionError", failed.stderr)
            for name in ("check-inputs", "missing", "absent", "check-inputs-old"):
                plan = ci_changes.classify_paths([f"docs/{name}/only.md"], repo=repo)
                self.assertEqual(plan["native"], name != "check-inputs-old", name)
            for name in ("samples", "removed", "ordinary"):
                plan = ci_changes.classify_paths([f"docs/reference/{name}/only.md"], repo=repo)
                self.assertEqual(plan["native"], name != "ordinary", name)
            test.write_text("from pathlib import Path\n(Path.cwd() / 'docs' / name).is_file()\n", encoding="utf-8")
            with self.assertRaisesRegex(LookupError, "dynamic documentation read"):
                ci_changes.classify_paths(["docs/deleted.md"], repo=repo)

    def test_showcase_setup_attributes_route_file_and_directory_presence(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            repo = Path(temporary)
            (repo / "scripts").mkdir()
            checks = repo / "tests/showcase_contract"
            checks.mkdir(parents=True)
            directory = repo / "docs/guide-dir"
            directory.mkdir(parents=True)
            guide = repo / "docs/guide.md"
            guide.write_text("guide", encoding="utf-8")
            (repo / "docs/class.md").write_text("class", encoding="utf-8")
            alias = repo / "docs/alias.md"
            alias.write_text("alias", encoding="utf-8")
            only = directory / "only.md"
            only.touch()
            test = checks / "test_setup.py"
            test.write_text(textwrap.dedent("""\
                import tempfile
                from pathlib import Path
                import unittest
                DOC_INPUTS = ('docs/other.md',)
                class SetupTests(unittest.TestCase):
                    @classmethod
                    def setUpClass(cls):
                        cls.docs = Path.cwd() / 'docs'
                        cls.class_guide = cls.docs / 'class.md'
                    def setUp(self):
                        self.temporary = tempfile.TemporaryDirectory()
                        self.addCleanup(self.temporary.cleanup)
                        docs = Path.cwd() / 'docs'
                        guide = docs / 'guide.md'
                        self.guide = guide
                        self.source = docs / 'alias.md'
                        alias = self.source
                        self.alias = alias
                        self.folder = self.docs / 'guide-dir'
                        self.fixture = Path(self.temporary.name) / 'docs' / 'fixture.md'
                        self.plain = docs / 'ordinary.md'
                        self.unread = docs / 'unread.md'
                    def test_presence(self):
                        self.assertTrue(self.guide.is_file())
                        self.assertTrue(self.alias.is_file())
                        self.assertTrue(self.class_guide.is_file())
                        self.assertTrue(self.folder.is_dir())
                        self.assertFalse(self.fixture.exists())
                        print(self.plain)
                class Other(unittest.TestCase):
                    def test_isolated(self):
                        if hasattr(self, 'unread'):
                            self.assertFalse(self.unread.exists())
                        self.assertFalse(hasattr(self, 'guide'))
                if __name__ == '__main__':
                    unittest.main()
            """), encoding="utf-8")
            passed = subprocess.run([sys.executable, str(test)], cwd=repo, capture_output=True, text=True, check=True)
            self.assertEqual(suite.positive_unittest_counts(passed.stderr), [2])
            guide.unlink()
            failed = subprocess.run([sys.executable, str(test)], cwd=repo, capture_output=True, text=True)
            self.assertIn("AssertionError", failed.stderr)
            guide.write_text("guide", encoding="utf-8")
            alias.unlink()
            failed = subprocess.run([sys.executable, str(test)], cwd=repo, capture_output=True, text=True)
            self.assertIn("AssertionError", failed.stderr)
            for path, required in (("docs/guide.md", True), ("docs/class.md", True), ("docs/alias.md", True),
                                   ("docs/guide-dir/only.md", True), ("docs/guide-dir/removed.md", True),
                                   ("docs/guide-directory/other.md", False), ("docs/fixture.md", False),
                                   ("docs/ordinary.md", False), ("docs/unread.md", False),
                                   ("docs/other.md", True)):
                with self.subTest(path=path):
                    result = ci_changes.classify_paths([path], repo=repo)
                    self.assertEqual(result["jobSet"]["linux-acceptance"], required, path)
            alias.write_text("alias", encoding="utf-8")
            only.unlink()
            directory.rmdir()
            failed = subprocess.run([sys.executable, str(test)], cwd=repo, capture_output=True, text=True)
            self.assertIn("AssertionError", failed.stderr)
            self.assertTrue(ci_changes.classify_paths(
                ["docs/guide-dir/only.md"], repo=repo)["jobSet"]["linux-acceptance"])

    def test_helper_reads_route_the_actual_argument(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            scripts = Path(temporary) / "scripts"
            scripts.mkdir()
            (scripts / "new_tool.py").write_text(textwrap.dedent("""\
                from pathlib import Path
                DOC_INPUTS = ('docs/reference/configuration.md',)
                repo = Path('.')

                def read_guide(path):
                    print((repo / path).read_text())

                def forward(path):
                    local_path = path
                    read_guide(path=local_path)

                read_guide('docs/reference/new-policy.md')
                read_guide(path='docs/reference/keyword-policy.md')
                forward('docs/reference/nested-policy.md')

                def check_global():
                    print(open(path).read())
                for path in ("docs/reference/first.md",):
                    check_global()
                for path in ("docs/reference/second.md",):
                    check_global()

                @register(Path("docs/reference/decorator.md").read_bytes())
                def check(text=Path("docs/reference/default.md").read_text()):
                    return text
            """), encoding="utf-8")
            with mock.patch.object(ci_changes, "__file__", str(scripts / "ci_changes.py")):
                for path in ("docs/reference/new-policy.md", "docs/reference/keyword-policy.md",
                             "docs/reference/nested-policy.md", "docs/reference/default.md",
                             "docs/reference/decorator.md", "docs/reference/first.md", "docs/reference/second.md"):
                    with self.subTest(path=path):
                        self.assertTrue(ci_changes.classify_paths([path])["jobSet"]["linux-acceptance"])
                ordinary = ci_changes.classify_paths(["docs/how-to/generate-and-publish.md"])
                self.assertFalse(ordinary["native"])
                self.assertEqual({name for name, needed in ordinary["jobSet"].items() if needed}, set())

                (scripts / "new_tool.py").write_text(textwrap.dedent("""\
                    from pathlib import Path
                    def read_input(*parts):
                        return Path(*parts).read_text()
                    def read_labeled(label, *parts):
                        print(label)
                        return Path(*parts).read_text()
                    read_input('docs', 'reference', 'new-policy.md')
                    read_input('docs/reference/single-policy.md')
                    read_labeled('docs/reference/ordinary.md', 'docs', 'reference', 'labeled-policy.md')
                """), encoding="utf-8")
                (scripts / "declared.py").write_text("DOC_INPUTS = ('docs/reference/configuration.md',)\n",
                                                     encoding="utf-8")
                for name in ("new-policy", "single-policy", "labeled-policy", "ordinary"):
                    path = f"docs/reference/{name}.md"
                    with self.subTest(path=path), mock.patch.object(ci_changes, "diff_paths", return_value=[path]):
                        classified = ci_changes.classify_paths([path])
                        plan = ci_changes.plan_for(scripts.parent, "base", "head", "pull_request", "")
                        self.assertEqual(plan["mode"], "classified")
                        for result in (classified, plan):
                            self.assertEqual(result["jobSet"]["linux-acceptance"], name != "ordinary")

    def test_imported_document_roots_route_the_consuming_file(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            scripts = Path(temporary)
            (scripts / "locations.py").write_text(textwrap.dedent("""\
                from pathlib import Path
                DOC_INPUTS = ("docs/other.md",)
                DOC_ROOT = Path("docs")
                raise RuntimeError("do not import")
            """), encoding="utf-8")
            (scripts / "alternative.py").write_text(
                'from pathlib import Path\nDOC_ROOT = Path("docs/how-to")\n', encoding="utf-8")
            (scripts / "gate.py").write_text(textwrap.dedent("""\
                from pathlib import Path
                from helper import read_from
                from bridge import ROOT, read_page
                import scripts.helper as pages
                read_from(Path('docs'), 'how-to/new.md')
                read_page(Path('docs'), relative='via-bridge.md')
                pages.read_from(Path('docs'), 'module.md')
                pages.location(Path('docs'), 'how-to').joinpath('returned.md').read_bytes()
                (ROOT / 'reexported.md').read_text()
                from locations import DOC_ROOT as root
                import scripts.locations as paths
                from scripts import locations as absolute
                from . import locations as relative
                (root / "reference" / "new-policy.md").read_text()
                paths.DOC_ROOT.joinpath("reference", "other-policy.md").read_bytes()
                (absolute.DOC_ROOT / "absolute.md").read_text()
                (relative.DOC_ROOT / "relative.md").read_text()
                if strict:
                    from .locations import DOC_ROOT
                else:
                    from .alternative import DOC_ROOT
                (DOC_ROOT / "check.md").read_text()
            """), encoding="utf-8")
            (scripts / "helper.py").write_text(textwrap.dedent("""\
                def location(root, relative):
                    return root / relative
                def read_from(root, relative):
                    return (root / relative).read_text()
                raise RuntimeError('do not import')
            """), encoding="utf-8")
            (scripts / "shared.py").write_text(
                "from locations import DOC_ROOT\nfrom .helper import read_from as load\n", encoding="utf-8")
            (scripts / "bridge.py").write_text(
                "from shared import DOC_ROOT as ROOT, load as read_page\n", encoding="utf-8")
            with mock.patch.object(ci_changes, "__file__", str(scripts / "ci_changes.py")):
                for name in ("reference/new-policy", "reference/other-policy", "absolute", "relative",
                             "check", "how-to/check", "reexported", "how-to/new", "via-bridge", "module",
                             "how-to/returned"):
                    with self.subTest(name=name):
                        self.assertTrue(ci_changes.classify_paths(
                            [f"docs/{name}.md"])["jobSet"]["linux-acceptance"])
                self.assertFalse(ci_changes.classify_paths(["docs/how-to/generate-and-publish.md"])["native"])

                (scripts / "roots.py").write_text(
                    "from pathlib import Path\nfrom locations import DOC_ROOT\n"
                    "def directory(): return Path('docs')\ndef imported(): return DOC_ROOT\n", encoding="utf-8")
                (scripts / "gate.py").write_text(
                    "from roots import directory\nroot = directory()\n(root / 'assigned.md').read_text()\n"
                    "(directory() / 'direct.md').read_bytes()\nfrom roots import imported\n"
                    "other = imported()\n(other / 'indirect.md').read_text()\n", encoding="utf-8")
                for guide in ("assigned", "direct", "indirect"):
                    self.assertTrue(ci_changes.classify_paths([f"docs/{guide}.md"])["native"])
                (scripts / "gate.py").write_text(
                    "from pathlib import Path\nfrom bridge import read_page\nread_page(Path('docs'), name)\n",
                    encoding="utf-8")
                with self.assertRaisesRegex(LookupError, "dynamic documentation read"):
                    ci_changes.classify_paths(["docs/unknown.md"])

    def test_literal_reads_cannot_hide_behind_another_tools_inventory(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            scripts = Path(temporary)
            (scripts / "declared.py").write_text("DOC_INPUTS = ('docs/how-to/troubleshoot.md',)\n",
                                                 encoding="utf-8")
            (scripts / "new_tool.py").write_text(textwrap.dedent("""\
                from pathlib import Path
                repo = Path(__file__).resolve().parents[1]
                (repo / 'docs/how-to/extra.md').read_text()
                (repo / 'docs' / 'reference' / 'extra.json').read_bytes()
                Path('docs/direct.md').read_text()
                guide = 'docs/guide-without-extension'
                repo.joinpath(guide).read_bytes()
                guides = ('docs/how-to/new-reader.md', 'docs/reference/more.md')
                for path in guides:
                    (repo / path).read_text()
                with open('docs/another.md') as stream:
                    print(stream.read())
                GUIDE_DIR = repo / "docs" / "reference"
                def read_extra():
                    guide = 'docs/how-to/new-guide.md'
                    (repo / guide).read_text()
                    (GUIDE_DIR / 'new-input.md').read_bytes()
                    local = GUIDE_DIR.joinpath("extra")
                    local.joinpath("nested.md").read_text()
                    with open(encoding='utf-8', file='docs/how-to/new-input.md') as stream:
                        return stream.read()
                raise RuntimeError('do not import')
            """), encoding="utf-8")
            with mock.patch.object(ci_changes, "__file__", str(scripts / "ci_changes.py")):
                for path in ("docs/how-to/extra.md", "docs/reference/extra.json",
                             "docs/direct.md", "docs/guide-without-extension", "docs/another.md",
                             "docs/how-to/new-reader.md", "docs/reference/more.md", "docs/how-to/new-input.md",
                             "docs/how-to/new-guide.md", "docs/reference/new-input.md",
                             "docs/reference/extra/nested.md"):
                    with self.subTest(path=path):
                        self.assertTrue(ci_changes.classify_paths([path])["jobSet"]["linux-acceptance"])
                self.assertFalse(ci_changes.classify_paths(["docs/how-to/generate-and-publish.md"])["native"])

    def test_interpolated_reads_follow_the_gate_input_not_the_template(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            scripts = Path(temporary)
            (scripts / "declared.py").write_text("DOC_INPUTS = ('docs/how-to/troubleshoot.md',)\n",
                                                 encoding="utf-8")
            tool = scripts / "new_tool.py"
            tool.write_text(textwrap.dedent("""\
                NAME = 'new-guide.md'
                def run(repo):
                    (repo / f'docs/how-to/{NAME}').read_text()
                    name = 'new-policy'
                    path = f'docs/reference/{name}.md'
                    (repo / path).read_bytes()
                    name = 'other'
                    open(f'{repo}/docs/reference/{name!s}.md')
                    repo.joinpath('docs', 'how-to', name + '.md').read_text()
                    label = 'docs/how-to/' + 'generate-and-publish.md'
                    print(label)
                raise RuntimeError('do not import')
            """), encoding="utf-8")
            with mock.patch.object(ci_changes, "__file__", str(scripts / "ci_changes.py")):
                for path in ("docs/how-to/new-guide.md", "docs/reference/new-policy.md",
                             "docs/reference/other.md", "docs/how-to/other.md"):
                    with self.subTest(path=path):
                        self.assertTrue(ci_changes.classify_paths([path])["jobSet"]["linux-acceptance"])
                self.assertFalse(ci_changes.classify_paths(["docs/how-to/generate-and-publish.md"])["native"])
                dynamic = "def run(repo, name):\n    (repo / f'docs/reference/{name}.md').read_text()\n"
                tool.write_text(dynamic, encoding="utf-8")
                with self.assertRaisesRegex(LookupError, "dynamic documentation read"):
                    ci_changes.tool_inputs()

    def test_formatted_checkout_reads_select_only_the_consumed_pages(self) -> None:
        for folder in ("scripts", "tests/showcase_contract"):
            with self.subTest(folder=folder), tempfile.TemporaryDirectory() as temporary:
                repo = Path(temporary)
                tests = repo / folder
                tests.mkdir(parents=True)
                (tests / "test_pages.py").write_text(textwrap.dedent("""\
                    from pathlib import Path
                    from tempfile import TemporaryDirectory
                    DOC_INPUTS = ('docs/other.md',)
                    Path('{}/docs/how-to/generate-and-publish.md'.format(Path.cwd())).read_text()
                    root = Path.cwd()
                    leaf = 'one' if strict else 'two'
                    open('{1}/docs/how-to/{0!s}.md'.format(leaf, root))
                    Path('{root}/docs/how-to/{page}.md'.format(root=root, page='keyword')).read_bytes()
                    open('{root}/docs/how-to/{page}.md'.format_map({'root': root, 'page': 'mapping'}))
                    open('%s/docs/how-to/single.md' % root)
                    open('%s/docs/how-to/%s.md' % (root, 'percent'))
                    open('%(root)s/docs/how-to/100%%.md' % {'root': root})
                    open('{}/docs/how-to/{{literal}}.md'.format(root))
                    print('{}/docs/how-to/message.md'.format(root))
                    print('%s/docs/how-to/label.md' % root)
                    with TemporaryDirectory() as tmp:
                        open('{root}/docs/how-to/fixture.md'.format_map({'root': tmp}))
                        Path('%s/docs/how-to/copy.md' % tmp).read_bytes()
                """), encoding="utf-8")
                inputs = ("generate-and-publish", "one", "two", "keyword", "mapping",
                          "single", "percent", "100%", "{literal}")
                for page in (*inputs, "message", "label", "fixture", "copy", "unused"):
                    with self.subTest(page=page):
                        plan = ci_changes.classify_paths([f"docs/how-to/{page}.md"], repo=repo)
                        self.assertEqual(plan["jobSet"]["linux-acceptance"], page in inputs)

    def test_formatted_checkout_reads_reject_unknown_filenames(self) -> None:
        for folder in ("scripts", "tests/showcase_contract"):
            with self.subTest(folder=folder), tempfile.TemporaryDirectory() as temporary:
                repo = Path(temporary)
                tests = repo / folder
                tests.mkdir(parents=True)
                for expression in ("'{}/docs/{}.md'.format(Path.cwd(), name)",
                                   "'{root}/docs/{name}.md'.format_map({'root': Path.cwd(), 'name': name})",
                                   "'%s/docs/%s.md' % (Path.cwd(), name)",
                                   "'docs/{}.md'.format(Path('page').read_text())",
                                   "'docs/%s.md' % content",
                                   "f'docs/{content}.md'",
                                   "'{}/docs/{item.attr}.md'.format(Path.cwd(), item=name)"):
                    with self.subTest(expression=expression):
                        (tests / "test_pages.py").write_text(
                            "from pathlib import Path\nDOC_INPUTS = ('docs/other.md',)\n"
                            "def check(name):\n    content = Path('page').read_text()\n"
                            f"    Path({expression}).read_text()\n", encoding="utf-8")
                        with self.assertRaisesRegex(LookupError, "dynamic documentation read"):
                            ci_changes.classify_paths(["docs/deleted.md"], repo=repo)

    def test_unrelated_declaration_cannot_cover_a_dynamic_read_in_the_same_tool(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            scripts = Path(temporary) / "scripts"
            scripts.mkdir()
            tool = scripts / "gate.py"
            inventory = "DOC_INPUTS = ('docs/reference/configuration.md',)\n"
            with mock.patch.object(ci_changes, "__file__", str(scripts / "ci_changes.py")):
                for expression in (
                    "(repo / f'docs/reference/{name}.md').read_text()",
                    "repo.joinpath('docs', 'reference', name + '.md').read_bytes()",
                    "open(f'{repo}/docs/reference/{name}.md')",
                    "open('docs/reference/{}.md'.format(name))",
                    "open('docs/reference/%s.md' % name)",
                ):
                    with self.subTest(expression=expression):
                        tool.write_text(inventory + f"def run(repo, name):\n    return {expression}\n",
                                        encoding="utf-8")
                        with self.assertRaisesRegex(LookupError, "dynamic documentation read"):
                            ci_changes.tool_inputs()
                        with mock.patch.object(ci_changes, "diff_paths", return_value=["docs/reference/policy.md"]):
                            plan = ci_changes.plan_for(scripts.parent, "base", "head", "pull_request", "")
                        self.assertTrue(plan["jobSet"]["linux-acceptance"])

                tool.write_text(inventory + textwrap.dedent("""\
                    def run(repo):
                        for path in DOC_INPUTS:
                            (repo / path).read_text()
                    """), encoding="utf-8")
                self.assertTrue(ci_changes.classify_paths(["docs/reference/configuration.md"])["native"])
                self.assertFalse(ci_changes.classify_paths(["docs/how-to/generate-and-publish.md"])["native"])

    def test_path_operations_preserve_the_document_actually_read(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            scripts = Path(temporary)
            tool = scripts / "gate.py"
            header = "DOC_INPUTS = ('docs/other.md',)\n"
            tool.write_text(header + textwrap.dedent("""\
                from pathlib import Path
                import os
                def documentation(repo):
                    root = repo / "docs"
                    return root
                def guide(root, leaf):
                    path = root / leaf
                    return path
                def run(repo):
                    (documentation(repo) / "local-root.md").read_text()
                    guide(documentation(repo), "via-helper.md").read_text()
                    path = Path("docs")
                    path /= "reference/augmented.md"
                    path.read_text()
                    name = "docs/"
                    name += "reference/added.md"
                    open(name)
                    docs = (repo / "docs/reference").resolve()
                    (docs / "policy").with_suffix(".md").read_text()
                    (docs / "old.md").with_stem("other").read_bytes()
                    (docs / "input.txt").with_name("guide.md").open()
                    (docs.parent / "index.md").read_text()
                    parts = ("docs", "reference", "joined.md")
                    repo.joinpath(*parts).read_text()
                    choices = ("docs", "a.md") if strict else ("docs", "b.md")
                    selected = choices
                    repo.joinpath(*selected).read_text()
                    (docs / r"fixture\\output").write_bytes((docs / "input.md").read_bytes())
                    segments = ["docs", "how-to", "list.md"]
                    open(os.path.join(repo, *segments))
                    open('/'.join(('docs', 'reference', 'new-policy.md')))
                    open('/'.join(['docs', 'reference', 'list-policy.md']))
                    fragments = ('docs', 'reference', 'named-policy.md')
                    open('/'.join(fragments))
                    open(''.join(('docs/', 'reference/', 'joined-text.md')))
                    open('-'.join(('docs', 'how-to/generate-and-publish.md')))
                    Path(*("docs", "tutorial.md")).read_bytes()
                raise RuntimeError("do not import")
            """), encoding="utf-8")
            with mock.patch.object(ci_changes, "__file__", str(scripts / "ci_changes.py")):
                (scripts / "split.py").write_text(
                    "from pathlib import Path\nroot = Path('do' + 'cs')\n"
                    "(root / 'reference' / 'split.md').read_text()\nraise RuntimeError('do not import')\n",
                    encoding="utf-8")
                for name in ("reference/policy", "reference/other", "reference/guide", "index",
                             "reference/new-policy", "reference/list-policy", "reference/named-policy",
                             "reference/joined-text", "reference/split",
                             "reference/joined", "how-to/list", "tutorial", "a", "b", "reference/input",
                             "local-root", "via-helper", "reference/augmented", "reference/added"):
                    with self.subTest(name=name):
                        self.assertTrue(ci_changes.classify_paths([f"docs/{name}.md"])["jobSet"]["linux-acceptance"])
                self.assertFalse(ci_changes.classify_paths(["docs/how-to/generate-and-publish.md"])["native"])
                for expression in ("(repo / 'docs/reference').resolve() / name",
                                   "(repo / 'docs/reference/base').with_suffix(suffix)",
                                   "(repo / 'docs' / name).with_name('policy.md')",
                                   "(repo / 'docs' / name).parent / 'policy.md'"):
                    with self.subTest(expression=expression):
                        tool.write_text(header + f"({expression}).read_text()\n", encoding="utf-8")
                        with self.assertRaisesRegex(LookupError, "dynamic documentation read"):
                            ci_changes.tool_inputs()

    def test_loop_carried_reads_and_import_aliases_route_every_input(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            scripts = Path(temporary) / "scripts"
            scripts.mkdir()
            tool = scripts / "gate.py"
            tool.write_text(textwrap.dedent("""\
                from pathlib import Path as P
                from builtins import open as read
                from io import open as stream
                DOC_INPUTS = ("docs/declared.md",)
                def run():
                    path = "docs/first.md"
                    upcoming = "docs/second.md"
                    for i in range(3):
                        P(path).read_text()
                        path = upcoming
                        upcoming = "docs/later.md"
                    path = "docs/third.md"
                    i = 0
                    while i < 2:
                        read(path)
                        path = "docs/fourth.md"
                        i += 1
                    stream("docs/fifth.md")
                    P("docs/sixth.md").read_bytes()
                    repo = P('.')
                    for folder, leaf in [('docs', 'routing.md')]:
                        (repo / folder / leaf).read_text()
                    [repo.joinpath(folder, leaf).read_bytes()
                     for folder, leaf in [('docs', 'comp.md')]]
                    for directory, filename in [('docs', 'first-only.md'), ('api', 'other.md')]:
                        break
                    (repo / directory / filename).read_text()
                    for directory, filename in [('docs', 'early.md'), ('api', 'ordinary.md')]:
                        if stop:
                            break
                    (repo / directory / filename).read_bytes()
                    rows = [('docs', 'named.md'), ('api', 'neighbor.md')]
                    for folder, leaf in rows:
                        (repo / folder / leaf).read_text()
                        (repo / "docs" / leaf).read_text()
                    [repo.joinpath("docs", name).read_text()
                     for base, name in [('docs', 'start.md'), ('api', 'end.md')]]
                    [repo.joinpath(base, name).read_text()
                     for base, name in [('docs', 'policy.md'), ('api', 'how-to/generate-and-publish.md')]]
                    for label, output in [('docs/how-to/generate-and-publish.md', 'target/result')]:
                        (repo / output).write_text(label)
            """), encoding="utf-8")
            (scripts / "independent.py").write_text(textwrap.dedent("""\
                import io
                import builtins
                from pathlib import Path
                def read_guide():
                    from io import open as open_document
                    with open_document('docs/reference/new-guide.md') as stream:
                        print(stream.read())
                def run():
                    open_document = io.open
                    open_document('docs/reference/io-guide.md')
                    read = builtins.open
                    read(file='docs/reference/builtin-guide.md')
                    base = str(Path('docs'))
                    open(f'{base}/reference/policy.md')
            """), encoding="utf-8")
            with mock.patch.object(ci_changes, "__file__", str(scripts / "ci_changes.py")):
                for name in ("first", "second", "third", "fourth", "fifth", "sixth", "later", "routing", "comp",
                             "named", "neighbor", "start", "end", "policy", "first-only", "early"):
                    with self.subTest(name=name):
                        self.assertTrue(ci_changes.classify_paths([f"docs/{name}.md"])["jobSet"]["linux-acceptance"])
                self.assertFalse(ci_changes.classify_paths(["docs/how-to/generate-and-publish.md"])["native"])
                for name in ("new-guide", "io-guide", "builtin-guide", "policy", "ordinary"):
                    path = f"docs/reference/{name}.md"
                    with self.subTest(path=path), mock.patch.object(ci_changes, "diff_paths", return_value=[path]):
                        classified = ci_changes.classify_paths([path])
                        plan = ci_changes.plan_for(scripts.parent, "base", "head", "pull_request", "")
                        self.assertEqual(plan["mode"], "classified")
                        for result in (classified, plan):
                            self.assertEqual(result["jobSet"]["linux-acceptance"], name != "ordinary")

    def test_directory_reads_cannot_hide_new_or_deleted_document_inputs(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            scripts = Path(temporary) / "scripts"
            scripts.mkdir()
            tool = scripts / "gate.py"
            inventory = "from pathlib import Path\nDOC_INPUTS = ('docs/reference/configuration.md',)\n"
            with mock.patch.object(ci_changes, "__file__", str(scripts / "ci_changes.py")):
                for read in (
                    "assert sorted(p.name for p in Path('docs/how-to').glob('*.md')) == expected",
                    "assert {p.name for p in Path('docs').rglob('*.md')} == expected",
                    "assert {p.name for p in Path('docs/how-to').iterdir()} == expected",
                    "assert [files for _, _, files in Path('docs').walk()] == expected",
                    "import os\nassert [files for _, _, files in os.walk('docs')] == expected",
                    "for path in (repo / 'docs/how-to').glob('*.md'):\n    path.read_text()",
                    "pages = (repo / 'docs').rglob('*.md')\nfor path in sorted(pages):\n    path.read_bytes()",
                    "[p.read_text() for p in repo.glob('docs/how-to/*.md')]",
                    "[p.read_text() for p in Path('.').rglob('docs/how-to/*.md')]",
                    "[p.read_text() for p in Path('.').glob('**/docs/how-to/*.md')]",
                    "for page in repo.rglob(pattern='docs/how-to/*.md'):\n    page.read_bytes()",
                    "for page in Path('docs').rglob('schema/*.json'):\n    page.read_bytes()",
                    "for page in Path('docs').glob('**/schema/*.json'):\n    page.read_bytes()",
                    "for page in Path('.').rglob('docs/schema/*.json'):\n    page.read_bytes()",
                    "{p.name: p.read_bytes() for p in (repo / 'docs/how-to').iterdir()}",
                    "import os\nfor folder, _, files in os.walk('docs'):\n"
                    "    for name in files: (Path(folder) / name).read_text()",
                    "for folder, _, files in Path('docs').walk():\n"
                    "    for name in files: (folder / name).read_bytes()",
                    "from os import walk as tree\nrows = tree(top='docs')\nfor folder, _, files in sorted(rows):\n"
                    "    for name in files: open(Path(folder) / name)",
                    "import glob\n[Path(p).read_text() for p in glob.glob('docs/*.md')]",
                    "from glob import glob as pages\n[open(p) for p in pages(pathname='docs/*.md')]",
                    "from glob import iglob as pages\n[open(p) for p in pages('docs/**/*.md', recursive=True)]",
                    "import glob as g\n[open(Path('docs') / p) for p in g.glob('*.md', root_dir='docs')]",
                    "import glob\nfor folder in glob.glob('**/schema/', root_dir='docs', recursive=True):\n"
                    "    (Path('docs') / folder / 'policy.json').read_text()",
                    "import os as fs\nwith fs.scandir('docs') as entries:\n    for e in entries: open(e.path)",
                    "from os import listdir as ls\n[open('docs/' + name) for name in ls('docs')]",
                ):
                    with self.subTest(read=read):
                        tool.write_text(inventory + read, encoding="utf-8")
                        with self.assertRaisesRegex(LookupError, "dynamic documentation read"):
                            ci_changes.classify_paths(["docs/how-to/old.md"])
                        with mock.patch.object(ci_changes, "diff_paths", return_value=["docs/how-to/old.md"]):
                            plan = ci_changes.plan_for(scripts.parent, "base", "head", "pull_request", "")
                        self.assertEqual(plan["mode"], "full")
                        self.assertTrue(plan["jobSet"]["linux-acceptance"])
                for pages in ("(repo / 'docs/schema').glob('*.json')", "Path('docs').glob('schema/**/*.json')",
                              "Path('docs/schema').rglob('*.json')"):
                    tool.write_text(inventory + f"[p.read_text() for p in {pages}]", encoding="utf-8")
                    self.assertFalse(ci_changes.classify_paths(["docs/how-to/generate-and-publish.md"])["native"])
                tool.write_text(inventory + textwrap.dedent("""\
                    import os, glob, ast, tempfile
                    list(ast.walk(ast.parse("pass")))
                    with tempfile.TemporaryDirectory() as temporary:
                        list((Path(temporary) / 'docs').glob('*.md'))
                    assert sorted(p.name for p in Path('docs/schema').iterdir()) == expected
                    assert sorted(p.name for p in Path('src').glob('*.md')) == expected
                    for folder, _, files in os.walk('docs/schema'):
                        for name in files: (Path(folder) / name).read_text()
                    for folder, _, files in Path('src').walk():
                        for name in files: (folder / name).read_text()
                    [open(p) for p in glob.glob('docs/schema/**/*.json', recursive=True)]
                    [open(Path('docs') / p) for p in glob.iglob('schema/*.json', root_dir='docs')]
                    glob.glob('schema/', root_dir='docs')
                    [open(Path('docs') / p / 'entry.json') for p in glob.glob('schema/', root_dir='docs')]
                    [open(e.path) for e in os.scandir('src')]
                    [open(Path('src') / name) for name in os.listdir('src')]
                """), encoding="utf-8")
                self.assertFalse(ci_changes.classify_paths(["docs/how-to/generate-and-publish.md"])["native"])

    def test_test_class_and_mapping_inputs_reach_linux_acceptance(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            scripts = Path(temporary) / "scripts"
            scripts.mkdir()
            (scripts / "test_policy.py").write_text(textwrap.dedent("""\
                from pathlib import Path
                import unittest
                DOC_INPUTS = ('docs/other.md',)
                class Policy(unittest.TestCase):
                    def test_policy(self):
                        paths = {'policy': 'docs/how-to/gate-input.md'}
                        self.assertEqual(Path(self.GUIDE).read_text(), Path(paths['policy']).read_text())
                        self.assertTrue(Path(self.FILES.get('more')).read_bytes())
                        for folder, leaf in {'docs': 'policy.md', 'src': 'how-to/generate-and-publish.md'}.items():
                            (Path(folder) / leaf).read_text()
                        inputs = {'docs': 'named.md', 'src': 'how-to/generate-and-publish.md'}
                        for folder, leaf in inputs.items():
                            (Path(folder) / leaf).read_text()
                        extra = {'docs/reference': 'extra.md', 'docs': 'how-to/generate-and-publish.md'}
                        merged = {**extra, **{'docs': 'merged.md'}}
                        [Path(folder, leaf).read_bytes() for folder, leaf in sorted(merged.items())]
                        override = {'docs': 'override.md'}
                        for folder, leaf in {'docs': 'how-to/generate-and-publish.md', **override}.items():
                            (Path(folder) / leaf).read_text()
                        pairs = {('docs', 'key.md'): ('docs', 'how-to/generate-and-publish.md')}
                        for folder, leaf in pairs.keys():
                            (Path(folder) / leaf).read_text()
                        values = {'guide': ('docs', 'value.md')}
                        [open(Path(folder, leaf)) for folder, leaf in values.values()]
                    GUIDE = 'docs/reference/new-guide.md'
                    FILES = {'more': 'docs/reference/more.md'}
            """), encoding="utf-8")
            with mock.patch.object(ci_changes, "__file__", str(scripts / "ci_changes.py")):
                for path in ("docs/how-to/gate-input.md", "docs/reference/new-guide.md", "docs/reference/more.md",
                             "docs/policy.md", "docs/named.md", "docs/reference/extra.md", "docs/merged.md",
                             "docs/override.md", "docs/key.md", "docs/value.md"):
                    self.assertTrue(ci_changes.classify_paths([path])["jobSet"]["linux-acceptance"], path)
                    with mock.patch.object(ci_changes, "diff_paths", return_value=[path]):
                        plan = ci_changes.plan_for(scripts.parent, "base", "head", "pull_request", "")
                    self.assertEqual(plan["mode"], "classified")
                    self.assertTrue(plan["jobSet"]["linux-acceptance"], path)
                ordinary = "docs/how-to/generate-and-publish.md"
                self.assertFalse(ci_changes.classify_paths([ordinary])["native"])
                with mock.patch.object(ci_changes, "diff_paths", return_value=[ordinary]):
                    plan = ci_changes.plan_for(scripts.parent, "base", "head", "pull_request", "")
                self.assertFalse(plan["native"])

    def test_each_branch_of_a_gate_read_routes_its_own_document(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            scripts = Path(temporary)
            (scripts / "policy.py").write_text(textwrap.dedent("""\
                from pathlib import Path
                DOC_INPUTS = ('docs/reference/configuration.md',)
                def read(repo, strict, english):
                    guide = 'docs/reference/policy.md'
                    if strict:
                        guide = 'docs/reference/strict-policy.md'
                    (repo / guide).read_text()
                    if english:
                        directory = 'docs/how-to'
                        name = 'english'
                    else:
                        directory = 'docs/tutorials'
                        name = 'chinese'
                    repo.joinpath(directory, f'{name}.md').read_bytes()
                    extra = 'docs/reference/full.md' if strict else 'docs/reference/lite.md'
                    open(extra)
                    try:
                        int((repo / 'version').read_text())
                        path = 'docs/normal.md'
                    except OSError:
                        path = 'docs/fallback.md'
                    except ValueError:
                        path = 'docs/alternative.md'
                    Path(path).read_text()
                    match english:
                        case True: path = 'docs/matched.md'
                        case False: path = 'docs/unmatched.md'
                    open(path)
                    path = 'docs/old.md'
                    match 'docs/new.md':
                        case path: print(open(path).read())
                    match ('docs', {'file': 'captured.md', 'label': 'generate-and-publish.md'}):
                        case (folder, {'file': leaf}) if open(repo / folder / leaf):
                            pass
            """), encoding="utf-8")
            with mock.patch.object(ci_changes, "__file__", str(scripts / "ci_changes.py")):
                for path in ("docs/reference/policy.md", "docs/reference/strict-policy.md",
                             "docs/how-to/english.md", "docs/tutorials/chinese.md",
                             "docs/reference/full.md", "docs/reference/lite.md", "docs/normal.md",
                             "docs/fallback.md", "docs/alternative.md", "docs/matched.md", "docs/unmatched.md",
                             "docs/new.md", "docs/captured.md"):
                    with self.subTest(path=path):
                        self.assertTrue(ci_changes.classify_paths([path])["jobSet"]["linux-acceptance"])
                self.assertFalse(ci_changes.classify_paths(["docs/how-to/generate-and-publish.md"])["native"])

    def test_gate_paths_resolve_late_globals_helpers_and_unpacking(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            scripts = Path(temporary)
            (scripts / "new_tool.py").write_text(textwrap.dedent("""\
                from pathlib import Path
                DOC_INPUTS = ('docs/how-to/troubleshoot.md',)
                DOCS = Path('docs/old')
                def run(repo):
                    (DOCS / 'late.md').read_text()
                    for path in ('docs/reference/one.md', 'docs/reference/two.md'):
                        (repo / path).read_text()
                    guides = ['docs/reference/list.md']
                    [open(guide) for guide in guides]
                    (repo / guide()).read_bytes()
                    base, (folder, leaf) = 'docs', ['reference', 'tuple.md']
                    repo.joinpath(base, folder, leaf).read_text()
                def guide():
                    return 'docs/reference/helper.md'
                DOCS = Path(__file__).resolve().parents[1] / 'docs' / 'reference'
                raise RuntimeError('do not import')
            """), encoding="utf-8")
            with mock.patch.object(ci_changes, "__file__", str(scripts / "ci_changes.py")):
                for name in ("late", "helper", "tuple", "one", "two", "list"):
                    with self.subTest(name=name):
                        plan = ci_changes.classify_paths([f"docs/reference/{name}.md"])
                        self.assertTrue(plan["jobSet"]["linux-acceptance"])
                self.assertFalse(ci_changes.classify_paths(["docs/how-to/generate-and-publish.md"])["native"])

    def test_tool_input_aliases_route_the_git_path(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            scripts = Path(temporary)
            (scripts / "tool.py").write_text(
                "DOC_INPUTS = ('./docs/how-to/../how-to/new-guide.md', 'docs//reference/./other.md')\n",
                encoding="utf-8")
            with mock.patch.object(ci_changes, "__file__", str(scripts / "ci_changes.py")):
                for path in ("docs/how-to/new-guide.md", "docs/reference/other.md"):
                    with self.subTest(path=path):
                        self.assertTrue(ci_changes.classify_paths([path])["jobSet"]["linux-acceptance"])

    def test_reader_profile_changes_run_their_python_assertions(self) -> None:
        for path in ("docs/maintainer/reader-scale-presentation.json",
                     "docs/maintainer/reader-scale-budgets.json"):
            with self.subTest(path=path):
                self.assertTrue(ci_changes.classify_paths([path])["jobSet"]["linux-acceptance"])

    def test_a_malformed_or_missing_doc_inventory_fails_closed(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            scripts = Path(temporary)
            known = scripts / "check_heap_guide.py"
            known.write_text("GUIDE = 'docs/how-to/x.md'\n", encoding="utf-8")
            with self.assertRaisesRegex(LookupError, "no gate documentation inputs"):
                ci_changes.declared_tool_inputs(scripts)
            known.write_text("DOC_INPUTS = ('docs/how-to/troubleshoot.md',)\n", encoding="utf-8")
            (scripts / "new_gate_tool.py").write_text("DOC_INPUTS = 'docs/how-to/x.md'\n", encoding="utf-8")
            with self.assertRaisesRegex(LookupError, "new_gate_tool.py: cannot read DOC_INPUTS"):
                ci_changes.declared_tool_inputs(scripts)

    def test_an_unclassified_path_is_an_error_not_a_silent_skip(self) -> None:
        with self.assertRaises(LookupError):
            ci_changes.classify_paths(["brand-new-top-level.txt"])

    def test_unknown_dispatch_and_main_push_fall_back_to_the_full_matrix(self) -> None:
        for reason in (ci_changes.plan_for(Path("."), "a", "b", "workflow_dispatch", "refs/heads/dev"),
                       ci_changes.plan_for(Path("."), "a", "b", "push", "refs/heads/main")):
            self.assertEqual(reason["mode"], "full")
            self.assertTrue(all(reason["jobSet"].values()) is False or reason["native"])

    def test_a_push_range_is_classified_from_every_commit_in_the_range(self) -> None:
        """A push must not classify only the last commit."""
        with tempfile.TemporaryDirectory() as temporary:
            repo = Path(temporary)
            def git(*args: str) -> str:
                return subprocess.run(
                    ["git", "-c", "core.hooksPath=/dev/null", "-c", "commit.gpgSign=false",
                     "-C", str(repo), *args],
                    capture_output=True, text=True, check=True).stdout.strip()
            subprocess.run(["git", "init", "-q", str(repo)], check=True)
            git("config", "user.email", "t@example.test")
            git("config", "user.name", "t")
            (repo / "src").mkdir()
            (repo / "docs").mkdir()
            (repo / "scripts").mkdir()
            (repo / "scripts/inputs.py").write_text("DOC_INPUTS = ('docs/other.md',)\n", encoding="utf-8")
            (repo / "src/a.cj").write_text("// a\n", encoding="utf-8")
            git("add", "-A")
            git("commit", "-q", "-m", "test: add source")
            first = git("rev-parse", "HEAD")
            # Second commit touches source; third touches documentation only.
            (repo / "src/a.cj").write_text("// changed\n", encoding="utf-8")
            git("add", "-A")
            git("commit", "-q", "-m", "test: change source")
            (repo / "docs/x.md").write_text("docs\n", encoding="utf-8")
            git("add", "-A")
            git("commit", "-q", "-m", "docs: docs only")
            head = git("rev-parse", "HEAD")

            # Classifying only the final commit would skip native work.
            self.assertEqual(ci_changes.plan_for(repo, head, head, "pull_request", "refs/heads/dev")["mode"], "full")
            whole = ci_changes.plan_for(repo, first, head, "push", "refs/heads/dev")
            self.assertEqual(whole["mode"], "classified")
            self.assertTrue(whole["native"], "the range includes a source change")

    def test_tools_python_and_shell_consumers_route_documents(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            repo = Path(temporary)
            (repo / "scripts").mkdir()
            (repo / "scripts/inventory.py").write_text("DOC_INPUTS = ('docs/other.md',)\n", encoding="utf-8")
            (repo / "docs/how-to").mkdir(parents=True)
            (repo / "docs/reference").mkdir()
            guide = repo / "docs/how-to/new-guide.md"
            guide.write_text("required\n", encoding="utf-8")
            shell_guide = repo / "docs/how-to/shell-guide.md"
            shell_guide.write_text("required\n", encoding="utf-8")
            (repo / "docs/how-to/generate-and-publish.md").write_text("prose\n", encoding="utf-8")
            tools = repo / "tools"
            tools.mkdir()
            consumer = tools / "check_guide.py"
            consumer.write_text(textwrap.dedent("""\
                from pathlib import Path
                guide = Path('docs/how-to/new-guide.md')
                marker = Path(__file__).with_name('executed')
                if __name__ == '__main__':
                    marker.write_text(guide.read_text(encoding='utf-8').strip(), encoding='utf-8')
            """), encoding="utf-8")
            (tools / "declared_tool.py").write_text(
                "DOC_INPUTS = ('docs/reference/declared.md',)\n", encoding="utf-8")
            (tools / "check.sh").write_bytes(b"cat docs/how-to/shell-guide.md\n")
            driver = repo / "scripts/driver.py"
            driver.write_text("import subprocess, sys\n"
                              "subprocess.run([sys.executable, 'tools/check_guide.py'], check=True)\n",
                              encoding="utf-8")
            for path, required in (("docs/how-to/new-guide.md", True),
                                   ("docs/how-to/shell-guide.md", True),
                                   ("docs/reference/declared.md", True),
                                   ("docs/how-to/generate-and-publish.md", False),
                                   ("docs/how-to/adjacent.md", False)):
                with self.subTest(path=path):
                    self.assertEqual(ci_changes.classify_paths([path], repo=repo)["native"], required)
            self.assertFalse((tools / "executed").exists(), "classifier must not run tools")
            subprocess.run([sys.executable, driver], cwd=repo, check=True, capture_output=True)
            self.assertEqual((tools / "executed").read_text(encoding="utf-8"), "required")
            if shell := usable_shell():
                output = subprocess.check_output([shell, "tools/check.sh"], cwd=repo, text=True)
                self.assertEqual(output.strip(), "required")
            for path in (guide, shell_guide):
                path.unlink()
            failed = subprocess.run([sys.executable, driver], cwd=repo, capture_output=True, text=True)
            self.assertNotEqual(failed.returncode, 0)
            self.assertIn("new-guide.md", failed.stderr)
            for path, required in (("docs/how-to/new-guide.md", True),
                                   ("docs/how-to/shell-guide.md", True),
                                   ("docs/how-to/adjacent.md", False)):
                with self.subTest(deleted=path):
                    self.assertEqual(ci_changes.classify_paths([path], repo=repo)["native"], required)

    def test_chdir_to_documents_is_a_directory_dependency(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            repo = Path(temporary)
            (repo / "scripts").mkdir()
            (repo / "scripts/inventory.py").write_text("DOC_INPUTS = ('docs/other.md',)\n", encoding="utf-8")
            (repo / "tools").mkdir()
            (repo / "docs/reference").mkdir(parents=True)
            (repo / "docs/how-to").mkdir(parents=True)
            policy = repo / "docs/reference/policy.md"
            other = repo / "docs/reference/other.md"
            policy.write_text("policy\n", encoding="utf-8")
            other.write_text("other\n", encoding="utf-8")
            (repo / "docs/how-to/generate-and-publish.md").write_text("prose\n", encoding="utf-8")
            tool = repo / "tools/check_guide.py"
            tool.write_text(textwrap.dedent("""\
                import contextlib, os, tempfile
                from pathlib import Path
                repo = Path(__file__).resolve().parent.parent
                def moved():
                    os.chdir(repo / 'docs/reference')
                    return Path('policy.md').is_file()
                def scoped():
                    with contextlib.chdir(repo / 'docs/reference'):
                        return Path('other.md').is_file()
                def temporary():
                    with tempfile.TemporaryDirectory() as work, contextlib.chdir(work):
                        return Path('docs/fixture.md').is_file()
                if __name__ == '__main__':
                    print(moved(), scoped(), temporary())
            """), encoding="utf-8")
            for path, required in (("docs/reference/policy.md", True),
                                   ("docs/reference/other.md", True),
                                   ("docs/reference/adjacent.md", True),
                                   ("docs/how-to/generate-and-publish.md", False),
                                   ("docs/fixture.md", False)):
                with self.subTest(path=path):
                    self.assertEqual(ci_changes.classify_paths([path], repo=repo)["native"], required)
            completed = subprocess.run([sys.executable, tool], cwd=repo, check=True,
                                       capture_output=True, text=True)
            self.assertEqual(completed.stdout.strip(), "True True False")
            policy.unlink()
            other.unlink()
            for path in ("docs/reference/policy.md", "docs/reference/other.md",
                         "docs/reference/adjacent.md"):
                with self.subTest(deleted=path):
                    self.assertTrue(ci_changes.classify_paths([path], repo=repo)["native"])
            tool.write_text(textwrap.dedent("""\
                import os, tempfile
                from pathlib import Path
                os.chdir(tempfile.mkdtemp())
                Path('docs/fixture.md').is_file()
            """), encoding="utf-8")
            self.assertFalse(ci_changes.classify_paths(["docs/fixture.md"], repo=repo)["native"])
            tool.write_text("import os, sys\nif len(sys.argv) > 1: os.chdir('scripts')\n"
                            "assert os.path.isfile('docs/reference/policy.md')\n", encoding="utf-8")
            policy.touch()
            subprocess.run([sys.executable, tool], cwd=repo, check=True)
            policy.unlink()
            self.assertTrue(ci_changes.classify_paths(["docs/reference/policy.md"], repo=repo)["native"])
            self.assertFalse(ci_changes.classify_paths(["docs/reference/other.md"], repo=repo)["native"])


class RequiredGateTest(unittest.TestCase):
    def evaluate(self, outcomes: dict, plan: str) -> int:
        planned, routable, _ = ci_required.planned_set(plan)
        problems = ci_required.evaluate(outcomes, planned, routable)
        return 1 if problems else 0

    def test_every_planned_job_must_succeed(self) -> None:
        ok = {"changes": {"result": "success"}, "candidate-linux": {"result": "success"},
              "linux-acceptance": {"result": "success"}, "linux-native": {"result": "success"},
              "linux-python": {"result": "success"}, "linux-cli": {"result": "success"},
              "candidate-macos": {"result": "success"}, "macos-native": {"result": "success"},
              "macos-python": {"result": "success"}, "macos-cli": {"result": "success"},
              "candidate-windows": {"result": "success"}, "windows-native": {"result": "success"},
              "windows-python": {"result": "success"}, "windows-cli": {"result": "success"}}
        self.assertEqual(self.evaluate(ok, ""), 0)
        for mutation in ({"candidate-linux": {"result": "failure"}},
                         {"linux-acceptance": {"result": "skipped"}},
                         {"linux-native": {"result": "failure"}},
                         {"linux-python": {"result": "skipped"}},
                         {"linux-cli": {"result": "cancelled"}},
                         {"candidate-macos": {"result": "cancelled"}},
                         {"macos-native": {"result": "skipped"}},
                         {"macos-python": {"result": "failure"}},
                         {"macos-cli": {"result": "cancelled"}},
                         {"candidate-windows": {"result": "failure"}},
                         {"windows-native": {"result": "skipped"}},
                         {"windows-python": {"result": "failure"}},
                         {"windows-cli": {"result": "cancelled"}}):
            with self.subTest(mutation=mutation):
                broken = {**ok, **mutation}
                self.assertEqual(self.evaluate(broken, ""), 1)

    def test_a_planned_job_missing_from_the_graph_fails(self) -> None:
        incomplete = {"changes": {"result": "success"}}
        self.assertEqual(self.evaluate(incomplete, ""), 1)

    def test_unplanned_jobs_may_skip_but_not_fail(self) -> None:
        light_plan = json.dumps({"mode": "classified",
                                 "jobSet": {"candidate-linux": False,
                                            "linux-acceptance": False,
                                            "linux-native": False,
                                            "linux-python": False,
                                            "linux-cli": False,
                                            "candidate-macos": False,
                                            "macos-native": False,
                                            "macos-python": False,
                                            "macos-cli": False,
                                            "candidate-windows": False,
                                            "windows-native": False,
                                            "windows-python": False,
                                            "windows-cli": False}})
        skipped = {"changes": {"result": "success"}, "candidate-linux": {"result": "skipped"},
                   "linux-acceptance": {"result": "skipped"}, "linux-native": {"result": "skipped"},
                   "linux-python": {"result": "skipped"}, "linux-cli": {"result": "skipped"},
                   "candidate-macos": {"result": "skipped"}, "macos-native": {"result": "skipped"},
                   "macos-python": {"result": "skipped"}, "macos-cli": {"result": "skipped"},
                   "candidate-windows": {"result": "skipped"}, "windows-native": {"result": "skipped"},
                   "windows-python": {"result": "skipped"}, "windows-cli": {"result": "skipped"}}
        self.assertEqual(self.evaluate(skipped, light_plan), 0)
        broken = {**skipped, "macos-native": {"result": "failure"}}
        self.assertEqual(self.evaluate(broken, light_plan), 1)
        broken_linux = {**skipped, "linux-cli": {"result": "failure"}}
        self.assertEqual(self.evaluate(broken_linux, light_plan), 1)
        broken_win = {**skipped, "windows-cli": {"result": "failure"}}
        self.assertEqual(self.evaluate(broken_win, light_plan), 1)

    def test_the_classifier_cannot_be_skipped(self) -> None:
        light_plan = json.dumps({"mode": "classified",
                                 "jobSet": {"candidate-linux": False,
                                            "linux-acceptance": False,
                                            "linux-native": False,
                                            "linux-python": False,
                                            "linux-cli": False,
                                            "candidate-macos": False,
                                            "macos-native": False,
                                            "macos-python": False,
                                            "macos-cli": False,
                                            "candidate-windows": False,
                                            "windows-native": False,
                                            "windows-python": False,
                                            "windows-cli": False}})
        without_changes = {"candidate-linux": {"result": "skipped"},
                           "linux-acceptance": {"result": "skipped"},
                           "linux-native": {"result": "skipped"},
                           "linux-python": {"result": "skipped"},
                           "linux-cli": {"result": "skipped"},
                           "candidate-macos": {"result": "skipped"},
                           "macos-native": {"result": "skipped"},
                           "macos-python": {"result": "skipped"},
                           "macos-cli": {"result": "skipped"},
                           "candidate-windows": {"result": "skipped"},
                           "windows-native": {"result": "skipped"},
                           "windows-python": {"result": "skipped"},
                           "windows-cli": {"result": "skipped"}}
        self.assertEqual(self.evaluate(without_changes, light_plan), 1)

    def test_a_plan_that_does_not_cover_the_routable_jobs_is_rejected(self) -> None:
        with self.assertRaises(SystemExit):
            ci_required.planned_set(json.dumps({"mode": "classified", "jobSet": {}}))

    def test_the_constant_matches_the_workflow_required_needs(self) -> None:
        """The gate's job list and `ci.yml`'s `required.needs` are one contract.

        Nothing referenced the two before, so the constant could drift from the file
        that actually decides which jobs must report before the gate runs.
        """
        import yaml

        path = Path(__file__).resolve().parent.parent / ".github/workflows/ci.yml"
        document = yaml.safe_load(path.read_text(encoding="utf-8"))
        self.assertEqual(ci_required.workflow_problems(document), [],
                         "PLANNED_JOBS and ci.yml `required.needs` disagree")

    def test_a_job_added_to_the_required_gate_fails_until_it_is_listed(self) -> None:
        """Issue #236's first criterion: a new participating job must be named here."""
        import copy
        import yaml

        path = Path(__file__).resolve().parent.parent / ".github/workflows/ci.yml"
        document = yaml.safe_load(path.read_text(encoding="utf-8"))
        grown = copy.deepcopy(document)
        grown["jobs"]["docs-lint"] = {"runs-on": "ubuntu-22.04", "steps": []}
        grown["jobs"]["required"]["needs"].append("docs-lint")
        problems = ci_required.workflow_problems(grown)
        self.assertTrue(any("docs-lint" in problem for problem in problems), problems)

    def test_a_job_removed_from_the_workflow_fails_the_same_check(self) -> None:
        """Removing a job the gate still waits for leaves nothing to gate on."""
        import copy
        import yaml

        path = Path(__file__).resolve().parent.parent / ".github/workflows/ci.yml"
        document = yaml.safe_load(path.read_text(encoding="utf-8"))
        shrunk = copy.deepcopy(document)
        del shrunk["jobs"]["candidate-macos"]
        problems = ci_required.workflow_problems(shrunk)
        self.assertTrue(any("candidate-macos" in problem for problem in problems), problems)
        # The constant naming a job the workflow dropped is the other half of the same
        # drift, and must fail too rather than pass silently.
        self.assertTrue(any("does not define" in problem for problem in problems), problems)

    def test_an_unknown_job_in_the_needs_graph_fails_closed(self) -> None:
        """A dependency this module was never taught about cannot be judged."""
        outcomes = {"changes": {"result": "success"}, "candidate-linux": {"result": "success"},
                    "linux-acceptance": {"result": "success"},
                    "linux-native": {"result": "success"},
                    "linux-python": {"result": "success"},
                    "linux-cli": {"result": "success"},
                    "candidate-macos": {"result": "success"},
                    "macos-native": {"result": "success"},
                    "macos-python": {"result": "success"},
                    "macos-cli": {"result": "success"},
                    "candidate-windows": {"result": "success"},
                    "windows-native": {"result": "success"},
                    "windows-python": {"result": "success"},
                    "windows-cli": {"result": "success"},
                    "surprise-job": {"result": "success"}}
        self.assertEqual(self.evaluate(outcomes, ""), 1)


class DiagnosticsTest(unittest.TestCase):
    def setUp(self) -> None:
        # `git init` writes objects asynchronously enough that teardown can race it;
        # a leftover temp directory is not a test result.
        self.temporary = tempfile.TemporaryDirectory(ignore_cleanup_errors=True)
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name)
        self.repo = self.root / "repo"
        (self.repo / "tests/fixtures/golden-v23/basic").mkdir(parents=True)
        (self.repo / "tests/fixtures/golden-v23/basic/manifest.json").write_text("{}\n", encoding="utf-8")
        subprocess.run(["git", "init", "-q", str(self.repo)], check=True)

    def test_a_bundle_is_never_marked_as_an_accepted_baseline(self) -> None:
        target = self.repo / "target/acceptance/basic"
        (target / "first/doc-ir").mkdir(parents=True)
        (target / "first/doc-ir/manifest.json").write_text('{"a":1}\n', encoding="utf-8")
        out = self.root / "out"
        document = ci_diagnostics.collect(self.repo, [self.repo / "target/acceptance"], out)
        self.assertFalse(document["acceptedBaseline"])
        self.assertEqual(document["kind"], "failure")
        self.assertTrue(document["available"])
        self.assertTrue((out / "diagnostics.json").is_file())
        self.assertTrue(any(entry["label"].endswith("actual-first") for entry in document["files"]))

    def test_a_stage_evidence_root_includes_the_process_snapshot(self) -> None:
        """The wedge post-mortem lives in evidence, next to the stage records."""
        evidence = self.repo / "target/ci-evidence"
        evidence.mkdir(parents=True)
        (evidence / "stages.json").write_text("{}\n", encoding="utf-8")
        (evidence / "native-process-snapshot.txt").write_text(
            "sampledAt: x\n123 futex_do_wait\n", encoding="utf-8")
        out = self.root / "evidence-out"
        document = ci_diagnostics.collect(self.repo, [evidence], out)
        collected = {Path(entry["path"]).name for entry in document["files"]}
        self.assertIn("native-process-snapshot.txt", collected)
        self.assertIn("stages.json", collected)

    def test_a_missing_target_still_writes_a_bundle(self) -> None:
        out = self.root / "absent-out"
        document = ci_diagnostics.collect(self.repo, [self.root / "does-not-exist"], out)
        self.assertFalse(document["available"])
        # The upload step's `if-no-files-found: error` is what proves this ran.
        self.assertTrue((out / "diagnostics.json").is_file())

    def test_external_stage_roots_keep_distinct_paths(self) -> None:
        """Same-named files from a stage-private root must not collide."""
        external = self.root / "stage-cli"
        for fixture in ("basic", "types"):
            (external / fixture / "first/doc-ir").mkdir(parents=True)
            (external / fixture / "first/doc-ir/manifest.json").write_text(f'{{"{fixture}":1}}\n', encoding="utf-8")
        out = self.root / "external-out"
        document = ci_diagnostics.collect(self.repo, [external], out)
        paths = [entry["path"] for entry in document["files"]]
        self.assertEqual(len(paths), len(set(paths)), f"colliding diagnostic paths: {paths}")
        external_paths = sorted(path for path in paths if path.endswith("first/doc-ir/manifest.json"))
        self.assertEqual(len(external_paths), 2,
                         f"the two fixture results must not collapse: {external_paths}")
        self.assertNotEqual(external_paths[0], external_paths[1])
        # Each record's digest must match the file actually on disk.
        for entry in document["files"]:
            self.assertEqual(ci_diagnostics.sha256_file(out / entry["path"]), entry["sha256"])

    def test_byte_and_file_budgets_are_reported_not_hidden(self) -> None:
        target = self.repo / "target/acceptance/basic"
        (target / "first/doc-ir").mkdir(parents=True)
        (target / "first/doc-ir/manifest.json").write_text('{"a":1}\n', encoding="utf-8")
        out = self.root / "limited-out"
        document = ci_diagnostics.collect(self.repo, [self.repo / "target/acceptance"], out,
                                          max_bytes=1, max_files=1)
        self.assertTrue(document["omitted"])
        self.assertTrue(all("budget" in entry["reason"] for entry in document["omitted"]))



class RunWithTimeoutTests(unittest.TestCase):
    """The portable bound: pass through, expire at 124, and kill the group."""

    def setUp(self) -> None:
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.script = Path(__file__).resolve().parent / "run_with_timeout.py"

    def run_wrapper(self, timeout: str, *command: str) -> subprocess.CompletedProcess:
        return subprocess.run(
            [sys.executable, str(self.script), timeout, "--", *command],
            capture_output=True, text=True, env=self.short_grace())

    def short_grace(self) -> dict:
        """`GRACE_SECONDS` is production-scale; tests must not wait it out."""
        environment = dict(os.environ)
        environment["CJDOC_TIMEOUT_GRACE_SECONDS"] = "5"
        return environment

    def test_a_fast_command_passes_through_with_its_own_status(self) -> None:
        done = self.run_wrapper("30", sys.executable, "-c", "import sys; sys.exit(3)")
        self.assertEqual(done.returncode, 3)

    def test_an_expired_command_reports_124_like_timeout_does(self) -> None:
        done = self.run_wrapper("1", sys.executable, "-c", "import time; time.sleep(60)")
        self.assertEqual(done.returncode, 124, done.stderr)
        self.assertIn("exceeded 1s", done.stderr)

    @unittest.skipUnless(os.name == "posix", "POSIX process groups only")
    def test_expiry_kills_a_child_that_stays_in_the_group(self) -> None:
        marker = f"cjdoc-timeout-wrapper-{os.getpid()}"
        done = self.run_wrapper(
            "1", "/bin/bash", "-c", f'sh -c "exec -a {marker} sleep 60" & sleep 60')
        self.assertEqual(done.returncode, 124)
        deadline = time.monotonic() + 5
        survivors = "1"
        while time.monotonic() < deadline:
            probe = subprocess.run(["pgrep", "-f", marker], capture_output=True, text=True)
            survivors = probe.stdout.strip()
            if not survivors:
                break
            time.sleep(0.1)
        self.assertEqual(survivors, "", "the group outlived the deadline")

    @unittest.skipUnless(os.name == "posix", "POSIX process groups only")
    def test_expiry_signals_the_group_with_term_first(self) -> None:
        """The command must get a chance to report and clean up before any KILL."""
        marker = Path(self.temporary.name) / "trapped"
        script = (
            "import signal, sys, time\n"
            "def handler(signum, frame):\n"
            f"    open({str(marker)!r}, 'w').write('term')\n"
            "    sys.exit(5)\n"
            "signal.signal(signal.SIGTERM, handler)\n"
            "time.sleep(60)\n")
        done = self.run_wrapper("1", sys.executable, "-c", script)
        self.assertEqual(done.returncode, 124)
        self.assertTrue(marker.exists(),
                        "the command never received SIGTERM before being killed")

    @unittest.skipUnless(os.name == "posix", "POSIX process groups only")
    def test_the_grace_covers_a_worker_after_its_leader_exits(self) -> None:
        """A worker's own TERM handler must get the grace, not be killed at once."""
        finished = Path(self.temporary.name) / "worker-finished"
        worker = (
            "import signal, sys, time\n"
            "def handler(signum, frame):\n"
            "    time.sleep(1)\n"
            f"    open({str(finished)!r}, 'w').write('ok')\n"
            "    sys.exit(0)\n"
            "signal.signal(signal.SIGTERM, handler)\n"
            "time.sleep(60)\n")
        leader = (
            "import subprocess, sys, time\n"
            f"subprocess.Popen([sys.executable, '-c', {worker!r}])\n"
            "time.sleep(60)\n")
        # The leader obeys TERM and exits at once; only the grace can let the worker
        # finish its handler.
        done = subprocess.run(
            [sys.executable, str(self.script), "1", "--",
             sys.executable, "-c", leader],
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, env=self.short_grace())
        self.assertEqual(done.returncode, 124)
        self.assertTrue(finished.exists(),
                        "the worker was killed before its TERM handler completed")

    @unittest.skipUnless(os.name == "posix", "POSIX process groups only")
    def test_a_worker_that_ignores_term_dies_with_its_leader(self) -> None:
        """The leader obeying TERM must not let a stubborn worker survive."""
        marker = f"cjdoc-timeout-stubborn-{os.getpid()}"
        # The leader runs to the deadline and obeys TERM; the worker ignores it and
        # would keep the shared outputs open on its own.
        script = Path(self.temporary.name) / "leader.sh"
        script.write_text(
            "sh -c 'trap \"\" TERM; exec -a "
            f"{marker} sleep 60' &\n"
            "sleep 60\n", encoding="utf-8")
        # Output must NOT be captured: the stubborn worker inherits the pipe, so
        # capturing would block until the worker exits on its own and the assertion
        # below could never see it alive.
        done = subprocess.run(
            [sys.executable, str(self.script), "1", "--", "/bin/bash", str(script)],
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, env=self.short_grace())
        self.assertEqual(done.returncode, 124)
        deadline = time.monotonic() + 5
        survivors = "1"
        while time.monotonic() < deadline:
            survivors = subprocess.run(["pgrep", "-f", marker], capture_output=True,
                                       text=True).stdout.strip()
            if not survivors:
                break
            time.sleep(0.1)
        self.assertEqual(survivors, "", "a worker outlived the deadline and its leader")

    @unittest.skipUnless(os.name == "posix", "POSIX process groups only")
    def test_a_hangup_kills_the_child_group(self) -> None:
        """A run that loses its terminal must not leave the command behind."""
        marker = f"cjdoc-timeout-hup-{os.getpid()}"
        wrapper = subprocess.Popen(
            [sys.executable, str(self.script), "60", "--",
             "/bin/bash", "-c", f'sh -c "exec -a {marker} sleep 60" & sleep 60'],
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, env=self.short_grace())
        try:
            deadline = time.monotonic() + 10
            while time.monotonic() < deadline:
                if subprocess.run(["pgrep", "-f", marker], capture_output=True,
                                  text=True).stdout.strip():
                    break
                time.sleep(0.05)
            self.assertTrue(
                subprocess.run(["pgrep", "-f", marker], capture_output=True,
                               text=True).stdout.strip(),
                "the child never started")
            wrapper.send_signal(signal.SIGHUP)
            wrapper.wait(timeout=30)
            deadline = time.monotonic() + 5
            survivors = "1"
            while time.monotonic() < deadline:
                survivors = subprocess.run(["pgrep", "-f", marker], capture_output=True,
                                           text=True).stdout.strip()
                if not survivors:
                    break
                time.sleep(0.1)
            self.assertEqual(survivors, "", "the child group survived SIGHUP")
        finally:
            if wrapper.poll() is None:
                wrapper.kill()
                wrapper.wait(timeout=10)
            subprocess.run(["pkill", "-f", marker], check=False)

    @unittest.skipUnless(os.name == "posix", "POSIX signals only")
    def test_hangup_during_wait_reaps_without_reentering_the_wait_lock(self) -> None:
        directory = Path(self.temporary.name)
        ready = directory / "ready"
        terminated = directory / "terminated"
        triggered = directory / "triggered"
        # Deliver the real signal inside an owned wait, rather than relying on
        # scheduler timing to hit Popen's non-reentrant waitpid critical section.
        (directory / "sitecustomize.py").write_text(
            "import json, os, signal, subprocess, sys, time\n"
            "from pathlib import Path\n"
            "if os.path.abspath(sys.argv[0]) == os.environ.get('CJDOC_TEST_WRAPPER'):\n"
            "    directory = Path(os.environ['CJDOC_TEST_WAIT_DIRECTORY'])\n"
            "    signal.signal(signal.SIGHUP, signal.SIG_DFL)\n"
            "    original = subprocess.Popen._try_wait\n"
            "    fired = False\n"
            "    def interrupt_wait(process, flags):\n"
            "        global fired\n"
            "        observed = original(process, flags)\n"
            "        if not fired and observed[0] == 0:\n"
            "            fired = True\n"
            "            deadline = time.monotonic() + 10\n"
            "            while not (directory / 'ready').exists():\n"
            "                if time.monotonic() >= deadline:\n"
            "                    raise RuntimeError('child never became ready')\n"
            "                time.sleep(0.01)\n"
            "            (directory / 'triggered').write_text(json.dumps({\n"
            "                'pid': process.pid, 'locked': process._waitpid_lock.locked()}))\n"
            "            os.kill(os.getpid(), signal.SIGHUP)\n"
            "        return observed\n"
            "    subprocess.Popen._try_wait = interrupt_wait\n", encoding="utf-8")
        child = (
            "import os, signal, sys, time\n"
            "from pathlib import Path\n"
            "def terminate(number, frame):\n"
            f"    Path({str(terminated)!r}).write_text('term')\n"
            "    sys.exit(0)\n"
            "signal.signal(signal.SIGTERM, terminate)\n"
            f"Path({str(ready)!r}).write_text(str(os.getpid()))\n"
            "time.sleep(60)\n")
        environment = dict(self.short_grace(), PYTHONPATH=str(directory),
                           CJDOC_TEST_WRAPPER=str(self.script),
                           CJDOC_TEST_WAIT_DIRECTORY=str(directory))
        wrapper = subprocess.Popen(
            [sys.executable, str(self.script), "60", "--", sys.executable, "-c", child],
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, env=environment)
        try:
            wrapper.wait(timeout=15)
            self.assertEqual(wrapper.returncode, -signal.SIGHUP)
            observation = json.loads(triggered.read_text())
            self.assertTrue(observation["locked"])
            self.assertEqual(terminated.read_text(), "term")
            with self.assertRaises(ProcessLookupError):
                os.kill(observation["pid"], 0)
        finally:
            if wrapper.poll() is None:
                wrapper.kill()
                wrapper.wait(timeout=10)
            if triggered.exists():
                try:
                    os.killpg(json.loads(triggered.read_text())["pid"], signal.SIGKILL)
                except ProcessLookupError:
                    pass

    @unittest.skipUnless(os.name == "posix", "POSIX process groups only")
    def test_interrupting_the_wrapper_kills_the_child_group(self) -> None:
        """SIGTERM to the wrapper must not leave the command running."""
        marker = f"cjdoc-timeout-interrupt-{os.getpid()}"
        wrapper = subprocess.Popen(
            [sys.executable, str(self.script), "60", "--",
             "/bin/bash", "-c", f'sh -c "exec -a {marker} sleep 60" & sleep 60'],
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, env=self.short_grace())
        try:
            deadline = time.monotonic() + 10
            while time.monotonic() < deadline:
                if subprocess.run(["pgrep", "-f", marker], capture_output=True,
                                  text=True).stdout.strip():
                    break
                time.sleep(0.05)
            self.assertTrue(
                subprocess.run(["pgrep", "-f", marker], capture_output=True,
                               text=True).stdout.strip(),
                "the child never started")
            wrapper.send_signal(signal.SIGTERM)
            wrapper.wait(timeout=30)
            deadline = time.monotonic() + 5
            survivors = "1"
            while time.monotonic() < deadline:
                survivors = subprocess.run(["pgrep", "-f", marker], capture_output=True,
                                           text=True).stdout.strip()
                if not survivors:
                    break
                time.sleep(0.1)
            self.assertEqual(survivors, "", "the child group survived the wrapper")
        finally:
            if wrapper.poll() is None:
                wrapper.kill()
                wrapper.wait(timeout=10)
            subprocess.run(["pkill", "-f", marker], check=False)

    @unittest.skipUnless(os.name == "posix", "POSIX process groups only")
    def test_interrupt_during_launch_kills_the_child_group(self) -> None:
        """Cancellation while Popen returns still cleans up the launched command."""
        directory = Path(self.temporary.name)
        spawned = directory / "spawned"
        child_ready = directory / "child-ready"
        interrupted = directory / "interrupted"
        release = directory / "release"
        terminated = directory / "terminated"
        # Run the real public CLI, pausing only Popen's return. A tracked handler
        # acknowledges signal delivery before the test lets launch finish, so this
        # exercises the startup window without a scheduler-dependent sleep.
        (directory / "sitecustomize.py").write_text(
            "import os, signal, subprocess, sys, time\n"
            "from pathlib import Path\n"
            "if os.path.abspath(sys.argv[0]) == os.environ.get('CJDOC_TEST_WRAPPER'):\n"
            "    directory = Path(os.environ['CJDOC_TEST_LAUNCH_DIRECTORY'])\n"
            "    real_popen = subprocess.Popen\n"
            "    real_signal = signal.signal\n"
            "    def tracked_signal(number, handler):\n"
            "        if callable(handler):\n"
            "            def tracked(number, frame):\n"
            "                (directory / 'interrupted').write_text(str(number))\n"
            "                return handler(number, frame)\n"
            "            return real_signal(number, tracked)\n"
            "        return real_signal(number, handler)\n"
            "    def paused_popen(*args, **kwargs):\n"
            "        process = real_popen(*args, **kwargs)\n"
            "        (directory / 'spawned').write_text(str(process.pid))\n"
            "        deadline = time.monotonic() + 10\n"
            "        while not (directory / 'release').exists():\n"
            "            if time.monotonic() >= deadline:\n"
            "                raise RuntimeError('launch was never released')\n"
            "            time.sleep(0.01)\n"
            "        return process\n"
            "    signal.signal = tracked_signal\n"
            "    subprocess.Popen = paused_popen\n",
            encoding="utf-8")
        child = (
            "import os, signal, sys, time\n"
            "from pathlib import Path\n"
            "def terminate(number, frame):\n"
            f"    Path({str(terminated)!r}).write_text('term')\n"
            "    sys.exit(0)\n"
            "signal.signal(signal.SIGTERM, terminate)\n"
            f"Path({str(child_ready)!r}).write_text(str(os.getpid()))\n"
            "time.sleep(60)\n")
        environment = self.short_grace()
        environment.update(PYTHONPATH=str(directory), CJDOC_TEST_WRAPPER=str(self.script),
                           CJDOC_TEST_LAUNCH_DIRECTORY=str(directory))
        wrapper = subprocess.Popen(
            [sys.executable, str(self.script), "60", "--", sys.executable, "-c", child],
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, env=environment)
        child_pid = None
        try:
            deadline = time.monotonic() + 10
            while time.monotonic() < deadline and not (spawned.exists() and child_ready.exists()):
                self.assertIsNone(wrapper.poll(), "wrapper exited before launching the child")
                time.sleep(0.01)
            if spawned.exists():
                child_pid = int(spawned.read_text())
            self.assertTrue(spawned.exists() and child_ready.exists(), "child never became ready")
            wrapper.send_signal(signal.SIGTERM)
            deadline = time.monotonic() + 10
            while time.monotonic() < deadline and not interrupted.exists() and wrapper.poll() is None:
                time.sleep(0.01)
            # The old implementation exits here without an installed handler. The
            # fixed one records the signal and must defer cleanup until binding.
            self.assertTrue(interrupted.exists(), "SIGTERM escaped startup cleanup")
            self.assertIsNone(wrapper.poll(), "startup cancellation was not deferred")
            release.write_text("continue", encoding="utf-8")
            wrapper.wait(timeout=30)
            self.assertEqual(wrapper.returncode, -signal.SIGTERM)
            self.assertTrue(terminated.exists(), "the launched child never received SIGTERM")
            with self.assertRaises(ProcessLookupError):
                os.kill(child_pid, 0)
        finally:
            release.touch()
            if wrapper.poll() is None:
                wrapper.kill()
                wrapper.wait(timeout=10)
            if child_pid is not None:
                try:
                    os.killpg(child_pid, signal.SIGKILL)
                except ProcessLookupError:
                    pass


    @unittest.skipUnless(os.name == "posix", "POSIX signals only")
    def test_launch_failure_preserves_errors_and_pending_cancellation(self) -> None:
        directory = Path(self.temporary.name)
        for interrupted in (False, True):
            with self.subTest(interrupted=interrupted):
                (directory / "sitecustomize.py").write_text(
                    "import os, signal, subprocess\n"
                    "def fail(*args, **kwargs):\n"
                    + ("    os.kill(os.getpid(), signal.SIGTERM)\n" if interrupted else "")
                    + "    raise OSError('launch failed')\n"
                    "subprocess.Popen = fail\n", encoding="utf-8")
                done = subprocess.run(
                    [sys.executable, str(self.script), "60", "--", "unused-command"],
                    env=dict(self.short_grace(), PYTHONPATH=str(directory)),
                    capture_output=True, text=True, timeout=10)
                self.assertEqual(done.returncode, -signal.SIGTERM if interrupted else 1)
                if not interrupted:
                    self.assertIn("OSError: launch failed", done.stderr)




def _called_workflows(workflow: str) -> set[str]:
    """The workflows one workflow invokes through `uses: ./.github/workflows/...`."""
    root = Path(__file__).resolve().parent.parent / ".github/workflows"
    path = root / workflow
    if not path.is_file():
        return set()
    text = path.read_text(encoding="utf-8")
    return {Path(name).name for name in re.findall(r"uses: \./\.github/workflows/([\w.-]+\.ya?ml)", text)}


def timing_artifact_stems() -> dict[str, set[str]]:
    """The `ci-timing-*` stems each workflow actually uploads, matrix expanded.

    A workflow names the artifact as `ci-timing-<stem>-${{ github.run_id }}-...`, so
    the stem is the text between that prefix and the run id, with `${{ matrix.NAME }}`
    replaced by each value the workflow's own `matrix:` declares.
    """
    uploads: dict[str, set[str]] = {}
    root = Path(__file__).resolve().parent.parent / ".github/workflows"
    for path in sorted(root.glob("*.yml")):
        text = path.read_text(encoding="utf-8")
        matrix: dict[str, set[str]] = {}
        for key, items in re.findall(r"^\s+(\w+): \[([^\]]*)\]$", text, re.MULTILINE):
            matrix[key] = {item.strip().strip("'\"") for item in items.split(",")}
        for key, item in re.findall(r"^\s+- (\w+): (\S+)$", text, re.MULTILINE):
            matrix.setdefault(key, set()).add(item.strip("'\""))
        found: set[str] = set()
        for template in re.findall(r"ci-timing-(.+?)-\$\{\{ github\.run_id \}\}", text):
            names = [template]
            for key in re.findall(r"\$\{\{ matrix\.(\w+) \}\}", template):
                placeholders = {name: None for name in names}
                names = [name.replace(f"${{{{ matrix.{key} }}}}", value)
                         for name in placeholders for value in matrix.get(key, set())]
            found.update(names)
        if path.name == "pages.yml":
            # Both named shard jobs call the same action with explicit indices.
            shard_values = re.findall(r"uses: \./\.github/actions/pages-browser-shard\n"
                                      r"\s+with:\n\s+shard: '([01])'", text)
            action = (root.parent / "actions/pages-browser-shard/action.yml").read_text(encoding="utf-8")
            for template in re.findall(r"ci-timing-(.+?)-\$\{\{ github\.run_id \}\}", action):
                found.update(template.replace("${{ inputs.shard }}", value) for value in shard_values)
        if found:
            uploads[path.name] = found
    return uploads


class PairedSampleTests(unittest.TestCase):
    """DONE-03's classification: never assume a condition the evidence omits."""

    def setUp(self) -> None:
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name)

    def write_artifact(self, name: str, cache: dict | None) -> None:
        directory = self.root / name
        directory.mkdir(parents=True)
        document = {"schemaVersion": "cjdoc.ci-stage/1", "stages": [
            {"stageId": "native", "kind": "native", "wallMs": 1.0,
             "environment": ({} if cache is None else {"cache": cache})}]}
        (directory / "stages.json").write_text(json.dumps(document), encoding="utf-8")

    def test_every_cost_bearing_cache_a_job_restores_is_recorded(self) -> None:
        """A job that restores several caches must report all the ones that cost time.

        The Pages browser shards restore the CJK fonts AND the Playwright browser
        build, and either miss lengthens the job. Recording only the fonts labelled a
        shard that had to download Chromium as warm, which pools it with a genuinely
        warm sample and could satisfy DONE-03's warm requirement on a false pairing.

        Nothing is exempt. `pip` is restored by setup-python, which is not an
        `actions/cache` step, so it never appears among the restored ids; an exemption
        set would therefore be inert today and would silently tolerate a future
        `actions/cache` restore added without a recorded key. Comparing every restore
        against every recorded key makes that addition fail loudly instead -- but only
        for restores that carry an `id: *-cache`, since that is how a restore is
        discovered here. The step count is therefore pinned to the number of such ids,
        so a cache step added with a differently-named id, or with no id at all (the
        style `reading-regressions` already uses), fails instead of falling outside the
        comparison and leaving the shard labelled wholly warm.
        """
        block = (Path(__file__).resolve().parent.parent
                 / ".github/actions/pages-browser-shard/action.yml").read_text(encoding="utf-8")
        restored = {match.removesuffix("-cache")
                    for match in re.findall(r"^\s+id: (\w+-cache)$", block, re.MULTILINE)}
        self.assertIn("playwright", restored)
        self.assertIn("font", restored)
        recorded = set()
        for value in re.findall(r"CJDOC_CACHE_STATE=([^\"\n]*)", block):
            recorded |= {part.split("=")[0].strip() for part in value.split(",") if "=" in part}
        # The step id (`font-cache`) and the recorded label (`fonts`) need not be
        # spelled alike, so compare them singularised.
        normalize = lambda name: name.rstrip("s")
        self.assertEqual({normalize(name) for name in restored},
                         {normalize(name) for name in recorded},
                         f"restores {sorted(restored)} but records {sorted(recorded)}")
        self.assertEqual(recorded, {"fonts", "playwright"},
                         f"recorded cache keys changed: {sorted(recorded)}")
        # Comparing the sets alone cannot tell which step feeds which key: recording
        # `playwright=${{ steps.font-cache.outputs.cache-hit ... }}` keeps both key
        # names present and labels every shard warm. Bind each key to its own step.
        bindings = dict(re.findall(
            r"(\w+)=\$\{\{ steps\.([\w-]+)\.outputs\.cache-hit", block))
        self.assertEqual(bindings,
                         {"fonts": "font-cache", "playwright": "playwright-cache"},
                         f"each recorded key must come from its own restore step: {bindings}")
        # `restored` can only see ids ending in `-cache`, so a cache step whose id is
        # named otherwise -- or omitted, which is valid `actions/cache` usage -- would
        # restore a cost-bearing cache and never enter the comparison above.
        cache_steps = len(re.findall(r"^\s+-?\s*uses: actions/cache@", block, re.MULTILINE))
        self.assertEqual(cache_steps, len(restored),
                         f"every cache step needs an `id: <name>-cache`: "
                         f"{cache_steps} step(s) vs {sorted(restored)}")

    def test_the_cache_state_comes_from_the_job_artifact(self) -> None:
        self.write_artifact("ci-timing-ci-linux-x64-1-1", {"cjv": "hit"})
        self.write_artifact("ci-timing-ci-windows-x64-1-1", {"cjv": "miss"})
        states = paired.job_cache_states(self.root)
        self.assertEqual(states["ci-timing-ci-linux-x64-1-1"], "hit")
        self.assertEqual(states["ci-timing-ci-windows-x64-1-1"], "miss")

    def write_shard_artifact(self, name: str, cache: dict) -> None:
        directory = self.root / name
        directory.mkdir(parents=True)
        document = {"schemaVersion": "cjdoc.ci-stage/1", "stages": [
            {"stageId": "browser", "kind": "browser-shard", "wallMs": 1.0,
             "environment": {"cache": cache}}]}
        (directory / "stages.json").write_text(json.dumps(document), encoding="utf-8")

    def test_a_shard_that_recorded_one_of_its_two_caches_is_not_called_warm(self) -> None:
        """A predating shard records `fonts` only; it must not fill the warm cell.

        The Playwright browser cache was added to this shard after the first Pages
        runs, and artifacts from those runs are retained for days. Their single key
        collapsed to a bare `hit`, so a shard that downloaded Chromium was pooled with
        a genuinely warm one -- exactly the false pairing the second key prevents.
        `unknown` is the honest label: `mixed` would claim a split that was never
        measured, and `hit` would claim a warmth the artifact does not support.
        """
        self.write_shard_artifact("shard-0-partial", {"fonts": "hit"})
        self.write_shard_artifact("shard-1-complete",
                                  {"fonts": "hit", "playwright": "hit"})
        self.write_shard_artifact("shard-2-split",
                                  {"fonts": "hit", "playwright": "miss"})
        states = paired.job_cache_states(self.root)
        self.assertEqual(states["shard-0-partial"], "unknown")
        self.assertEqual(states["shard-1-complete"], "hit")
        self.assertEqual(states["shard-2-split"], "mixed")

    def test_a_job_name_matches_its_own_artifact_toolchain_words_included(self) -> None:
        states = {"ci-timing-ci-linux-x64-1-1": "hit",
                  "ci-timing-ci-linux-native-1-1": "hit",
                  "ci-timing-ci-linux-python-1-1": "miss",
                  "ci-timing-ci-linux-cli-1-1": "hit",
                  "ci-timing-ci-macos-candidate-1-1": "miss",
                  "ci-timing-ci-macos-native-1-1": "hit",
                  "ci-timing-ci-macos-python-1-1": "hit",
                  "ci-timing-ci-macos-cli-1-1": "miss",
                  "ci-timing-ci-windows-candidate-1-1": "miss",
                  "ci-timing-ci-windows-native-1-1": "hit",
                  "ci-timing-ci-windows-python-1-1": "hit",
                  "ci-timing-ci-windows-cli-1-1": "miss"}
        # The job name carries `Cangjie`/`STS`/`stdx`, which the artifact name does not.
        self.assertEqual(paired._job_state_for("linux-x64 / browser & smoke", states),
                         "hit")
        self.assertEqual(paired._job_state_for("linux-x64 / native tests", states),
                         "hit")
        self.assertEqual(paired._job_state_for("linux-x64 / Python tools", states),
                         "miss")
        self.assertEqual(paired._job_state_for("linux-x64 / CLI & provider", states),
                         "hit")
        self.assertEqual(paired._job_state_for("macOS candidate / Cangjie STS + stdx", states),
                         "miss")
        self.assertEqual(paired._job_state_for("macos-arm64 / native tests", states),
                         "hit")
        self.assertEqual(paired._job_state_for("macos-arm64 / Python tools", states),
                         "hit")
        self.assertEqual(paired._job_state_for("macos-arm64 / CLI & provider", states),
                         "miss")
        self.assertEqual(paired._job_state_for("Windows candidate / Cangjie STS + stdx", states),
                         "miss")
        self.assertEqual(paired._job_state_for("windows-x64 / native tests", states),
                         "hit")
        self.assertEqual(paired._job_state_for("windows-x64 / Python tools", states),
                         "hit")
        self.assertEqual(paired._job_state_for("windows-x64 / CLI & provider", states),
                         "miss")

    def test_an_unrecorded_state_is_unknown_not_assumed(self) -> None:
        """The pre-existing history has no cache field; it must not become a cell."""
        self.write_artifact("ci-timing-ci-linux-x64-1-1", None)
        states = paired.job_cache_states(self.root)
        self.assertEqual(states["ci-timing-ci-linux-x64-1-1"], "unknown")
        self.assertEqual(paired._job_state_for("linux-x64 / Cangjie 1.2.0 STS + stdx", states),
                         "unknown")

    def test_a_run_mixing_states_is_recorded_per_job(self) -> None:
        """One run legitimately has both conditions; a run-level answer would hide it."""
        self.write_artifact("ci-timing-ci-linux-x64-1-1", {"cjv": "hit"})
        self.write_artifact("ci-timing-ci-macos-arm64-1-1", {"cjv": "miss"})
        states = paired.job_cache_states(self.root)
        self.assertEqual(sorted(states.values()), ["hit", "miss"])

    def test_a_stage_that_disagrees_with_itself_is_not_a_cell(self) -> None:
        directory = self.root / "ci-timing-ci-linux-x64-1-1"
        directory.mkdir(parents=True)
        (directory / "stages.json").write_text(json.dumps({"stages": [
            {"environment": {"cache": {"cjv": "hit"}}},
            {"environment": {"cache": {"cjv": "miss"}}}]}), encoding="utf-8")
        self.assertEqual(paired.job_cache_states(self.root)["ci-timing-ci-linux-x64-1-1"],
                         "mixed")

    def test_cells_are_keyed_by_job_shape_not_only_cache_state(self) -> None:
        """A Linux hit must never be pooled with a macOS miss."""
        samples = [
            {"run": 1, "attempt": 1, "revision": "a" * 8, "event": "push", "job": "linux-x64 / Cangjie",
             "shape": "linux-x64", "conclusion": "success", "state": "hit", "jobMinutes": 20.0,
             "runWallMinutes": 25.0, "runRunnerMinutes": 50.0},
            {"run": 2, "attempt": 1, "revision": "b" * 8, "event": "push", "job": "macos-arm64 / Cangjie",
             "shape": "macos-arm64", "conclusion": "success", "state": "miss", "jobMinutes": 10.0,
             "hasEvidence": True,
             "runWallMinutes": 25.0, "runRunnerMinutes": 50.0},
        ]
        out = self.root / "cells.md"
        result = paired.report(samples, "ci.yml", out)
        self.assertEqual(sorted(k.split("|")[0] for k in result["cells"]),
                         ["linux-x64/hit", "macos-arm64/miss"])
        text = out.read_text(encoding="utf-8")
        self.assertIn("linux-x64 / **hit**", text)
        self.assertIn("macos-arm64 / **miss**", text)

    def test_failed_jobs_are_listed_and_excluded_from_cells(self) -> None:
        samples = [
            {"run": 1, "attempt": 2, "revision": "c" * 8, "event": "push", "job": "linux-x64 / Cangjie",
             "shape": "linux-x64", "conclusion": "failure", "state": "n/a", "jobMinutes": 5.0,
             "runWallMinutes": 25.0, "runRunnerMinutes": 50.0},
        ]
        out = self.root / "failed.md"
        result = paired.report(samples, "ci.yml", out)
        self.assertEqual(result["cells"], {})
        self.assertEqual(result["failures"], 1)
        text = out.read_text(encoding="utf-8")
        self.assertIn("**failure**", text)
        self.assertIn("Re-run attempts present in this sample: 2", text)

    def test_a_job_shape_is_stable_across_toolchain_pins(self) -> None:
        self.assertEqual(paired.job_shape("linux-x64 / Cangjie 1.2.0 STS + stdx"), "linux-x64")
        self.assertEqual(paired.job_shape("linux-x64 / Cangjie 2.0.0 STS + stdx"), "linux-x64")
        self.assertEqual(paired.job_shape("Linux candidate / Linux candidate / Cangjie 1.2.0 STS + stdx"),
                         "linux candidate")
        self.assertEqual(paired.job_shape("macOS candidate / Cangjie STS + stdx"), "macos candidate")
        self.assertEqual(paired.job_shape("Windows candidate / Cangjie STS + stdx"), "windows candidate")

    def test_sharded_acceptance_jobs_keep_distinct_paired_sample_shapes(self) -> None:
        shapes = [
            paired.job_shape("linux-x64 / browser & smoke"),
            paired.job_shape("linux-x64 / native tests"),
            paired.job_shape("linux-x64 / Python tools"),
            paired.job_shape("linux-x64 / CLI & provider"),
            paired.job_shape("macos-arm64 / native tests"),
            paired.job_shape("macos-arm64 / Python tools"),
            paired.job_shape("macos-arm64 / CLI & provider"),
            paired.job_shape("windows-x64 / native tests"),
            paired.job_shape("windows-x64 / Python tools"),
            paired.job_shape("windows-x64 / CLI & provider"),
        ]
        self.assertEqual(len(set(shapes)), len(shapes), shapes)
        self.assertNotIn("linux-x64", shapes)
        self.assertNotIn("macos-arm64", shapes)
        self.assertNotIn("windows-x64", shapes)
        # Cold Python shards and warm CLI shards on the same platform/condition must
        # never pool into a single paired-sample cell.
        samples = [
            {"run": 1, "attempt": 1, "revision": "a", "revisionFull": "a" * 40,
             "event": "push", "job": "linux-x64 / Python tools",
             "shape": paired.job_shape("linux-x64 / Python tools"),
             "conclusion": "success", "state": "miss", "condition": "same-cond",
             "hasEvidence": True, "browserDriven": False, "jobMinutes": 15.0,
             "runWallMinutes": 20.0, "runRunnerMinutes": 60.0},
            {"run": 2, "attempt": 1, "revision": "b", "revisionFull": "b" * 40,
             "event": "push", "job": "linux-x64 / CLI & provider",
             "shape": paired.job_shape("linux-x64 / CLI & provider"),
             "conclusion": "success", "state": "hit", "condition": "same-cond",
             "hasEvidence": True, "browserDriven": False, "jobMinutes": 24.0,
             "runWallMinutes": 28.0, "runRunnerMinutes": 60.0},
        ]
        out = self.root / "sharded-cells.md"
        result = paired.report(samples, "ci.yml", out)
        self.assertEqual(result["cells"], {
            "linux-x64 / python tools/miss|same-cond": 1,
            "linux-x64 / cli & provider/hit|same-cond": 1,
        })
        self.assertEqual(result["pairedPerCondition"], {
            "linux-x64 / python tools|same-cond": 0,
            "linux-x64 / cli & provider|same-cond": 0,
        })

    def test_the_two_linux_artifacts_are_never_confused(self) -> None:
        """The candidate and the acceptance job must not share a state by tie-break."""
        states = {"ci-timing-build-linux-candidate-1-1": "hit",
                  "ci-timing-ci-linux-x64-1-1": "miss"}
        self.assertEqual(paired._job_state_for(
            "Linux candidate / Linux candidate / Cangjie 1.2.0 STS + stdx", states), "hit")
        self.assertEqual(paired._job_state_for(
            "linux-x64 / Cangjie 1.2.0 STS + stdx", states), "miss")

    def test_a_job_without_a_timing_artifact_is_never_a_requirement(self) -> None:
        """`CI required` can never be hit or miss, so it must not appear as a cell."""
        samples = [
            {"run": 1, "attempt": 1, "revision": "d" * 8, "event": "push", "job": "CI required",
             "shape": "ci required", "conclusion": "success", "state": "unknown", "jobMinutes": 0.1,
             "runWallMinutes": 25.0, "runRunnerMinutes": 50.0},
            {"run": 1, "attempt": 1, "revision": "d" * 8, "event": "push",
             "job": "linux-x64 / Cangjie", "shape": "linux-x64", "conclusion": "success",
             "state": "hit", "jobMinutes": 20.0,
             "runWallMinutes": 25.0, "runRunnerMinutes": 50.0},
        ]
        out = self.root / "req.md"
        result = paired.report(samples, "ci.yml", out)
        self.assertEqual(sorted(k.split("|")[0] for k in result["cells"]), ["linux-x64/hit"])
        text = out.read_text(encoding="utf-8")
        self.assertNotIn("**ci required**", text)
        self.assertNotIn("ci required / **hit**", text)

    def test_a_job_with_one_cache_hit_and_one_miss_is_not_called_unrecorded(self) -> None:
        """`mixed` is a recorded condition, and the report must not describe it as absent.

        A Pages browser shard now records both the font and the Playwright caches, so a
        run where one hit and the other missed is a real outcome, not a gap in the
        evidence. Calling it "carry no cache state" would blame the artifact for a
        condition it recorded correctly, and would hide the sample shape that most
        needs a warning: it is excluded from both cells, so DONE-03 can never count it.
        """
        def sample(state):
            return {"run": 1, "attempt": 1, "revision": "e" * 40, "event": "push",
                    "job": "Browser shard 0", "shape": "browser shard 0",
                    "conclusion": "success", "state": state, "jobMinutes": 4.0,
                    "runWallMinutes": 6.0, "runRunnerMinutes": 12.0, "hasEvidence": True}
        # A job with NO stage evidence is `unknown` too, and must be named by its own
        # sentence rather than swept into the mixed branch's arithmetic.
        witness = dict(sample("unknown"), job="Assemble final site",
                       shape="assemble-site", hasEvidence=False)
        out = self.root / "mixed.md"
        paired.report([sample("hit") for _ in range(5)] + [sample("mixed"), witness],
                      "pages.yml", out)
        text = out.read_text(encoding="utf-8")
        self.assertIn("restored caches in different states", text)
        self.assertIn("1 job(s) (browser shard 0) restored caches in different states", text)
        self.assertNotIn("carry no cache state", text)
        self.assertIn("2 successful job(s) are excluded from the cells", text)
        self.assertIn("assemble-site record no stage evidence", text)

    def test_an_unknown_cache_state_is_still_described_as_unrecorded(self) -> None:
        """The complement: a genuinely missing state keeps the older wording.

        Both branches share one paragraph, so pinning only the `mixed` case would let a
        rewrite collapse them and silently delete the sentence that tells a reader a
        cache-bearing job was excluded because nothing was recorded.
        """
        blank = {"run": 1, "attempt": 1, "revision": "f" * 40, "event": "push",
                 "job": "Assemble final site", "shape": "assemble-site",
                 "conclusion": "success", "state": "unknown", "jobMinutes": 4.0,
                 "runWallMinutes": 6.0, "runRunnerMinutes": 12.0, "hasEvidence": True}
        out = self.root / "unknown.md"
        paired.report([blank], "pages.yml", out)
        text = out.read_text(encoding="utf-8")
        self.assertIn("carry no cache state", text)
        self.assertNotIn("restored caches in different states", text)

    def test_attempts_are_enumerated_not_resolved_to_the_latest(self) -> None:
        calls = []

        def fake_samples(repository, run, run_id, attempt, cache_root, earlier, failures,
                         workflow):
            calls.append(attempt)
            return [], set()

        original_samples = paired._attempt_samples
        original_runs = paired.workflow_runs
        paired._attempt_samples = fake_samples
        paired.workflow_runs = lambda *a, **k: [
            {"id": 7, "run_attempt": 3, "head_sha": "e" * 40, "event": "push",
             "status": "completed", "conclusion": "success"}]
        try:
            paired.collect("o/r", "CI", 1, self.root)
        finally:
            paired._attempt_samples = original_samples
            paired.workflow_runs = original_runs
        self.assertEqual(calls, [1, 2, 3])

    def test_a_cache_bearing_shape_stays_a_requirement_when_unknown(self) -> None:
        """A platform whose artifacts expired must still show as an unmet cell."""
        samples = [
            {"run": 1, "attempt": 1, "revision": "f" * 8, "event": "push",
             "job": "macos-arm64 / Cangjie", "shape": "macos-arm64", "conclusion": "success",
             "state": "unknown", "jobMinutes": 17.0, "hasEvidence": True,
             "runWallMinutes": 25.0, "runRunnerMinutes": 50.0},
        ]
        out = self.root / "expired.md"
        paired.report(samples, "ci.yml", out)
        text = out.read_text(encoding="utf-8")
        self.assertIn("macos-arm64 / **miss**", text)
        self.assertIn("macos-arm64 / **hit**", text)

    def test_an_orchestration_job_is_not_a_cache_requirement(self) -> None:
        self.assertIsNone(paired.job_artifact_stem("CI required"))
        self.assertIsNone(paired.job_artifact_stem("Classify changes"))
        self.assertEqual(paired.job_artifact_stem("linux-x64 / Cangjie"), "ci-linux-x64")

    def test_a_failed_only_shape_is_still_a_requirement(self) -> None:
        """A platform that only ever failed must report zero successful samples."""
        samples = [
            {"run": 1, "attempt": 1, "revision": "9" * 8, "event": "push",
             "job": "windows-x64 / Cangjie", "shape": "windows-x64", "conclusion": "failure",
             "state": "n/a", "jobMinutes": 5.0, "hasEvidence": True,
             "runWallMinutes": 25.0, "runRunnerMinutes": 50.0},
            {"run": 2, "attempt": 1, "revision": "8" * 8, "event": "push",
             "job": "linux-x64 / Cangjie", "shape": "linux-x64", "conclusion": "success",
             "state": "hit", "jobMinutes": 20.0, "hasEvidence": True,
             "runWallMinutes": 25.0, "runRunnerMinutes": 50.0},
        ]
        out = self.root / "failed-shape.md"
        paired.report(samples, "ci.yml", out)
        text = out.read_text(encoding="utf-8")
        self.assertIn("windows-x64 / **hit**", text)
        self.assertIn("windows-x64 / **miss**", text)

    def test_a_carried_forward_job_is_not_counted_twice(self) -> None:
        """A re-run's attempt 2 must not re-charge a job attempt 1 already ran."""
        calls = {}

        def fake_attempt(repository, run, run_id, attempt, cache_root, earlier, failures,
                         workflow):
            # Attempt 2 returns the same job name and started_at as attempt 1.
            job = {"name": "macos-arm64 / Cangjie", "started_at": "2026-01-01T00:00:00Z",
                   "conclusion": "success", "id": 1}
            kept = [(job, "e")] if (job["name"], job["started_at"]) not in earlier else []
            calls[attempt] = len(kept)
            return ([{"run": run_id, "attempt": attempt, "revision": "a" * 8, "event": "push",
                       "job": job["name"][:34], "shape": "macos-arm64", "conclusion": "success",
                       "state": "hit", "jobMinutes": 1.0,
                       "runWallMinutes": 1.0, "runRunnerMinutes": 1.0} for _ in range(len(kept))],
                    {(job["name"], job["started_at"])})

        original = paired._attempt_samples
        original_runs = paired.workflow_runs
        paired._attempt_samples = fake_attempt
        paired.workflow_runs = lambda *a, **k: [
            {"id": 5, "run_attempt": 2, "head_sha": "b" * 40, "event": "push",
             "status": "completed", "conclusion": "success"}]
        try:
            paired.collect("o/r", "CI", 1, self.root)
        finally:
            paired._attempt_samples = original
            paired.workflow_runs = original_runs
        self.assertEqual(calls, {1: 1, 2: 0}, "the carried-forward job must be dropped")

    def test_the_same_shape_under_two_conditions_is_two_cells(self) -> None:
        """A hit and a miss are distinct cells; the revision is not part of the key."""
        def sample(rev, state, minutes):
            return {"run": 1, "attempt": 1, "revision": rev, "event": "push",
                    "job": "linux-x64 / Cangjie", "shape": "linux-x64",
                    "conclusion": "success", "state": state, "jobMinutes": minutes, "hasEvidence": True,
                    "condition": "ubuntu|1.2.0|d|x86_64|--jobs 1,-O1",
                    "runWallMinutes": 25.0, "runRunnerMinutes": 50.0}

        samples = [sample("a" * 40, "miss", 20.0), sample("b" * 40, "hit", 10.0)]
        out = self.root / "conditions.md"
        result = paired.report(samples, "ci.yml", out)
        self.assertEqual(len(result["cells"]), 2, result["cells"])
        text = out.read_text(encoding="utf-8")
        # The environment is the pairing unit, and revisions are still visible.
        self.assertIn("ubuntu|1.2.0|d|x86_64", text)

    def test_two_revisions_under_one_environment_share_a_cell(self) -> None:
        """DONE-03's before/after samples are different commits by definition.

        Keying on the revision made every push its own cell with a single sample, so
        five per cell was unreachable. Samples of the same shape, state and
        environment must pool across revisions, and the cell must name those
        revisions so the pooling is not silent.
        """
        def sample(rev, state, minutes):
            return {"run": 1, "attempt": 1, "revision": rev, "event": "push",
                    "job": "linux-x64 / Cangjie", "shape": "linux-x64",
                    "conclusion": "success", "state": state, "jobMinutes": minutes,
                    "hasEvidence": True,
                    "condition": "ubuntu|1.2.0|d|x86_64|--jobs 1,-O1",
                    "runWallMinutes": 25.0, "runRunnerMinutes": 50.0}

        samples = [sample(f"{n:040x}", "hit", 10.0) for n in range(1, 6)]
        out = self.root / "pooled.md"
        result = paired.report(samples, "ci.yml", out)
        key = "linux-x64/hit|ubuntu|1.2.0|d|x86_64|--jobs 1,-O1"
        self.assertEqual(result["cells"].get(key), 5, result["cells"])
        text = out.read_text(encoding="utf-8")
        self.assertIn("revisions=", text)

    def test_five_hits_and_five_misses_under_different_conditions_is_not_met(self) -> None:
        """The paired comparison needs BOTH conditions under the SAME condition."""
        def sample(env, state):
            return {"run": 1, "attempt": 1, "revision": "a" * 40, "event": "push",
                    "job": "linux-x64 / Cangjie", "shape": "linux-x64",
                    "conclusion": "success", "state": state, "jobMinutes": 10.0,
                    "condition": env, "runWallMinutes": 25.0, "runRunnerMinutes": 50.0}
        # Five hits and five misses, but under DIFFERENT environments: each state is
        # satisfied alone while no single matched environment has both.
        samples = [sample("ubuntu|1.2.0|d|x86_64|--jobs 1,-O1", "hit") for _ in range(5)]
        samples += [sample("macos|1.2.0|e|aarch64|--jobs 1,-O1", "miss") for _ in range(5)]
        out = self.root / "crossed.md"
        result = paired.report(samples, "ci.yml", out)
        text = out.read_text(encoding="utf-8")
        self.assertFalse(any(count >= 5 for count in result["pairedPerCondition"].values()),
                         result["pairedPerCondition"])
        self.assertIn("paired samples under this condition: 0 — NOT met", text)

    def test_a_met_cell_names_the_axes_it_could_not_compare(self) -> None:
        """A count reached only on the recorded axes must not read as a full match.

        DONE-03 names the browser and font set as part of the matched condition. No
        producer records those slots, so five hits and five misses under one toolchain
        signature say nothing about them. Reporting a bare "met" closes an experiment
        that was never run, so the verdict has to name what it could not compare.
        """
        def sample(state):
            return {"run": 1, "attempt": 1, "revision": "a" * 40, "event": "push",
                    "job": "macos-arm64 / Cangjie", "shape": "macos-arm64",
                    "conclusion": "success", "state": state, "jobMinutes": 10.0,
                    "condition": "macos15|1.2.0|d|aarch64|f||||--jobs 1,-O1",
                    "runWallMinutes": 25.0, "runRunnerMinutes": 50.0}
        samples = [sample("hit") for _ in range(5)] + [sample("miss") for _ in range(5)]
        out = self.root / "axes.md"
        result = paired.report(samples, "ci.yml", out)
        text = out.read_text(encoding="utf-8")
        self.assertEqual(result["unrecordedAxes"],
                         ["browser version", "browser identity", "font set"])
        self.assertIn("paired samples under this condition: 5 — met on the recorded axes "
                      "only -- browser version, browser identity, font set not recorded, "
                      "so this is not yet a full DONE-03 match", text)
        # The unqualified verdict must not appear anywhere: a reader skimming the
        # requirement section must not see "5 — met" and stop there.
        self.assertNotIn(": 5 — met\n", text)

    def test_a_recorded_axis_is_not_reported_as_unrecorded(self) -> None:
        """The qualification must follow the data, not be hard-coded.

        If a producer starts recording the browser and font set, the signature carries
        it and the verdict stops disclaiming it -- otherwise the report would keep
        hedging forever after the gap was closed.
        """
        def sample(state, revision):
            return {"run": 1, "attempt": 1, "revision": revision, "event": "push",
                    "job": "macos-arm64 / Cangjie", "shape": "macos-arm64",
                    "conclusion": "success", "state": state, "jobMinutes": 10.0,
                    # `job_conditions` appends the axes its browser stages attested;
                    # a condition without that marker came from an artifact whose
                    # browser stage reported nothing, which stays unrecorded.
                    "condition": "macos15|1.2.0|d|aarch64|f|152.0|chromium-123|"
                                 "fonts-sha|--jobs 1,-O1"
                                 "|browser=browserVersion,browserIdentity,fontSetDigest",
                    "runWallMinutes": 25.0, "runRunnerMinutes": 50.0}
        samples = ([sample("hit", f"{n:040x}") for n in range(1, 6)]
                   + [sample("miss", f"{n:040x}") for n in range(6, 11)])
        out = self.root / "recorded-axes.md"
        result = paired.report(samples, "ci.yml", out)
        text = out.read_text(encoding="utf-8")
        self.assertEqual(result["unrecordedAxes"], [])
        self.assertIn("paired samples under this condition: 5 — met", text)

    def test_a_recorded_axis_does_not_excuse_an_older_condition(self) -> None:
        """A newer condition recording the axis must not clear an older cell's verdict.

        The axis list is per condition. If it were the union over the whole report,
        one modern condition would mark browser/font as recorded and an old cell with
        five pairs would print a bare `met` even though nothing compared that axis for
        it -- exactly the overstatement the qualified verdict exists to prevent.
        """
        def sample(state, condition, revision):
            return {"run": 1, "attempt": 1, "revision": revision, "event": "push",
                    "job": "macos-arm64 / Cangjie", "shape": "macos-arm64",
                    "conclusion": "success", "state": state, "jobMinutes": 10.0,
                    "condition": condition, "runWallMinutes": 25.0,
                    "runRunnerMinutes": 50.0}
        old = "macos15|1.2.0|d|aarch64|f||||--jobs 1,-O1"
        new = ("macos15|1.2.0|d|aarch64|f|152.0|chromium-123|fonts-sha|--jobs 1,-O1"
               "|browser=browserVersion,browserIdentity,fontSetDigest")
        samples = ([sample("hit", old, f"{n:040x}") for n in range(1, 6)]
                   + [sample("miss", old, f"{n:040x}") for n in range(6, 11)]
                   + [sample("hit", new, f"{n:040x}") for n in range(11, 16)])
        out = self.root / "mixed-axes.md"
        result = paired.report(samples, "ci.yml", out)
        text = out.read_text(encoding="utf-8")
        # Read only the requirement section: the condition strings also appear in the
        # matched-cells table above, so splitting on the whole document would slice
        # between two rows instead of between verdicts.
        section = text.split("## Requirement check")[1]
        lines = [line for line in section.splitlines() if line.startswith("* ")]
        old_lines = [line for line in lines if f"`{old}`" in line]
        new_lines = [line for line in lines if f"`{new}`" in line]
        # The old cell must still be qualified under both states...
        self.assertEqual(len(old_lines), 2, old_lines)
        for line in old_lines:
            self.assertIn("met on the recorded axes only", line)
        # ...while the new cell, which did record them, gets the plain verdict.
        self.assertEqual(len(new_lines), 2, new_lines)
        self.assertEqual(new_lines[1], f"* macos-arm64 / **hit** `{new}`: 5 collected — met",
                         new_lines[1])
        self.assertNotIn("recorded axes only", "\n".join(new_lines))
        # The report-wide list stays conservative: an axis still unrecorded somewhere.
        self.assertEqual(result["unrecordedAxes"],
                         ["browser version", "browser identity", "font set"])

    def test_the_axis_list_survives_a_job_with_no_cache_state(self) -> None:
        """`unrecordedAxes` must not be clobbered by the unclassified-job block.

        That block computes which shapes lack a cache state. Reusing the name
        `unrecorded` for it silently replaced the axis list with a list of job shapes,
        so the value returned to the caller -- and any gate reading it -- depended on
        whether some unrelated job happened to record no state.
        """
        def sample(conclusion, state):
            return {"run": 1, "attempt": 1, "revision": "a" * 40, "event": "push",
                    "job": "macos-arm64 / Cangjie", "shape": "macos-arm64",
                    "conclusion": conclusion, "state": state, "jobMinutes": 10.0,
                    "condition": "macos15|1.2.0|d|aarch64|f||||--jobs 1,-O1",
                    "hasEvidence": True, "runWallMinutes": 25.0,
                    "runRunnerMinutes": 50.0}
        samples = [sample("success", "hit") for _ in range(5)]
        # A successful cache-bearing job with no cache state and no evidence: this is
        # the case that used to overwrite the axis list.
        samples.append(sample("success", "unknown"))
        out = self.root / "unknown-state.md"
        result = paired.report(samples, "ci.yml", out)
        text = out.read_text(encoding="utf-8")
        self.assertIn("carry no cache state", text)
        self.assertEqual(result["unrecordedAxes"],
                         ["browser version", "browser identity", "font set"])

    def test_a_multistage_job_attests_the_axis_from_its_browser_stage(self) -> None:
        """The axis belongs to the stage that rendered, not to every stage.

        The real Linux acceptance artifact opens with a preflight stage that has no
        browser and only later runs `html-a11y` with one. Requiring a Chromium version
        from EVERY stage tuple made the axis unreachable for exactly the job DONE-03
        samples, so the attestation is read from the browser-kind stages.
        """
        root = self.root / "multistage-axes"
        base = {"runnerImage": "ubuntu22", "sdkVersion": "1.2.0", "stdxDigest": "d",
                "toolchainTarget": "x86_64", "toolchainFingerprint": "f",
                "browserVersion": "", "browserIdentity": "", "fontSetDigest": "",
                "compileOptions": ["--jobs 1", "-O1"]}
        rendered = dict(base, browserVersion="143.0.7499.4",
                        browserIdentity="chromium", fontSetDigest="fe73356062ea")
        silent = dict(base, compileOptions=["--jobs 1", "-O1", "--LTO"])
        for name, stages in (
                ("rendered", [{"kind": "python", "environment": base},
                              {"kind": "browser", "environment": rendered}]),
                ("silent", [{"kind": "python", "environment": base},
                            {"kind": "browser", "environment": silent}]),
                ("nobrowser", [{"kind": "python", "environment": base},
                               {"kind": "cli", "environment": silent}])):
            directory = root / name
            directory.mkdir(parents=True)
            (directory / "stages.json").write_text(
                json.dumps({"stages": stages}), encoding="utf-8")
        conditions = paired.job_conditions(root)
        # The preflight stage has no browser identity and does not have to: the browser
        # stage that really rendered attests the axis.
        self.assertEqual(unrecorded_axes({conditions["rendered"]}), [])
        # A browser stage that launched and reported nothing is NOT excused.
        self.assertEqual(unrecorded_axes({conditions["silent"]}),
                         ["browser version", "browser identity", "font set"])
        # A job with no browser stage records no marker, so nothing is attested -- the
        # caller decides that this is "not applicable" rather than "not recorded".
        self.assertNotIn("|browser=", conditions["nobrowser"])
        self.assertEqual(unrecorded_axes({conditions["nobrowser"]}),
                         ["browser version", "browser identity", "font set"])

    def test_a_job_with_no_browser_stage_is_not_asked_for_the_axis(self) -> None:
        """A job that never opens a page has no browser/font condition to match.

        `ci.yml` installs Chromium only for the Linux job's `html-a11y` stage, so macOS
        and Windows build and test without rendering anything. Reporting their cells as
        "met on the recorded axes only" would describe a gap that does not exist and
        would keep DONE-03 unmet forever. The verdict must still SAY the axis is not
        applicable: "matched on every axis" and "axis not applicable" are different
        claims and must not print identically.
        """
        def sample(state, browser_driven):
            return {"run": 1, "attempt": 1, "revision": "a" * 40, "event": "push",
                    "job": "macos-arm64 / Cangjie", "shape": "macos-arm64",
                    "conclusion": "success", "state": state, "jobMinutes": 10.0,
                    "condition": "macos15|1.2.0|d|aarch64|f||||--jobs 1,-O1",
                    "browserDriven": browser_driven, "runWallMinutes": 25.0,
                    "runRunnerMinutes": 50.0}
        samples = ([sample("hit", False) for _ in range(5)]
                   + [sample("miss", False) for _ in range(5)])
        out = self.root / "no-browser.md"
        result = paired.report(samples, "ci.yml", out)
        text = out.read_text(encoding="utf-8")
        section = text.split("## Requirement check")[1]
        self.assertIn("paired samples under this condition: 5 — met -- browser/font axis "
                      "not applicable (no stage of this job drives a browser)", section)
        self.assertNotIn("met on the recorded axes only", section)
        # A shape that was excused must not make the report-wide list claim the axis is
        # recorded: no producer recorded it, there was simply nothing to record.
        self.assertEqual(result["unrecordedAxes"], [])

    def test_a_browser_driving_job_still_has_to_record_the_axis(self) -> None:
        """Excusing non-browser jobs must not excuse a job that really renders.

        The Linux job runs `html-a11y`, so its samples DO have a browser/font condition,
        and in this fixture nothing recorded it. If applicability were decided
        report-wide -- "some shape does not use a browser, so drop the axis" -- the
        Linux cell would print a bare `met` for an axis it never compared.
        """
        def sample(shape, condition, browser_driven):
            return {"run": 1, "attempt": 1, "revision": "a" * 40, "event": "push",
                    "job": f"{shape} / Cangjie", "shape": shape,
                    "conclusion": "success", "state": "hit", "jobMinutes": 10.0,
                    "condition": condition, "browserDriven": browser_driven,
                    "runWallMinutes": 25.0, "runRunnerMinutes": 50.0}
        macos = "macos15|1.2.0|d|aarch64|f||||--jobs 1,-O1"
        linux = "ubuntu22|1.2.0|d|x86_64|f||||--jobs 1,-O1"
        samples = ([sample("macos-arm64", macos, False) for _ in range(5)]
                   + [sample("linux-x64", linux, True) for _ in range(5)])
        out = self.root / "mixed-browser.md"
        result = paired.report(samples, "ci.yml", out)
        section = out.read_text(encoding="utf-8").split("## Requirement check")[1]
        linux_lines = [line for line in section.splitlines()
                       if line.startswith("* ") and f"`{linux}`" in line]
        # Both states print a row; only the hit reaches five.
        self.assertEqual(len(linux_lines), 2, linux_lines)
        qualified = [line for line in linux_lines if "5 collected" in line]
        self.assertEqual(len(qualified), 1, qualified)
        self.assertIn("met on the recorded axes only", qualified[0])
        self.assertNotIn("not applicable", qualified[0])
        self.assertEqual(result["unrecordedAxes"],
                         ["browser version", "browser identity", "font set"])

    def test_every_stage_kind_that_launches_chromium_makes_a_job_browser_driving(self) -> None:
        """Applicability is derived from recorded KINDS, and three of them drive Chromium.

        `ci.yml` records `html-a11y` as `browser`; `pages.yml` records each shard as
        `browser-shard` and the reading job as `reading`. All three call
        `playwright.chromium.launch` (`showcase_contract/browser.py`,
        `showcase_contract/browser_reading_regressions.py`). A launch kind missing from
        the set is the dangerous direction: the cell would print "not applicable" while
        its stage really rendered pages. Kinds that never open a browser must stay out,
        or a compile-only job would be qualified forever instead of excused.
        """
        root = self.root / "usage"
        # artifact directory name -> the stage kind its record carries
        recorded = {"linux": "browser", "shard": "browser-shard", "reading": "reading",
                    "python": "python", "merge": "merge", "assemble": "site-assemble",
                    "reproduce": "source-reproduction", "build": "build"}
        expected = {name: kind in paired.BROWSER_STAGE_KINDS
                    for name, kind in recorded.items()}
        for name, kind in recorded.items():
            directory = root / name
            directory.mkdir(parents=True)
            (directory / "stages.json").write_text(
                json.dumps({"stages": [{"kind": kind}]}), encoding="utf-8")
        usage = paired.job_browser_usage(root)
        self.assertEqual(usage, expected)
        # The three launching kinds specifically, so a set that dropped one cannot pass
        # by redefining what `expected` derives from.
        for name in ("linux", "shard", "reading"):
            self.assertTrue(usage[name], name)
        # Every recognised kind must be a kind the recorder will actually write, or the
        # applicability rule would key on a string no stage can ever produce.
        self.assertTrue(paired.BROWSER_STAGE_KINDS <= ci_stage.STAGE_KINDS)

    def test_a_job_browser_drives_if_any_of_its_artifacts_launched_a_browser(self) -> None:
        """The OLDEST artifact must not be the one that excuses the axis.

        `_job_browser_for` resolves a job to the FIRST artifact directory whose name
        contains its stem, and artifacts sort by directory name. A job whose older
        sample predates its browser stage would therefore report False while its newer
        samples really rendered pages.
        """
        root = self.root / "any-artifact"
        for name, kind in (("000-ci-timing-ci-linux-x64-1-1", "python"),
                           ("999-ci-timing-ci-linux-x64-2-1", "browser")):
            directory = root / name
            directory.mkdir(parents=True)
            (directory / "stages.json").write_text(
                json.dumps({"stages": [{"kind": kind}]}), encoding="utf-8")
        usage = paired.job_browser_usage(root)
        self.assertEqual(usage, {"000-ci-timing-ci-linux-x64-1-1": False,
                                 "999-ci-timing-ci-linux-x64-2-1": True})
        # The older artifact recorded no browser stage; the shape must still be treated
        # as browser-driving, because one of its artifacts really rendered pages.
        self.assertTrue(paired._job_browser_for("linux-x64 / Cangjie", usage))
        # A job with no artifact at all cannot claim it had a browser stage.
        self.assertFalse(paired._job_browser_for("CI required", usage))

    def test_a_collected_job_carries_the_browser_usage_it_recorded(self) -> None:
        """`report` decides applicability from the sample, so the field must be set.

        The verdict tests above build sample dicts by hand and would keep passing even
        if `_attempt_samples` stopped recording the value: the conservative default
        would then make every shape look browser-driving, and a job that genuinely has
        no browser stage would be qualified forever. This drives the real collection
        path, so dropping the field fails here.
        """
        def write_evidence(directory: Path, kind: str) -> None:
            directory.mkdir(parents=True, exist_ok=True)
            (directory / "stages.json").write_text(
                json.dumps({"stages": [{"kind": kind, "environment": {}}]}),
                encoding="utf-8")

        jobs = [{"name": "linux-x64 / browser & smoke", "conclusion": "success", "id": 1,
                 "started_at": "2026-01-01T00:00:00Z",
                 "completed_at": "2026-01-01T00:10:00Z"},
                {"name": "macos-arm64 / CLI & provider", "conclusion": "success", "id": 2,
                 "started_at": "2026-01-01T00:00:00Z",
                 "completed_at": "2026-01-01T00:10:00Z"}]
        kinds = {"ci-linux-x64": "browser", "ci-macos-cli": "cli"}

        def fake_download(_repository, run_id, attempt, evidence):
            for stem, kind in kinds.items():
                write_evidence(Path(evidence) / f"ci-timing-{stem}-{run_id}-{attempt}", kind)
            return []

        original_download = paired.download_evidence
        original_jobs = paired.jobs_of
        paired.download_evidence = fake_download
        paired.jobs_of = lambda *a, **k: jobs
        try:
            samples, _ = paired._attempt_samples(
                "o/r", {"head_sha": "a" * 40, "event": "push"}, 7, 1, self.root, set(),
                [], "ci.yml")
        finally:
            paired.download_evidence = original_download
            paired.jobs_of = original_jobs
        driven = {sample["shape"]: sample["browserDriven"] for sample in samples}
        self.assertEqual(driven, {"linux-x64 / browser & smoke": True,
                                  "macos-arm64 / cli & provider": False})

    def test_a_sample_without_the_usage_field_is_treated_as_browser_driving(self) -> None:
        """An omitted field must not be what excuses an axis.

        Older callers build sample dicts by hand. Defaulting a missing
        `browserDriven` to False would let any such caller quietly weaken the
        requirement; the conservative default is that the job does render.
        """
        sample = {"run": 1, "attempt": 1, "revision": "a" * 40, "event": "push",
                  "job": "macos-arm64 / Cangjie", "shape": "macos-arm64",
                  "conclusion": "success", "state": "hit", "jobMinutes": 10.0,
                  "condition": "macos15|1.2.0|d|aarch64|f||||--jobs 1,-O1",
                  "runWallMinutes": 25.0, "runRunnerMinutes": 50.0}
        out = self.root / "implicit-browser.md"
        result = paired.report([dict(sample) for _ in range(5)], "ci.yml", out)
        section = out.read_text(encoding="utf-8").split("## Requirement check")[1]
        self.assertIn("met on the recorded axes only", section)
        self.assertEqual(result["unrecordedAxes"],
                         ["browser version", "browser identity", "font set"])

    def test_the_pairing_signature_excludes_the_revision(self) -> None:
        """`job_conditions` must key on the environment only.

        Two artifacts recorded from the SAME environment but DIFFERENT commits have to
        produce the same signature, or DONE-03's before/after pairing is impossible.
        """
        root = self.root / "conditions-evidence"
        for name, commit in (("a", "a" * 40), ("b", "b" * 40)):
            directory = root / name
            directory.mkdir(parents=True)
            (directory / "stages.json").write_text(json.dumps({"stages": [{
                "environment": {"checkoutCommit": commit, "runnerImage": "ubuntu22",
                                "sdkVersion": "1.2.0", "stdxDigest": "d",
                                "toolchainTarget": "x86_64", "compileOptions": ["--jobs 1", "-O1"]}
            }]}), encoding="utf-8")
        conditions = paired.job_conditions(root)
        self.assertEqual(len(conditions), 2)
        signatures = set(conditions.values())
        self.assertEqual(len(signatures), 1, signatures)
        self.assertNotIn("a" * 40, signatures.pop())

    def test_a_later_stage_with_different_flags_is_not_pooled(self) -> None:
        """The signature must cover EVERY stage, not only the first."""
        root = self.root / "stage-flags"
        for name, flags in (("a", ["--jobs 1", "-O1"]), ("b", ["--jobs 1", "-O2"])):
            directory = root / name
            directory.mkdir(parents=True)
            common = {"runnerImage": "ubuntu22", "sdkVersion": "1.2.0",
                      "stdxDigest": "d", "toolchainTarget": "x86_64"}
            (directory / "stages.json").write_text(json.dumps({"stages": [
                {"environment": {**common, "compileOptions": ["--jobs 1", "-O1"]}},
                {"environment": {**common, "compileOptions": flags}},
            ]}), encoding="utf-8")
        conditions = paired.job_conditions(root)
        self.assertEqual(len(set(conditions.values())), 2, conditions)

    def test_failed_only_environments_stay_requirements(self) -> None:
        """An environment seen only in failed samples must still be listed."""
        def sample(env, state, conclusion):
            return {"run": 1, "attempt": 1, "revision": "a" * 40, "event": "push",
                    "job": "linux-x64 / Cangjie", "shape": "linux-x64",
                    "conclusion": conclusion, "state": state, "jobMinutes": 10.0,
                    "hasEvidence": True, "condition": env,
                    "runWallMinutes": 25.0, "runRunnerMinutes": 50.0}
        samples = [sample("env-A", "hit", "success"),
                   sample("env-B", "miss", "failure")]
        out = self.root / "failed-env.md"
        paired.report(samples, "ci.yml", out)
        text = out.read_text(encoding="utf-8")
        self.assertIn("env-B", text)
        self.assertIn("env-B`: 0 collected", text)

    def test_the_run_table_carries_the_environment_and_revision(self) -> None:
        """Attribution must be auditable from the report itself."""
        def sample(env, revision):
            return {"run": 1, "attempt": 1, "revision": revision, "event": "push",
                    "job": "linux-x64 / Cangjie", "shape": "linux-x64",
                    "conclusion": "success", "state": "hit", "jobMinutes": 10.0,
                    "hasEvidence": True, "condition": env,
                    "runWallMinutes": 25.0, "runRunnerMinutes": 50.0}
        samples = [sample("env-X", "a" * 8), sample("env-Y", "b" * 8)]
        out = self.root / "attribution.md"
        paired.report(samples, "ci.yml", out)
        text = out.read_text(encoding="utf-8")
        self.assertIn("| environment |", text)
        # The environment must appear on the ROW, next to its revision, so a cell that
        # pools several revisions can still be attributed.
        rows = [line for line in text.splitlines()
                if line.startswith("| 1 |") and "linux-x64" in line]
        self.assertEqual(len(rows), 2, rows)
        self.assertTrue(any("env-X" in row and "a" * 8 in row for row in rows), rows)
        self.assertTrue(any("env-Y" in row and "b" * 8 in row for row in rows), rows)

    def test_a_browser_identity_difference_splits_cells(self) -> None:
        """If a producer records browser/font identity, it must split cells."""
        root = self.root / "browser"
        for name, version in (("a", "chromium-1"), ("b", "chromium-2")):
            directory = root / name
            directory.mkdir(parents=True)
            (directory / "stages.json").write_text(json.dumps({"stages": [{
                "environment": {"runnerImage": "ubuntu22", "sdkVersion": "1.2.0",
                                "stdxDigest": "d", "toolchainTarget": "x86_64",
                                "compileOptions": ["--jobs 1", "-O1"],
                                "browserIdentity": version}}]}), encoding="utf-8")
        conditions = paired.job_conditions(root)
        self.assertEqual(len(set(conditions.values())), 2, conditions)

    def test_the_toolchain_fingerprint_splits_cells(self) -> None:
        """Same sdkVersion but a different installation must not share a cell."""
        root = self.root / "fingerprint"
        for name, fingerprint in (("a", "fp-1"), ("b", "fp-2")):
            directory = root / name
            directory.mkdir(parents=True)
            (directory / "stages.json").write_text(json.dumps({"stages": [{
                "environment": {"runnerImage": "ubuntu22", "sdkVersion": "1.2.0",
                                "stdxDigest": "d", "toolchainTarget": "x86_64",
                                "toolchainFingerprint": fingerprint,
                                "compileOptions": ["--jobs 1", "-O1"]}}]}),
                encoding="utf-8")
        conditions = paired.job_conditions(root)
        self.assertEqual(len(set(conditions.values())), 2, conditions)

    def test_a_later_stage_with_a_different_browser_is_not_pooled(self) -> None:
        """A browser identity recorded only on a later stage must still split."""
        root = self.root / "stage-browser"
        for name, browser in (("a", "chromium-1"), ("b", "chromium-2")):
            directory = root / name
            directory.mkdir(parents=True)
            common = {"runnerImage": "ubuntu22", "sdkVersion": "1.2.0",
                      "stdxDigest": "d", "toolchainTarget": "x86_64",
                      "compileOptions": ["--jobs 1", "-O1"]}
            (directory / "stages.json").write_text(json.dumps({"stages": [
                {"environment": {**common, "browserIdentity": "chromium-1"}},
                {"environment": {**common, "browserIdentity": browser}},
            ]}), encoding="utf-8")
        conditions = paired.job_conditions(root)
        self.assertEqual(len(set(conditions.values())), 2, conditions)

    def test_every_run_row_keeps_the_table_column_count(self) -> None:
        """A pipe-delimited environment must not break the Markdown row."""
        def sample(env):
            return {"run": 1, "attempt": 1, "revision": "a" * 40, "event": "push",
                    "job": "linux-x64 / Cangjie", "shape": "linux-x64",
                    "conclusion": "success", "state": "hit", "jobMinutes": 10.0,
                    "hasEvidence": True, "condition": env,
                    "runWallMinutes": 25.0, "runRunnerMinutes": 50.0}
        samples = [sample("ubuntu|1.2.0|d|x86_64|--jobs 1,-O1")]
        out = self.root / "escaping.md"
        paired.report(samples, "ci.yml", out)
        import re
        lines = out.read_text(encoding="utf-8").splitlines()
        # GFM treats `\|` inside a cell as a literal pipe, so count only unescaped
        # separators -- which is exactly the property that keeps the columns aligned.
        unescaped = re.compile(r"(?<!\\)\|")
        header = next(line for line in lines if line.startswith("| run | attempt"))
        expected = len(unescaped.split(header)) - 2
        row = next(line for line in lines
                   if line.startswith("| 1 |") and "linux-x64" in line)
        self.assertEqual(len(unescaped.split(row)) - 2, expected, row)
        self.assertIn("\\|", row)

    def test_stage_boundaries_are_preserved_in_the_signature(self) -> None:
        """Two artifacts differing in the same fields in a different ORDER must differ.

        A per-field suffix collides here; encoding each stage's full identity tuple
        does not.
        """
        root = self.root / "stage-order"
        base_env = {"runnerImage": "ubuntu22", "sdkVersion": "1.2.0", "stdxDigest": "d",
                    "toolchainTarget": "x86_64", "compileOptions": ["--jobs 1", "-O1"]}
        first = {"environment": dict(base_env)}
        profiles = {
            # one stage changes BOTH fields...
            "a": [first, {"environment": {**base_env, "runnerImage": "ubuntu23",
                                          "sdkVersion": "1.3.0"}}],
            # ...two stages change them separately
            "b": [first, {"environment": {**base_env, "runnerImage": "ubuntu23"}},
                  {"environment": {**base_env, "sdkVersion": "1.3.0"}}],
        }
        for name, stages in profiles.items():
            directory = root / name
            directory.mkdir(parents=True)
            (directory / "stages.json").write_text(
                json.dumps({"stages": stages}), encoding="utf-8")
        conditions = paired.job_conditions(root)
        self.assertEqual(len(set(conditions.values())), 2, conditions)

    def test_colliding_short_prefixes_stay_distinguishable(self) -> None:
        """Two commits sharing an 8-hex prefix must not collapse in the provenance."""
        prefix = "a" * 8
        def sample(suffix):
            return {"run": 1, "attempt": 1, "revision": prefix, "revisionFull": prefix + suffix,
                    "event": "push", "job": "linux-x64 / Cangjie", "shape": "linux-x64",
                    "conclusion": "success", "state": "hit", "jobMinutes": 10.0,
                    "hasEvidence": True, "condition": "ubuntu|1.2.0|d|x86_64|--jobs 1,-O1",
                    "runWallMinutes": 25.0, "runRunnerMinutes": 50.0}
        samples = [sample("1" * 32), sample("2" * 32)]
        out = self.root / "collide.md"
        paired.report(samples, "ci.yml", out)
        text = out.read_text(encoding="utf-8")
        self.assertIn("revisions=", text)
        self.assertIn(prefix + "1" * 32, text.replace("\\", ""))
        self.assertIn(prefix + "2" * 32, text.replace("\\", ""))

    def test_identical_later_stages_do_not_split_a_cell(self) -> None:
        """A multi-stage artifact with an IDENTICAL later stage must keep the plain key.

        The first stage and later stages must serialize through the same code path; if
        they do not, every later stage looks divergent and two runs under the same
        environment (one with more recorded stages) land in different cells.
        """
        root = self.root / "same-stages"
        common = {"runnerImage": "ubuntu22", "sdkVersion": "1.2.0", "stdxDigest": "d",
                  "toolchainTarget": "x86_64", "compileOptions": ["--jobs 1", "-O1"]}
        for name, count in (("one", 1), ("two", 2)):
            directory = root / name
            directory.mkdir(parents=True)
            (directory / "stages.json").write_text(json.dumps(
                {"stages": [{"environment": dict(common)} for _ in range(count)]}),
                encoding="utf-8")
        conditions = paired.job_conditions(root)
        self.assertEqual(len(set(conditions.values())), 1, conditions)

    def test_the_provenance_command_is_copyable(self) -> None:
        """A workflow name with spaces must arrive as one argument."""
        import shlex
        text = "Build Linux candidate"
        rendered = " ".join(shlex.quote(part) for part in
                            ("python3", "script.py", "--workflow", text))
        self.assertEqual(shlex.split(rendered),
                         ["python3", "script.py", "--workflow", text])

    def test_a_limit_above_one_page_is_refused(self) -> None:
        calls = []
        original = paired._run_gh
        paired._run_gh = lambda args: calls.append(args) or json.dumps(
            {"workflows": [{"id": 1, "name": "CI", "path": ".github/workflows/ci.yml"}]})
        try:
            with self.assertRaises(SystemExit):
                paired.workflow_runs("o/r", "CI", 101, None)
        finally:
            paired._run_gh = original

    def test_each_timed_workflow_maps_its_own_artifact(self) -> None:
        """`ci.yml`, `pages.yml` and `daily.yml` name their timing artifacts differently."""
        self.assertEqual(paired.job_artifact_stem("linux-x64 / browser & smoke", "ci.yml"),
                         "ci-linux-x64")
        self.assertEqual(paired.job_artifact_stem("linux-x64 / native tests", "ci.yml"),
                         "ci-linux-native")
        self.assertEqual(paired.job_artifact_stem("linux-x64 / Python tools", "ci.yml"),
                         "ci-linux-python")
        self.assertEqual(paired.job_artifact_stem("linux-x64 / CLI & provider", "ci.yml"),
                         "ci-linux-cli")
        self.assertEqual(paired.job_artifact_stem("macOS candidate / Cangjie STS + stdx", "ci.yml"),
                         "ci-macos-candidate")
        self.assertEqual(paired.job_artifact_stem("macos-arm64 / native tests", "ci.yml"),
                         "ci-macos-native")
        self.assertEqual(paired.job_artifact_stem("macos-arm64 / Python tools", "ci.yml"),
                         "ci-macos-python")
        self.assertEqual(paired.job_artifact_stem("macos-arm64 / CLI & provider", "ci.yml"),
                         "ci-macos-cli")
        self.assertEqual(paired.job_artifact_stem("Windows candidate / Cangjie STS + stdx", "ci.yml"),
                         "ci-windows-candidate")
        self.assertEqual(paired.job_artifact_stem("windows-x64 / native tests", "ci.yml"),
                         "ci-windows-native")
        self.assertEqual(paired.job_artifact_stem("windows-x64 / Python tools", "ci.yml"),
                         "ci-windows-python")
        self.assertEqual(paired.job_artifact_stem("windows-x64 / CLI & provider", "ci.yml"),
                         "ci-windows-cli")
        self.assertEqual(paired.job_artifact_stem("macos-arm64 / Cangjie STS + stdx", "ci.yml"),
                         "ci-macos-arm64")
        self.assertEqual(paired.job_artifact_stem("windows-x64 / Cangjie STS + stdx", "ci.yml"),
                         "ci-windows-x64")
        self.assertEqual(paired.job_artifact_stem("Assemble final site", "pages.yml"),
                         "pages-assemble")
        # A shard records the browser it rendered with, so it is its own sample -- and
        # the two shards must NOT collapse onto one stem, or shard 0 would report the
        # condition recorded by shard 1.
        self.assertEqual(paired.job_artifact_stem("Browser shard 0", "pages.yml"),
                         "pages-browser-shard-0")
        self.assertEqual(paired.job_artifact_stem("Browser shard 1", "pages.yml"),
                         "pages-browser-shard-1")
        self.assertEqual(paired.job_artifact_stem("linux-x64 / Cangjie 1.2.0 STS", "daily.yml"),
                         "daily")
        self.assertEqual(paired.job_artifact_stem("CI required", "ci.yml"), None)

    def test_every_declared_stem_is_the_artifact_its_workflow_uploads(self) -> None:
        """The stem map and the workflow text must agree, not each be self-consistent.

        `job_artifact_stem` only says which directory a job's evidence lands in; the
        name is written in the workflow, and a matrix placeholder means one template
        declares several stems. Testing the map against itself cannot catch a rename,
        and the consequence is silent: the artifact still matches the `ci-timing-`
        prefix, the stem stops resolving, and every affected cell reports `unknown`
        while the whole suite stays green.
        """
        uploaded = timing_artifact_stems()
        # A job may run a reusable workflow, and that workflow owns the artifact name
        # (`candidate-linux` calls `build-linux-candidate.yml`). A stem therefore
        # satisfies the contract if the calling workflow or any workflow it calls
        # uploads it.
        for workflow, stems in paired.JOB_ARTIFACT_STEMS.items():
            owners = _called_workflows(workflow) | {workflow}
            names = set().union(*(uploaded.get(owner, set()) for owner in owners))
            for _token, stem in stems:
                with self.subTest(workflow=workflow, stem=stem):
                    self.assertIn(stem, names)

    def test_an_unsupported_workflow_is_refused_not_reported_as_unknown(self) -> None:
        """A silent empty mapping would look like a legitimate "no samples" result."""
        with self.assertRaises(SystemExit):
            paired.stems_for("no-such-workflow.yml")

    def test_stems_accept_the_forms_the_cli_hands_over(self) -> None:
        """`stems_for` takes a resolved file name; a path or a bare name still works."""
        self.assertEqual(paired.stems_for("ci.yml"), paired.stems_for(".github/workflows/ci.yml"))
        self.assertIsInstance(paired.stems_for("ci.yml"), tuple)

    def test_a_partial_download_is_reported_per_artifact(self) -> None:
        """One artifact failing must be named, not hidden by the others succeeding."""
        def fake_run(args, **kwargs):
            import subprocess as sp
            if "artifacts/2/zip" in args[-1]:
                return sp.CompletedProcess(args, 1, b"", b"500")
            import io, zipfile
            buffer = io.BytesIO()
            with zipfile.ZipFile(buffer, "w") as archive:
                archive.writestr("stages.json", "{}")
            return sp.CompletedProcess(args, 0, buffer.getvalue(), b"")

        artifacts = [{"id": 1, "name": "ci-timing-a-1-1"}, {"id": 2, "name": "ci-timing-b-1-1"}]
        original_gh, original_artifacts, original_run = (
            paired._run_gh, paired.matching_artifacts, subprocess.run)
        paired._run_gh = lambda args: json.dumps({"artifacts": artifacts})
        paired.matching_artifacts = lambda *a, **k: artifacts
        subprocess.run = fake_run
        try:
            failed = paired.download_evidence("o/r", 1, 1, self.root / "dl")
        finally:
            paired._run_gh, paired.matching_artifacts = original_gh, original_artifacts
            subprocess.run = original_run
        self.assertEqual(failed, ["ci-timing-b-1-1"])

    def test_a_truncated_cached_stage_record_is_not_trusted(self) -> None:
        """A half-written stages.json must be re-fetched, not parsed."""
        directory = self.root / "cached"
        directory.mkdir(parents=True)
        record = directory / "stages.json"
        record.write_text('{"stages": [{"stageId": "nat', encoding="utf-8")
        self.assertFalse(paired._readable_stage_record(record))
        record.write_text('{"stages": []}', encoding="utf-8")
        self.assertTrue(paired._readable_stage_record(record))
        record.write_text("", encoding="utf-8")
        self.assertFalse(paired._readable_stage_record(record))


class SuiteLayoutGuardTest(unittest.TestCase):
    """Issues #241 and #242: what the collector runs and what it merely counts.

    Both defects were invisible because CI collects with `-m unittest` while a
    developer runs a file directly, and because a module with no assertions still
    counts as one more passing module.
    """

    def setUp(self) -> None:
        # Subtests reorder equal-size fixtures within one timestamp second.
        self.enterContext(mock.patch.dict(os.environ, PYTHONDONTWRITEBYTECODE="1"))
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name)
        (self.root / "scripts").mkdir()
        (self.root / "tests/showcase_contract").mkdir(parents=True)
        (self.root / "scripts/check.sh").write_text("#!/bin/sh\n", encoding="utf-8")
        (self.root / "scripts/check_cli.sh").write_text("#!/bin/sh\n", encoding="utf-8")

    def write(self, name: str, text: str) -> Path:
        path = self.root / name
        path.write_text(textwrap.dedent(text), encoding="utf-8")
        return path

    def suite_guard(self, *arguments: str, root: Path | None = None) -> subprocess.CompletedProcess[str]:
        root = self.root if root is None else root
        return subprocess.run([sys.executable, suite.__file__, "--repo", str(root), *arguments],
                              cwd=root, capture_output=True, text=True, timeout=20)

    def registered_modules(self, root: Path | None = None) -> list[str]:
        result = self.suite_guard("--print-modules", root=root)
        self.assertEqual(result.returncode, 0, result.stderr)
        return result.stdout.split()

    def test_a_main_block_before_more_definitions_fails(self) -> None:
        """The defect itself: everything after `unittest.main()` never runs directly."""
        source = """\
            import sys
            import unittest

            class First(unittest.TestCase):
                def test_a(self):
                    pass

            if {guard}:
                unittest.main()

            class Second(unittest.TestCase):
                def test_b(self):
                    pass
            """
        for guard in (
            '__name__ == "__main__"',
            '"__main__" == __name__',
            '__name__ in ("__main__",)',
            '__name__ == "__main__" and sys.version_info >= (3, 12)',
            'sys.version_info >= (3, 12) and ("__main__" == __name__)',
            '(__name__ == "__main__" and sys.platform == "win32") or '
            '("__main__" == __name__ and sys.platform != "win32")',
        ):
            with self.subTest(guard=guard):
                self.write("scripts/test_mid.py", source.format(guard=guard))
                problems = suite.audit(self.root)
                self.assertEqual(len(problems), 1, problems)
                self.assertIn("Second", problems[0])

    def test_an_inverted_guard_still_cannot_run_before_later_tests(self) -> None:
        source = """\
            import unittest

            class First(unittest.TestCase):
                def test_first(self): pass

            if {guard}:
                pass
            else:
                unittest.main()
            """
        later = "class Later(unittest.TestCase):\n    def test_later(self): pass"
        for guard in ('__name__ != "__main__"', '"__main__" != __name__',
                      '__name__ not in ("__main__",)', 'not (__name__ == "__main__")'):
            with self.subTest(guard=guard):
                path = "scripts/test_inverted.py"
                good = textwrap.dedent(source).format(guard=guard)
                self.write(path, good)
                self.assertEqual(suite.audit(self.root), [])
                self.write(path, good + later)
                problems = suite.audit(self.root)
                self.assertEqual(len(problems), 1, problems)
                self.assertIn("Later; direct execution can omit", problems[0])

    def test_indirect_or_alternate_main_guard_cannot_collect_before_later_tests(self) -> None:
        source = textwrap.dedent("""\
            import unittest

            class First(unittest.TestCase):
                def test_first(self): pass

            running_directly = __name__ == "__main__"
            """)
        for guard in ("running_directly", '__name__ in ("__main__", "__mp_main__")'):
            with self.subTest(guard=guard):
                runner = f'if {guard}:\n    unittest.main()\n'
                later = 'class Later(unittest.TestCase):\n    def test_later(self): pass\n'
                self.write("scripts/test_indirect.py", source + runner + later)
                problems = suite.audit(self.root)
                self.assertEqual(len(problems), 1, problems)
                self.assertIn("Later; direct execution can omit", problems[0])
                self.write("scripts/test_indirect.py", source + later + runner)
                self.assertEqual(suite.audit(self.root), [])

    def test_direct_scan_distinguishes_runner_calls_from_setup(self) -> None:
        from concurrent.futures import ThreadPoolExecutor

        self.write("scripts/suite_support.py", """\
            import unittest as harness

            def run_suite(action=harness.main):
                action()

            def run_if_standalone():
                if __name__ == "__main__":
                    harness.main()
            """)
        before = textwrap.dedent("""\
            import sys
            import unittest
            import unittest as ut
            from unittest import main as run_tests
            RUN_DIRECT = False

            class First(unittest.TestCase):
                def test_first(self): self.assertIn(__name__, ("__main__", "test_direct_runner"))
            """)
        later = ('class Later(unittest.TestCase):\n'
                 '    def test_later(self): self.assertIn(__name__, ("__main__", "test_direct_runner"))\n')
        setup = ('if __name__ == "__main__":\n    unittest.installHandler()\n'
                 '    deferred = lambda: unittest.main()\n    if False:\n        unittest.main()\n'
                 '    RUN_DIRECT and unittest.main()\n')
        runner = 'if __name__ == "__main__":\n    unittest.main()\n'
        for label, middle, end, expected in (
            ("assigned", 'if __name__ == "__main__" or RUN_DIRECT:\n    runner = unittest.main()\n', "", 1),
            ("named_callable", 'if __name__ == "__main__":\n    (run := unittest.main)()\n', "", 1),
            ("named_callable_setup", 'if __name__ == "__main__":\n'
             '    (run := unittest.installHandler)()\n', runner, 2),
            ("named_callable_then_call", 'if __name__ == "__main__":\n'
             '    (run := unittest.main)\n    run()\n', "", 1),
            ("assigned_module_guard_else", 'IS_MAIN = __name__ == "__main__"\n'
             'if IS_MAIN:\n    ut.main()\nelse:\n', "", 1),
            ("assigned_inverted_module_guard_else", 'IS_MAIN = __name__ != "__main__"\n'
             'DIRECT: bool = not IS_MAIN\nif DIRECT:\n    ut.main()\nelse:\n', "", 1),
            ("assigned_guard_short_circuits", 'IS_MAIN = (__name__ == "__main__") and RUN_DIRECT\n'
             'if IS_MAIN:\n    ut.main()\n', runner, 2),
            ("module_alias", 'if __name__ == "__main__":\n    raise SystemExit(ut.main())\n', "", 1),
            ("branch_import", 'if __name__ == "__main__":\n'
             '    import unittest as branch_unittest\n    branch_unittest.main()\n', "", 1),
            ("branch_reimport", 'if __name__ == "__main__":\n'
             '    import unittest as ut\n    ut.main()\n', "", 1),
            ("unaliased_submodule_import", 'import unittest.mock\n' + runner, "", 1),
            ("submodule_then_late_entry", 'import unittest.mock\n', runner, 2),
            ("aliased_submodule_does_not_bind_package", 'import unittest.mock as ut\n'
             'if __name__ == "__main__":\n    hasattr(ut, "main") and ut.main()\n', runner, 2),
            ("named_alias", 'if __name__ == "__main__":\n    runner = run_tests(exit=False)\n', "", 1),
            ("partial_runner", 'import functools\nlaunch = functools.partial(unittest.main, verbosity=2)\n'
             'if __name__ == "__main__":\n    launch()\n', "", 1),
            ("partial_runner_alias", 'if __name__ == "__main__":\n'
             '    from functools import partial as bind\n    bind(*[ut.TestProgram], verbosity=2)()\n', "", 1),
            ("partial_late_runner", 'import functools as helpers\n'
             'launch = helpers.partial(run_tests, verbosity=2)\n',
             'if __name__ == "__main__":\n    launch()\n', 2),
            ("partial_harmless", 'from functools import partial\n'
             'setup = partial(unittest.installHandler)\nif __name__ == "__main__":\n    setup()\n',
             runner, 2),
            ("partial_wrapper_early_runner", 'import functools\n'
             'def launch(verbosity=1):\n    ut.main(verbosity=verbosity)\n'
             'if __name__ == "__main__":\n    functools.partial(launch, verbosity=2)()\n', "", 1),
            ("partial_wrapper_captures_positionals", 'from functools import partial\n'
             'def launch(action):\n    action()\naction = ut.main\nbound = partial(launch, action)\n'
             'action = unittest.installHandler\nif __name__ == "__main__":\n    bound()\n', "", 1),
            ("partial_wrapper_overrides_keyword", 'from functools import partial\n'
             'def launch(*, action):\n    action()\nbound = partial(launch, action=ut.main)\n'
             'if __name__ == "__main__":\n    bound(action=unittest.installHandler)\n', runner, 2),
            ("partial_shadowed", 'import functools\nfunctools = unittest\n'
             'if __name__ == "__main__":\n    hasattr(functools, "partial") and functools.partial(ut.main)()\n',
             runner, 2),
            ("tuple_runner", 'if __name__ == "__main__":\n'
             '    launch, = (unittest.main,)\n    launch()\n', "", 1),
            ("nested_unpack_runner", 'if __name__ == "__main__":\n'
             '    [_, (*ignored, launch)] = [None, (0, ut.main)]\n    launch()\n', "", 1),
            ("unpack_swap_runner", 'launch = unittest.installHandler\nprevious = ut.main\n'
             'if __name__ == "__main__":\n    previous, launch = launch, previous\n    launch()\n', "", 1),
            ("tuple_setup", 'if __name__ == "__main__":\n'
             '    setup, launch = [unittest.installHandler, ut.main]\n    setup()\n', runner, 2),
            ("runner_dispatch_table", 'runners = {"test": ut.main}\n'
             'if __name__ == "__main__":\n    runners["test"]()\n', "", 1),
            ("dispatch_selects_setup", 'runners = {"test": ut.main, "setup": unittest.installHandler}\n'
             'if __name__ == "__main__":\n    runners["setup"]()\n', runner, 2),
            ("dispatch_updates_through_alias", 'runners = {"test": ut.main}\nalias = runners\n'
             'if __name__ == "__main__":\n    alias["test"] = unittest.installHandler\n    runners["test"]()\n',
             runner, 2),
            ("dispatch_saves_callable_before_update", 'runners = {"test": ut.main}\n'
             'if __name__ == "__main__":\n    launch = runners["test"]\n'
             '    runners["test"] = unittest.installHandler\n    launch()\n', "", 1),
            ("empty_dispatch_after_delete", 'runners = {"test": ut.main}\n'
             'if __name__ == "__main__":\n    del runners["test"]\n    runners and ut.main()\n', runner, 2),
            ("unpack_swap_setup", 'setup = ut.main\nprevious = unittest.installHandler\n'
             'if __name__ == "__main__":\n    previous, setup = setup, previous\n    setup()\n', runner, 2),
            ("empty_iteration_setup", 'if __name__ == "__main__":\n'
             '    for _ in ():\n        ut.main()\n', runner, 2),
            ("empty_iteration_else_runner", 'if __name__ == "__main__":\n'
             '    for _ in []:\n        pass\n    else:\n        ut.main()\n', "", 1),
            ("nonempty_iteration_runner", 'if __name__ == "__main__":\n'
             '    for _ in [None]:\n        ut.main()\n', "", 1),
            ("iteration_binds_runner", 'if __name__ == "__main__":\n'
             '    for launch in (ut.main,):\n        launch()\n', "", 1),
            ("iteration_binds_runner_after_setup", 'if __name__ == "__main__":\n'
             '    for launch in [unittest.installHandler, ut.main]:\n        launch()\n', "", 1),
            ("iteration_binds_harmless_setup", 'if __name__ == "__main__":\n'
             '    for setup in (unittest.installHandler,):\n        setup()\n', runner, 2),
            ("lambda_runner", 'launch = lambda: unittest.main()\n'
             'if __name__ == "__main__":\n    launch()\n', "", 1),
            ("lambda_argument_runner", 'if __name__ == "__main__":\n'
             '    (lambda action: action())(ut.main)\n', "", 1),
            ("lambda_callback_runner", 'def launch(action):\n    action()\n'
             'if __name__ == "__main__":\n    launch(lambda: ut.main())\n', "", 1),
            ("lambda_deferred", 'if __name__ == "__main__":\n'
             '    deferred = lambda: ut.main()\n', runner, 2),
            ("lambda_argument_override", 'launch = lambda action=ut.main: action()\n'
             'if __name__ == "__main__":\n    launch(action=unittest.installHandler)\n', runner, 2),
            ("lambda_reads_alias_on_call", 'action = ut.main\nlaunch = lambda: action()\n'
             'action = unittest.installHandler\nif __name__ == "__main__":\n    launch()\n', runner, 2),
            ("local_import_runs_suite", 'if __name__ == "__main__":\n'
             '    from suite_support import run_suite\n    run_suite()\n', "", 1),
            ("local_module_runs_suite", 'import suite_support as support\n'
             'if __name__ == "__main__":\n    support.run_suite()\n', "", 1),
            ("local_import_uses_own_module_name", 'from suite_support import run_if_standalone\n'
             'if __name__ == "__main__":\n    run_if_standalone()\n', runner, 2),
            ("local_import_passes_harmless_callback", 'from suite_support import run_suite\n'
             'if __name__ == "__main__":\n    run_suite(unittest.installHandler)\n', runner, 2),
            ("defining_module_runner", 'from unittest.main import main as launch\n'
             'if __name__ == "__main__":\n    launch()\n', "", 1),
            ("defining_module_qualified_import", 'import unittest.main as launch\n'
             'if __name__ == "__main__":\n    launch()\n', "", 1),
            ("defining_module_wildcard", 'from unittest.main import *\n'
             'if __name__ == "__main__":\n    TestProgram()\n', "", 1),
            ("defining_module_harmless_import", 'from unittest.main import installHandler as launch\n'
             'if __name__ == "__main__":\n    launch()\n', runner, 2),
            ("wildcard_runner", 'from unittest import *\nif __name__ == "__main__":\n    main()\n', "", 1),
            ("wildcard_branch_alias", 'if __name__ == "__main__":\n'
             '    from unittest import *\n    launch = main\n    launch()\n', "", 1),
            ("test_program_alias", 'from unittest import TestProgram as launch\n'
             'if __name__ == "__main__":\n    launch()\n', "", 1),
            ("wildcard_overwrites_previous_runner", 'installHandler = ut.main\nfrom unittest import *\n'
             'if __name__ == "__main__":\n    installHandler()\n', runner, 2),
            ("wildcard_runner_shadowed_by_setup", 'from unittest import *\n'
             'def main():\n    installHandler()\nif __name__ == "__main__":\n    main()\n', runner, 2),
            ("assigned_alias", 'first_alias = ut.main\n'
             'if __name__ == "__main__":\n    last_alias = first_alias\n    last_alias()\n', "", 1),
            ("rebound_runner", 'candidate = unittest.installHandler\n'
             'if __name__ == "__main__":\n    candidate = unittest.main\n    candidate()\n', "", 1),
            ("later_rebinding", 'candidate = ut.main\n'
             'if __name__ == "__main__":\n    candidate()\n'
             'candidate = unittest.installHandler\n', "", 1),
            ("exclusive_runner", 'candidate = ut.main\n'
             'if __name__ != "__main__":\n    candidate = unittest.installHandler\n'
             'else:\n    candidate()\n', "", 1),
            ("exclusive_setup", 'candidate = unittest.installHandler\n'
             'if __name__ != "__main__":\n    candidate = ut.main\n'
             'else:\n    candidate()\n', runner, 2),
            ("exclusive_platform_setup", 'if __name__ == "__main__":\n'
             '    if sys.platform == "win32":\n        candidate = ut.main\n'
             '    else:\n        candidate = unittest.installHandler\n        candidate()\n', runner, 2),
            ("merged_runner", 'if __name__ == "__main__":\n'
             '    if sys.platform:\n        candidate = ut.main\n'
             '    else:\n        candidate = unittest.installHandler\n    candidate()\n', "", 1),
            ("shadowed_alias", 'candidate = ut.main\n'
             'candidate = unittest.installHandler\n'
             'if __name__ == "__main__":\n    candidate()\n', runner, 2),
            ("disabled_runner", 'if __name__ == "__main__" and RUN_DIRECT:\n    unittest.main()\n', runner, 2),
            ("mixed_guard_else", 'if __name__ == "__main__" and RUN_DIRECT:\n    pass\n'
             'else:\n    if __name__ == "__main__":\n        run_tests()\n', "", 1),
            ("repeated_false", 'RUN_DIRECT = False\n'
             'if __name__ == "__main__":\n    RUN_DIRECT and ut.main()\n', runner, 2),
            ("unreachable_ifexp", 'if __name__ == "__main__":\n'
             '    ut.main() if False else unittest.installHandler()\n', runner, 2),
            ("ifexp_short_circuit", 'if __name__ == "__main__":\n'
             '    (True if False else RUN_DIRECT) and ut.main()\n', runner, 2),
            ("reachable_ifexp", 'if __name__ == "__main__":\n'
             '    unittest.installHandler() if False else ut.main()\n', "", 1),
            ("conditional_alias_collects", 'launch = ut.main if __name__ == "__main__" else None\n'
             'if __name__ == "__main__":\n    launch()\n', "", 1),
            ("conditional_alias_else_collects", 'launch = None if RUN_DIRECT else ut.main\n'
             'if __name__ == "__main__":\n    launch()\n', "", 1),
            ("conditional_alias_selects_setup", 'launch = ut.main if RUN_DIRECT else unittest.installHandler\n'
             'if __name__ == "__main__":\n    launch()\n', runner, 2),
            ("unreachable_while", 'if __name__ == "__main__":\n'
             '    while False:\n        ut.main()\n', runner, 2),
            ("reachable_while_else", 'if __name__ == "__main__":\n'
             '    while False:\n        unittest.installHandler()\n'
             '    else:\n        ut.main()\n', "", 1),
            ("class_body", 'class Bootstrap:\n'
             '    if __name__ == "__main__":\n        unittest.main()\n', "", 1),
            ("class_body_alias", 'class Bootstrap:\n    if __name__ == "__main__":\n'
             '        from unittest import main as collect\n        launch = collect\n        launch()\n', "", 1),
            ("class_body_shadow", 'class Bootstrap:\n    ut = unittest.installHandler\n'
             '    if __name__ == "__main__":\n        ut()\n', runner, 2),
            ("class_body_short_circuit", 'class Bootstrap:\n    if __name__ == "__main__":\n'
             '        RUN_DIRECT and ut.main()\n        setup = unittest.installHandler()\n'
             '        def deferred(self): ut.main()\n', runner, 2),
            ("nested_class_scope", 'class Bootstrap:\n    ut = unittest.installHandler\n'
             '    class Nested:\n        if __name__ == "__main__":\n            ut.main()\n', "", 1),
            ("entry_wrapper", 'def main():\n    unittest.main()\n'
             'if __name__ == "__main__":\n    main()\n', "", 1),
            ("entry_optional", 'def main(argv=None):\n    unittest.main(argv=argv)\n'
             'if __name__ == "__main__":\n    main()\n', "", 1),
            ("entry_keyword_default", 'launch = ut.main\ndef main(*, run=launch):\n    return run()\n'
             'launch = unittest.installHandler\nif __name__ == "__main__":\n    main()\n', "", 1),
            ("entry_positional_runner", 'def main(run, /):\n    return run()\n'
             'if __name__ == "__main__":\n    main(ut.main)\n', "", 1),
            ("entry_variadic", 'def main(*args, **kwargs):\n    if not args and not kwargs:\n        ut.main()\n'
             'if __name__ == "__main__":\n    main()\n', "", 1),
            ("entry_eager_default", 'if __name__ == "__main__":\n'
             '    def main(result=ut.main()):\n        pass\n', "", 1),
            ("setup_optional", 'def setup(argv=None):\n    if argv is not None:\n        ut.main()\n'
             '    unittest.installHandler()\nif __name__ == "__main__":\n    setup()\n', runner, 2),
            ("setup_keyword_override", 'def setup(*, run=ut.main):\n    return run()\n'
             'if __name__ == "__main__":\n    setup(run=unittest.installHandler)\n', runner, 2),
            ("entry_literal_skips", 'def main(mode):\n    if mode == "manual":\n        ut.main()\n'
             'if __name__ == "__main__":\n    main("direct")\n', runner, 2),
            ("entry_literal_collects", 'def main(mode):\n    if mode == "manual":\n        ut.main()\n'
             'if __name__ == "__main__":\n    main("manual")\n', "", 1),
            ("entry_literal_membership_skips", 'def main(mode):\n    if mode in ("a", "b"):\n        ut.main()\n'
             'if __name__ == "__main__":\n    main("direct")\n', runner, 2),
            ("entry_literal_membership_collects", 'def main(mode):\n    if mode in ("a", "b"):\n        ut.main()\n'
             'if __name__ == "__main__":\n    main("b")\n', "", 1),
            ("entry_alias", 'def collect():\n    return ut.main()\n'
             'def main():\n    collect()\nentry = main\n'
             'if __name__ == "__main__":\n    entry()\n', "", 1),
            ("entry_local_helper", 'def main():\n    def run():\n        unittest.main()\n    run()\n'
             'if __name__ == "__main__":\n    main()\n', "", 1),
            ("entry_local_closure_skips", 'def main():\n    enabled = True\n    def run():\n'
             '        if enabled:\n            unittest.main()\n    enabled = False\n    run()\n'
             'if __name__ == "__main__":\n    main()\n', runner, 2),
            ("entry_local_default", 'def main():\n    launch = ut.main\n    def run(action=launch):\n'
             '        action()\n    launch = unittest.installHandler\n    run()\n'
             'if __name__ == "__main__":\n    main()\n', "", 1),
            ("entry_sibling_closure", 'def main(launch):\n    def collect():\n        launch()\n'
             '    def forward(launch):\n        collect()\n    forward(unittest.installHandler)\n'
             'if __name__ == "__main__":\n    main(ut.main)\n', "", 1),
            ("entry_empty_star", 'def main():\n    ut.main()\n'
             'if __name__ == "__main__":\n    main(*())\n', "", 1),
            ("entry_empty_double_star", 'def main():\n    ut.main()\n'
             'if __name__ == "__main__":\n    main(**{})\n', "", 1),
            ("entry_list_star", 'def main(run):\n    run()\n'
             'if __name__ == "__main__":\n    main(*[ut.main])\n', "", 1),
            ("entry_keyword_unpack", 'def main(*, run):\n    run()\n'
             'if __name__ == "__main__":\n    main(**{"run": ut.main})\n', "", 1),
            ("entry_forwarded_args", 'def main(*args):\n    ut.main(argv=[__file__, *args])\n'
             'if __name__ == "__main__":\n    main(*sys.argv[1:])\n', "", 1),
            ("entry_forwarded_kwargs", 'def main(**kwargs):\n    ut.main(**kwargs)\n'
             'if __name__ == "__main__":\n    options = {"argv": [__file__]}\n'
             '    main(**options)\n', "", 1),
            ("setup_forwarded_args", 'def setup(enabled, *args):\n    if enabled:\n        ut.main()\n'
             'if __name__ == "__main__":\n    setup(False, *sys.argv[1:])\n', runner, 2),
            ("setup_forwarded_kwargs", 'def setup(*, enabled, **kwargs):\n    if enabled:\n        ut.main()\n'
             'if __name__ == "__main__":\n    options = {"verbosity": 2}\n'
             '    setup(enabled=False, **options)\n', runner, 2),
            ("setup_forwarded_keyword_override", 'def setup(*, action=ut.main):\n    action()\n'
             'if __name__ == "__main__":\n    options = {"action": unittest.installHandler}\n'
             '    setup(**options)\n', runner, 2),
            ("entry_forwarded_empty_keyword_pack", 'def main(*, action=ut.main):\n    action()\n'
             'if __name__ == "__main__":\n    options = {}\n    main(**options)\n', "", 1),
            ("entry_forwarded_pack_after_mutation", 'def main(*, action=ut.main):\n    action()\n'
             'if __name__ == "__main__":\n    options = {"action": unittest.installHandler}\n'
             '    options.clear()\n    main(**options)\n', "", 1),
            ("entry_star_selects_harmless_branch", 'def main(mode):\n    if mode == "manual":\n        ut.main()\n'
             'if __name__ == "__main__":\n    main(*("direct",))\n', runner, 2),
            ("entry_double_star_shadows_default", 'def main(*, run=ut.main):\n    run()\n'
             'if __name__ == "__main__":\n    main(**{"run": unittest.installHandler})\n', runner, 2),
            ("entry_deferred", 'def main():\n    yield unittest.main()\n'
             'if __name__ == "__main__":\n    main()\n', runner, 2),
            ("entry_shadowed", 'def main():\n    ut.main()\n'
             'main = unittest.installHandler\nif __name__ == "__main__":\n    main()\n', runner, 2),
            ("entry_after_return", 'def main():\n    return\n    ut.main()\n'
             'if __name__ == "__main__":\n    main()\n', runner, 2),
            ("setup", setup, runner, 2),
        ):
            with self.subTest(label=label):
                cases = textwrap.indent(later, "    ") if middle.endswith("else:\n") else later
                path = self.write("scripts/test_direct_runner.py", before + middle + cases + end)
                # The three processes only read this fixture. Join them before
                # the next subtest rewrites it, including on timeout or failure.
                with ThreadPoolExecutor(max_workers=2) as pool:
                    direct = pool.submit(subprocess.run, [sys.executable, path.name], cwd=path.parent,
                                         capture_output=True, text=True, check=True, timeout=20)
                    discovery = pool.submit(subprocess.run, [sys.executable, "-m", "unittest", "discover"],
                                            cwd=path.parent, capture_output=True, text=True, check=True, timeout=20)
                    audit = self.suite_guard()
                self.assertEqual(suite.positive_unittest_counts(direct.result().stderr), [expected])
                self.assertEqual(suite.positive_unittest_counts(discovery.result().stderr), [2])
                if expected == 1:
                    self.assertEqual(audit.returncode, 1, audit.stderr)
                    self.assertIn("Later; direct execution can omit", audit.stderr)
                else:
                    self.assertEqual(audit.returncode, 0, audit.stderr)

    def test_class_body_collection_omits_its_own_unbound_cases(self) -> None:
        path = self.write("scripts/test_unbound_class.py", """\
            import unittest

            class Ready(unittest.TestCase):
                def test_ready(self): pass

            class NotYetBound(unittest.TestCase):
                def test_its_own_case(self): pass

                if __name__ == "__main__":
                    unittest.main()
            """)
        for argv, expected in (([path.name], 1), (["-m", "unittest", "discover"], 2)):
            result = subprocess.run([sys.executable, *argv], cwd=path.parent, capture_output=True,
                                    text=True, check=True, timeout=20)
            self.assertEqual(suite.positive_unittest_counts(result.stderr), [expected])
        self.assertEqual(suite.audit(self.root), [
            "scripts/test_unbound_class.py: unittest runner can collect before: "
            "NotYetBound; direct execution can omit those definitions",
        ])

    def test_try_continuations_cannot_define_tests_after_collection(self) -> None:
        before = "import unittest\nclass First(unittest.TestCase):\n    def test_first(self): pass\n"
        runner = '    if __name__ == "__main__":\n        unittest.main()\n'
        later = '    class Later(unittest.TestCase):\n        def test_later(self): pass\n'
        for continuation in ("finally:\n", "except Exception:\n    raise\nelse:\n"):
            with self.subTest(continuation=continuation):
                source = "scripts/test_try_continuation.py"
                for early in (True, False):
                    with self.subTest(early=early):
                        first = runner if early else "    pass\n"
                        last = later if early else later + runner
                        path = self.write(source, before + "try:\n" + first + continuation + last)
                        direct = subprocess.run([sys.executable, str(path)], cwd=path.parent,
                                                capture_output=True, text=True, check=True)
                        discovery = subprocess.run([sys.executable, "-m", "unittest", "discover"],
                                                   cwd=path.parent, capture_output=True, text=True, check=True)
                        self.assertEqual(suite.positive_unittest_counts(direct.stderr), [1 if early else 2])
                        self.assertEqual(suite.positive_unittest_counts(discovery.stderr), [2])
                        problems = suite.audit(self.root)
                        if early:
                            self.assertEqual(len(problems), 1, problems)
                            self.assertIn("Later; direct execution can omit", problems[0])
                        else:
                            self.assertEqual(problems, [])

    def test_disjunction_can_still_define_tests_at_import(self) -> None:
        self.write("scripts/test_importable.py", """\
            import sys
            import unittest

            if __name__ == "__main__" or sys.version_info >= (3, 12):
                class Importable(unittest.TestCase):
                    def test_version(self):
                        self.assertGreaterEqual(sys.version_info, (3, 12))
            """)
        self.assertEqual(suite.audit(self.root), [])
        self.assertEqual(self.registered_modules(), ["scripts.test_importable"])

    def test_a_module_level_branch_cannot_hide_tests_after_main(self) -> None:
        self.write("scripts/test_conditional.py", """\
            import sys
            import unittest

            class First(unittest.TestCase):
                def test_first(self):
                    pass

            if __name__ == "__main__":
                unittest.main()
            else:
                class ImportOnly(unittest.TestCase):
                    def test_imported(self):
                        pass

            if sys.platform == "win32":
                class Windows(unittest.TestCase):
                    def test_window(self):
                        pass
            else:
                match sys.platform:
                    case "darwin":
                        class Darwin(unittest.TestCase):
                            def test_darwin(self):
                                pass
            """)
        problems = suite.audit(self.root)
        self.assertEqual(len(problems), 1, problems)
        self.assertIn("ImportOnly, Windows, Darwin; direct execution can omit", problems[0])

    def test_a_nested_main_guard_can_hide_later_definitions(self) -> None:
        source = """\
            import sys
            import unittest

            class First(unittest.TestCase):
                def test_first(self):
                    pass

            if {selector}:
                if __name__ == "__main__":
                    unittest.main()

                class SameBranch(unittest.TestCase):
                    def test_same(self):
                        pass
            else:
                class OtherBranch(unittest.TestCase):
                    def test_other(self):
                        pass

            class Later(unittest.TestCase):
                def test_later(self):
                    pass
            """
        for selector in ('sys.version_info >= (3, 12)', 'sys.platform == "win32"'):
            with self.subTest(selector=selector):
                self.write("scripts/test_nested_main.py", source.format(selector=selector))
                self.assertEqual(suite.audit(self.root), [
                    'scripts/test_nested_main.py: unittest runner can collect before: '
                    'SameBranch, Later; direct execution can omit those definitions'
                ])

    def test_a_nested_final_main_guard_leaves_sibling_branches_alone(self) -> None:
        self.write("scripts/test_nested_main.py", """\
            import sys
            import unittest

            def local_helper():
                if __name__ == "__main__":
                    unittest.main()

            if sys.version_info >= (3, 12):
                class NewPython(unittest.TestCase):
                    def test_new(self):
                        pass
                if __name__ == "__main__":
                    unittest.main()
            else:
                class OlderPython(unittest.TestCase):
                    def test_old(self):
                        pass
                if __name__ == "__main__":
                    unittest.main()
            """)
        self.assertEqual(suite.audit(self.root), [])

    def test_a_case_after_the_direct_only_runner_cannot_be_silently_omitted(self) -> None:
        base = """\
            import unittest

            class First(unittest.TestCase):
                def test_present(self):
                    self.assertEqual(self.countTestCases(), 1)

            if __name__ == "__main__":
                DirectCase = unittest.TestCase
                unittest.main()
        """
        filename = "scripts/test_direct_only.py"
        early_runner = base.rstrip() + "\n" + """\
                if __name__ == "__main__":
                    if False:
                        DirectCase = object
                    class Late(DirectCase):
                        def test_omitted(self):
                            self.fail("this assertion must not disappear silently")
        """
        path = self.write(filename, early_runner)
        for invocation in ([str(path)], ["-m", "unittest", "discover", "-s", "scripts"]):
            result = subprocess.run([sys.executable, *invocation], cwd=self.root,
                                    capture_output=True, text=True, timeout=20)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(suite.positive_unittest_counts(result.stderr), [1])
        self.assertEqual(suite.audit(self.root), [
            f"{filename}: unittest runner can collect before: Late; direct execution can omit those definitions"
        ])
        delayed_runner = textwrap.dedent(early_runner).replace("    unittest.main()\n", "", 1)
        delayed_runner += '\nif __name__ == "__main__":\n    unittest.main()\n'
        self.write(filename, delayed_runner)
        self.assertEqual(suite.audit(self.root), [])
        direct = subprocess.run([sys.executable, str(path)], cwd=self.root,
                                capture_output=True, text=True, timeout=20)
        self.assertEqual(direct.returncode, 1, direct.stderr)
        self.assertEqual(suite.positive_unittest_counts(direct.stderr), [2])
        self.assertIn("this assertion must not disappear silently", direct.stderr)
        self.write(filename, base.rstrip() + "\n" + """\
                class OrdinarySetup:
                    def test_not_a_unittest_case(self):
                        raise AssertionError("this class is not a test suite")
        """)
        self.assertEqual(suite.audit(self.root), [])

    def test_new_module_entry_layout_is_checked_against_real_unittest(self) -> None:
        before = textwrap.dedent("""\
            import unittest

            class First(unittest.TestCase):
                def test_first(self):
                    self.assertEqual(self.countTestCases(), 1)

            class Runner:
                @staticmethod
                def start():
                    unittest.main()
            """)
        late = '\nclass Later(unittest.TestCase):\n    def test_later(self): self.fail("later case ran")\n'
        static_runner = '\nif __name__ == "__main__":\n    Runner.start()\n'
        spec_runner = '\nif __spec__ is None:\n    getattr(unittest, "main")()\n'
        inherited = '\nclass Later(First): pass\n'
        for runner, declaration, method, completed_status in (
            (static_runner, late, "test_later", 1),
            (spec_runner, late, "test_later", 1),
            (static_runner, inherited, "test_first", 0),
        ):
            for early in (True, False):
                with self.subTest(early=early, runner=runner, method=method):
                    path = self.write("scripts/test_indirect_runner.py",
                                      before + (runner + declaration if early else declaration + runner))
                    direct = subprocess.run([sys.executable, str(path)], cwd=self.root,
                                            capture_output=True, text=True, timeout=10)
                    discovered = subprocess.run(
                        [sys.executable, "-m", "unittest", "scripts.test_indirect_runner"], cwd=self.root,
                        capture_output=True, text=True, timeout=10)
                    result = self.suite_guard()
                    self.assertEqual(direct.returncode, 0 if early else completed_status, direct.stderr)
                    self.assertEqual(suite.positive_unittest_counts(direct.stderr), [1 if early else 2])
                    self.assertEqual(discovered.returncode, completed_status, discovered.stderr)
                    self.assertEqual(suite.positive_unittest_counts(discovered.stderr), [2])
                    self.assertEqual(result.returncode, int(early), result.stderr)
                    if early:
                        self.assertIn(f"direct unittest collection omitted Later.{method}", result.stderr)
                    self.assertNotIn("later case ran", result.stderr)

    def test_standalone_runner_checks_the_suite_it_received(self) -> None:
        before = textwrap.dedent("""\
            import copy
            import sys
            import unittest
            from unittest import TextTestRunner as Runner

            class Early(unittest.TestCase):
                def test_early(self): self.assertEqual(2 + 3, 5)
            """)
        later = "\nclass Later(unittest.TestCase):\n    def test_later(self): self.fail('late case executed')\n"
        load = "loader.loadTestsFromModule(sys.modules[__name__])"
        run = '\nif __name__ == "__main__": Runner().run(test=tests)\n'
        for expression, filtered, order in (
            (load, False, "early"), (load, False, "saved"), (load, False, "complete"),
            ('loader.loadTestsFromNames(["__main__"])', False, "saved"),
            (f"unittest.TestSuite([{load}])", False, "complete"),
            (load, True, "saved"), (load, True, "complete"),
            (load, False, "copy-early"), (load, False, "copy-complete"),
            (f"unittest.TestSuite([{load}])", True, "copy-early"),
            (f"unittest.TestSuite([{load}])", True, "copy-complete"),
        ):
            with self.subTest(expression=expression, filtered=filtered, order=order):
                collect = '\nif __name__ == "__main__":\n    loader = unittest.TestLoader()\n'
                if filtered:
                    collect += '    loader.testNamePatterns = ["*early"]\n'
                collect += f"    tests = {expression}\n"
                copied = run.replace("test=tests", "test=copy.deepcopy(tests)")
                body = {"early": collect + run + later, "saved": collect + later + run,
                        "complete": later + collect + run, "copy-early": collect + later + copied,
                        "copy-complete": later + collect + copied}[order]
                omitted = filtered or order not in ("complete", "copy-complete")
                path = self.write("scripts/test_standalone.py", before + body)
                direct = subprocess.run([sys.executable, str(path)], cwd=self.root,
                                        capture_output=True, text=True, timeout=10)
                discovered = subprocess.run([sys.executable, "-m", "unittest", "scripts.test_standalone"],
                                            cwd=self.root, capture_output=True, text=True, timeout=10)
                self.assertEqual(suite.positive_unittest_counts(direct.stderr), [1 if omitted else 2])
                self.assertEqual(suite.positive_unittest_counts(discovered.stderr), [2])
                self.assertEqual(discovered.returncode, 1, discovered.stderr)
                self.assertIn("late case executed", discovered.stderr)
                audit = self.suite_guard()
                self.assertEqual(audit.returncode, int(omitted), audit.stderr)
                self.assertNotIn("late case executed", audit.stderr)
                if omitted:
                    self.assertIn("test_standalone.py: direct unittest collection omitted Later.test_later",
                                  audit.stderr)

    def test_standalone_runner_counts_explicit_siblings_of_a_saved_suite(self) -> None:
        for expression, omitted in (
            ("[saved, loader.loadTestsFromTestCase(Later)]", False),
            ("[saved, loader.loadTestsFromTestCase(Early)]", True),
            ("list(saved) + [Later('test_later')]", False),
            ("list(saved)", True),
            ("[Early('test_first')]", True),
            ("[Early('test_first'), Later('test_later')]", False),
        ):
            with self.subTest(expression=expression):
                path = self.write("scripts/test_siblings.py", f"""\
                    import sys
                    import unittest

                    class Early(unittest.TestCase):
                        def test_first(self): self.assertEqual(1 + 2, 3)
                    if __name__ == "__main__":
                        loader = unittest.TestLoader()
                        if {"saved" in expression}:
                            saved = loader.loadTestsFromModule(sys.modules[__name__])
                    class Later(unittest.TestCase):
                        def test_later(self): self.fail("later case executed")
                    if __name__ == "__main__":
                        unittest.TextTestRunner().run(unittest.TestSuite({expression}))
                    """)
                direct = subprocess.run([sys.executable, str(path)], cwd=self.root,
                                        capture_output=True, text=True, timeout=10)
                self.assertEqual(direct.returncode, 0, direct.stderr)
                self.assertEqual("later case executed" in direct.stderr, not omitted)
                audit = self.suite_guard()
                self.assertEqual(audit.returncode, int(omitted), audit.stderr)
                if omitted:
                    self.assertIn("direct unittest collection omitted Later.test_later", audit.stderr)

    def test_augmented_selection_includes_only_the_supplied_late_cases(self) -> None:
        for selection in ("loader.loadTestsFromTestCase(Early)",
                          "loader.loadTestsFromModule(sys.modules[__name__])"):
            for addition, omitted in (("Late('test_new')", False), ("Early('test_old')", True)):
                with self.subTest(selection=selection, addition=addition):
                    self.write("scripts/test_added.py", f"""\
                        import sys
                        import unittest

                        class Early(unittest.TestCase):
                            def test_old(self): self.assertEqual(2 + 3, 5)
                        if __name__ == "__main__":
                            loader = unittest.TestLoader()
                            loader.testNamePatterns = ["*old"]
                            selected = {selection}
                        class Late(unittest.TestCase):
                            def test_new(self): self.assertEqual(4 + 5, 9)
                        if __name__ == "__main__":
                            selected.addTest({addition})
                            unittest.TextTestRunner().run(selected)
                        """)
                    audit = self.suite_guard()
                    self.assertEqual(audit.returncode, int(omitted), audit.stderr)
                    if omitted:
                        self.assertIn("direct unittest collection omitted Late.test_new", audit.stderr)

    def test_nested_class_selection_cannot_credit_an_omitted_sibling(self) -> None:
        for complete in (True, False):
            with self.subTest(complete=complete):
                path = self.write("scripts/test_nested_selection.py", f"""\
                    import unittest
                    class Early(unittest.TestCase):
                        def test_first(self): self.assertEqual(2 + 2, 4)
                    if __name__ == "__main__":
                        loader = unittest.TestLoader()
                        tests = loader.loadTestsFromTestCase(Early)
                    class Later(unittest.TestCase):
                        def test_later(self): self.assertEqual(3 + 2, 5)
                    class Other(unittest.TestCase):
                        def test_other(self): self.fail("other case executed")
                    if __name__ == "__main__":
                        tests.addTest(loader.loadTestsFromTestCase(Later))
                        if {complete}:
                            tests.addTest(loader.loadTestsFromTestCase(Other))
                        unittest.TextTestRunner().run(tests)
                    """)
                direct = subprocess.run([sys.executable, str(path)], cwd=self.root,
                                        capture_output=True, text=True, timeout=10)
                self.assertEqual(suite.positive_unittest_counts(direct.stderr), [3 if complete else 2])
                self.assertEqual("other case executed" in direct.stderr, complete)
                audit = self.suite_guard()
                self.assertEqual(audit.returncode, int(not complete), audit.stderr)
                if not complete:
                    self.assertIn("direct unittest collection omitted Other.test_other", audit.stderr)

    def test_standalone_selectors_can_run_registered_cases_in_batches(self) -> None:
        for selection, pattern, counts, omitted in (
            ("[loader.loadTestsFromTestCase(First)]", None, [1], True),
            ("[loader.loadTestsFromTestCase(First)]", ["*first"], [1], True),
            ("[loader.loadTestsFromTestCase(case) for case in (First, Second)]", ["*test_*"], [1, 1], False),
            ("[loader.loadTestsFromTestCase(case) for case in (First, Second)]", None, [1, 1], False),
            ("loader.loadTestsFromModule(sys.modules[__name__])", None, [1, 1], False),
        ):
            with self.subTest(selection=selection, pattern=pattern):
                path = self.write("scripts/test_batches.py", f"""\
                    import sys
                    import unittest
                    class First(unittest.TestCase):
                        def test_first(self): self.assertEqual(1 + 2, 3)
                    class Second(unittest.TestCase):
                        def test_second(self): self.assertEqual(3 * 4, 12)
                    if __name__ == "__main__":
                        loader = unittest.TestLoader()
                        loader.testNamePatterns = {pattern!r}
                        for batch in {selection}:
                            unittest.TextTestRunner().run(batch)
                    """)
                direct = subprocess.run([sys.executable, str(path)], cwd=self.root,
                                        capture_output=True, text=True, timeout=10)
                self.assertEqual(direct.returncode, 0, direct.stderr)
                self.assertEqual(suite.positive_unittest_counts(direct.stderr), counts)
                audit = self.suite_guard()
                self.assertEqual(audit.returncode, int(omitted), audit.stderr)
                if omitted:
                    self.assertIn("direct unittest collection omitted Second.test_second", audit.stderr)

    def test_main_observes_the_suite_dispatched_by_the_selected_runner(self) -> None:
        for target in ("saved", "test"):
            with self.subTest(target=target):
                path = self.write("scripts/test_custom.py", f"""\
                    import sys
                    import unittest

                    class First(unittest.TestCase):
                        def test_first(self): self.assertEqual(2 + 3, 5)
                    saved = unittest.defaultTestLoader.loadTestsFromModule(sys.modules[__name__])
                    class Second(unittest.TestCase):
                        def test_second(self): self.fail("late case executed")
                    class SelectedRunner(unittest.TextTestRunner):
                        def run(self, test):
                            return super().run({target})
                    if __name__ == "__main__":
                        unittest.main(testRunner=SelectedRunner)
                    """)
                direct = subprocess.run([sys.executable, str(path)], cwd=self.root,
                                        capture_output=True, text=True, timeout=10)
                discovered = subprocess.run([sys.executable, "-m", "unittest", "scripts.test_custom"],
                                            cwd=self.root, capture_output=True, text=True, timeout=10)
                self.assertEqual(suite.positive_unittest_counts(direct.stderr), [1 if target == "saved" else 2])
                self.assertEqual(direct.returncode, int(target == "test"))
                self.assertEqual(suite.positive_unittest_counts(discovered.stderr), [2])
                self.assertIn("late case executed", discovered.stderr)
                audit = self.suite_guard()
                self.assertEqual(audit.returncode, int(target == "saved"), audit.stderr)
                self.assertNotIn("late case executed", audit.stderr)
                if target == "saved":
                    self.assertIn("direct unittest collection omitted Second.test_second", audit.stderr)

    def test_nested_suite_contributes_only_dispatched_cases(self) -> None:
        for selected in ("early", "complete"):
            with self.subTest(selected=selected):
                path = self.write("scripts/test_dispatch.py", f"""\
                    import unittest
                    class Early(unittest.TestCase):
                        def test_first(self): self.assertEqual(2 + 2, 4)
                    class Late(unittest.TestCase):
                        def test_last(self): self.fail("late assertion")
                    if __name__ == "__main__":
                        early = unittest.TestSuite([Early("test_first")])
                        complete = unittest.TestSuite([Early("test_first"), Late("test_last")])
                        class Selected(unittest.TestSuite):
                            def run(self, result):
                                return {selected}.run(result)
                        unittest.TextTestRunner().run(unittest.TestSuite([Selected(complete)]))
                    """)
                direct = subprocess.run([sys.executable, str(path)], cwd=self.root, capture_output=True,
                                        text=True, timeout=10)
                found = subprocess.run([sys.executable, "-m", "unittest", "scripts.test_dispatch"],
                                       cwd=self.root, capture_output=True, text=True, timeout=10)
                self.assertEqual(suite.positive_unittest_counts(direct.stderr), [1 if selected == "early" else 2])
                self.assertEqual(suite.positive_unittest_counts(found.stderr), [2])
                self.assertIn("late assertion", found.stderr)
                self.assertEqual("late assertion" in direct.stderr, selected == "complete")
                audit = self.suite_guard()
                self.assertEqual(audit.returncode, int(selected == "early"), audit.stderr)
                if selected == "early":
                    self.assertIn("direct unittest collection omitted Late.test_last", audit.stderr)

    def test_direct_suite_run_tracks_only_submitted_batches(self) -> None:
        for complete in (False, True):
            with self.subTest(complete=complete):
                path = self.write("scripts/test_direct_suite.py", f"""\
                    import unittest
                    class First(unittest.TestCase):
                        def test_first(self): self.assertEqual(2 + 3, 5)
                    if __name__ == "__main__":
                        result = unittest.TestResult()
                        unittest.TestSuite([First("test_first")]).run(result)
                    class Later(unittest.TestCase):
                        def test_later(self): self.assertEqual(3 * 4, 12)
                    if __name__ == "__main__":
                        if {complete} and result.testsRun == 1:
                            Later("test_later").run(result)
                        print(result.testsRun)
                    """)
                direct = subprocess.run([sys.executable, str(path)], cwd=self.root,
                                        capture_output=True, text=True, timeout=10)
                self.assertEqual(direct.returncode, 0, direct.stderr)
                self.assertEqual(direct.stdout.strip(), "2" if complete else "1")
                discovered = subprocess.run([sys.executable, "-m", "unittest", "scripts.test_direct_suite"],
                                            cwd=self.root, capture_output=True, text=True, timeout=10)
                self.assertEqual(suite.positive_unittest_counts(discovered.stderr), [2])
                audit = self.suite_guard()
                self.assertEqual(audit.returncode, int(not complete), audit.stderr)
                if not complete:
                    self.assertIn("direct unittest collection omitted Later.test_later", audit.stderr)

    def test_runner_result_count_controls_later_registration(self) -> None:
        for stop_after, omitted in ((1, True), (0, False), (2, False)):
            with self.subTest(stop_after=stop_after):
                path = self.write("scripts/test_count.py", f"""\
                    import unittest
                    class First(unittest.TestCase):
                        def test_first(self): self.assertEqual(2 + 3, 5)
                    class Second(unittest.TestCase):
                        def test_second(self): self.assertEqual(3 + 4, 7)
                    if __name__ == "__main__":
                        runner = unittest.TextTestRunner()
                        batch = unittest.TestLoader().loadTestsFromTestCase(First)
                        if runner.run(batch).testsRun == {stop_after}:
                            raise SystemExit(0)
                    class Later(unittest.TestCase):
                        def test_later(self): self.fail("later case executed")
                    if __name__ == "__main__":
                        runner.run(unittest.TestSuite([Second("test_second"), Later("test_later")]))
                    """)
                direct = subprocess.run([sys.executable, str(path)], cwd=self.root,
                                        capture_output=True, text=True, timeout=10)
                discovered = subprocess.run([sys.executable, "-m", "unittest", "scripts.test_count"],
                                            cwd=self.root, capture_output=True, text=True, timeout=10)
                self.assertEqual(direct.returncode, 0, direct.stderr)
                self.assertEqual(suite.positive_unittest_counts(direct.stderr), [1] if omitted else [1, 2])
                self.assertEqual(suite.positive_unittest_counts(discovered.stderr), [3])
                self.assertIn("later case executed", discovered.stderr)
                audit = self.suite_guard()
                self.assertEqual(audit.returncode, int(omitted), audit.stderr)
                self.assertNotIn("later case executed", audit.stderr)
                if omitted:
                    self.assertIn("direct unittest collection omitted Later.test_later", audit.stderr)

    def test_decorated_skips_control_later_batches(self) -> None:
        for where in ("class", "method", "neither"):
            with self.subTest(where=where):
                skip = '@unittest.skip("not applicable")'
                path = self.write("scripts/test_skip_batch.py", f"""\
                    import unittest
                    {skip if where == "class" else ""}
                    class First(unittest.TestCase):
                        {skip if where == "method" else ""}
                        def test_first(self): self.assertEqual(2 + 3, 5)
                    if __name__ == "__main__":
                        runner = unittest.TextTestRunner()
                        if runner.run(unittest.TestSuite([First("test_first")])).skipped:
                            raise SystemExit(0)
                    class Later(unittest.TestCase):
                        def test_later(self): self.assertEqual(4 + 3, 7)
                    if __name__ == "__main__":
                        runner.run(unittest.TestSuite([Later("test_later")]))
                    """)
                direct = subprocess.run([sys.executable, str(path)], cwd=self.root,
                                        capture_output=True, text=True, timeout=10)
                discovered = subprocess.run([sys.executable, "-m", "unittest", "scripts.test_skip_batch"],
                                            cwd=self.root, capture_output=True, text=True, timeout=10)
                omitted = where != "neither"
                self.assertEqual((direct.returncode, discovered.returncode), (0, 0))
                self.assertEqual(suite.positive_unittest_counts(direct.stderr), [1] if omitted else [1, 1])
                self.assertEqual(suite.positive_unittest_counts(discovered.stderr), [2])
                audit = self.suite_guard()
                self.assertEqual(audit.returncode, int(omitted), audit.stderr)
                if omitted:
                    self.assertIn("direct unittest collection omitted Later.test_later", audit.stderr)

    def test_partial_dispatch_uses_actual_skip_results_for_later_registration(self) -> None:
        for stage, setup in (
            ("module", 'def setUpModule(): raise unittest.SkipTest("unavailable")'),
            ("class", '    @classmethod\n    def setUpClass(cls): raise unittest.SkipTest("unavailable")'),
            ("case", '    def setUp(self): self.skipTest("unavailable")'),
            ("body", '    def test_first(self): self.skipTest("unavailable")'),
        ):
            for omitted in (True, False):
                with self.subTest(stage=stage, omitted=omitted):
                    source = "import unittest\n"
                    if stage == "module":
                        source += setup + "\n"
                    source += "class First(unittest.TestCase):\n"
                    if stage != "module":
                        source += setup + "\n"
                    if stage != "body":
                        source += "    def test_first(self): self.assertEqual(1+1, 2)\n"
                    source += textwrap.dedent(f"""\
                        if __name__ == "__main__":
                            result = unittest.main(exit=False).result
                            if bool(result.skipped) == {omitted}:
                                raise SystemExit(0)
                        First.test_later = lambda self: self.assertEqual(1+2, 3)
                        if __name__ == "__main__":
                            unittest.TextTestRunner().run(First("test_later"))
                        """)
                    path = self.write("scripts/test_skip_result.py", source)
                    direct = subprocess.run([sys.executable, str(path)], cwd=self.root, capture_output=True,
                                            text=True, timeout=10)
                    self.assertEqual(direct.returncode, 0, direct.stderr)
                    self.assertIn("skipped=1", direct.stderr)
                    self.assertEqual(direct.stderr.count("Ran "), 1 if omitted else 2)
                    self.assertEqual(self.load_count(unittest.TestLoader(), "test_skip_result"), 2)
                    audit = self.suite_guard()
                    self.assertEqual(audit.returncode, int(omitted), audit.stderr)
                    if omitted:
                        self.assertIn("direct unittest collection omitted First.test_later", audit.stderr)

    def test_empty_main_collection_cannot_fall_through_before_first_case(self) -> None:
        before = "import sys, unittest\n"
        collect = textwrap.dedent("""\
            if __name__ == "__main__":
                batch = unittest.defaultTestLoader.loadTestsFromModule(sys.modules[__name__])
                if batch.countTestCases():
                    unittest.TextTestRunner().run(batch)
            """)
        case = "class Later(unittest.TestCase):\n    def test_one(self): self.assertEqual(2+3, 5)\n"
        for early in (True, False):
            with self.subTest(early=early):
                path = self.write("scripts/test_empty_batch.py", before + (collect + case if early else case + collect))
                direct = subprocess.run([sys.executable, str(path)], cwd=self.root, capture_output=True,
                                        text=True, timeout=10)
                self.assertEqual(direct.returncode, 0, direct.stderr)
                self.assertEqual(suite.positive_unittest_counts(direct.stderr), [] if early else [1])
                self.assertEqual(self.load_count(unittest.TestLoader(), "test_empty_batch"), 1)
                audit = self.suite_guard()
                self.assertEqual(audit.returncode, int(early), audit.stderr)
                if early:
                    self.assertIn("direct unittest collection omitted Later.test_one", audit.stderr)

    def test_empty_class_collection_compares_direct_and_discovered_cases(self) -> None:
        before = "import sys, unittest\nclass Early(unittest.TestCase): pass\n"
        late = "class Later(unittest.TestCase):\n    def test_late(self): self.fail('later assertion ran')\n"
        for selection in ("loadTestsFromTestCase(Early)", "loadTestsFromName('Early', sys.modules[__name__])",
                          "loadTestsFromNames(['Early'], sys.modules[__name__])"):
            entry = (f"if __name__ == '__main__':\n    tests = unittest.defaultTestLoader.{selection}\n"
                     "    if tests.countTestCases(): unittest.TextTestRunner().run(tests)\n")
            for complete in (False, True):
                with self.subTest(selection=selection, complete=complete):
                    end = "if __name__ == '__main__': unittest.main()\n" if complete else ""
                    path = self.write("scripts/test_empty_class.py", before + entry + late + end)
                    direct = subprocess.run([sys.executable, str(path)], cwd=self.root, text=True,
                                            capture_output=True, timeout=10)
                    found = subprocess.run([sys.executable, "-m", "unittest", "scripts.test_empty_class"],
                                           cwd=self.root, text=True, capture_output=True, timeout=10)
                    self.assertEqual(direct.returncode, int(complete), direct.stderr)
                    self.assertEqual(found.returncode, 1, found.stderr)
                    self.assertIn("later assertion ran", found.stderr)
                    self.assertEqual("later assertion ran" in direct.stderr, complete)
                    result = self.suite_guard()
                    self.assertEqual(result.returncode, int(not complete), result.stderr)
                    if not complete:
                        self.assertIn("direct unittest collection omitted Later.test_late", result.stderr)

    def test_direct_runner_can_select_the_importable_module(self) -> None:
        for folder, module in (("scripts", "scripts.test_named"), ("tests/showcase_contract", "test_named")):
            with self.subTest(module=module):
                path = self.write(f"{folder}/test_named.py", f"""\
                    import sys, unittest
                    from pathlib import Path
                    sys.path.insert(0, str(Path.cwd()))
                    class Named(unittest.TestCase):
                        def test_one(self): self.assertEqual(3 + 4, 7)
                    if __name__ == "__main__":
                        unittest.main(module={module!r})
                    """)
                discovery = ([module] if folder == "scripts" else ["discover", "-s", folder])
                for args in ([str(path)], ["-m", "unittest", *discovery]):
                    result = subprocess.run([sys.executable, *args], cwd=self.root, text=True,
                                            capture_output=True, timeout=10)
                    self.assertEqual(result.returncode, 0, result.stderr)
                    self.assertEqual(suite.positive_unittest_counts(result.stderr), [1])
                audit = self.suite_guard()
                self.assertEqual(audit.returncode, 0, audit.stderr)

    def test_function_case_uses_registered_callbacks_not_the_shared_wrapper(self) -> None:
        before = textwrap.dedent("""\
            import unittest
            def load_tests(loader, tests, pattern): return unittest.TestSuite([case])
            def check(): unittest.TestCase().assertEqual(2 + 3, 5)
            """)
        entry = 'if __name__ == "__main__": unittest.main()\n'
        for prefix in ("", "check, setUp=", "check, tearDown="):
            original = f"case = unittest.FunctionTestCase({prefix}lambda: None)\n"
            replacement = f"case = unittest.FunctionTestCase({prefix}lambda: unittest.TestCase().fail('changed'))\n"
            for late in (True, False):
                with self.subTest(callback=prefix, late=late):
                    text = before + original + (entry + replacement if late else replacement + entry)
                    path = self.write("scripts/test_callback.py", text)
                    direct = subprocess.run([sys.executable, str(path)], cwd=self.root, capture_output=True,
                                            text=True, timeout=10)
                    found = subprocess.run([sys.executable, "-m", "unittest", "scripts.test_callback"],
                                           cwd=self.root, capture_output=True, text=True, timeout=10)
                    self.assertEqual(direct.returncode, int(not late), direct.stderr)
                    self.assertEqual(found.returncode, 1, found.stderr)
                    self.assertIn("changed", found.stderr)
                    for run in (direct, found):
                        self.assertEqual(suite.positive_unittest_counts(run.stderr), [1])
                    audit = self.suite_guard()
                    self.assertEqual(audit.returncode, int(late), audit.stderr)
                    if late:
                        self.assertIn("direct unittest collection omitted " + ("check" if prefix else "<lambda>"),
                                      audit.stderr)

    def test_factory_case_keeps_the_fixture_used_at_collection(self) -> None:
        def compare_entries(source: str, changed: bool) -> None:
            path = self.write("scripts/test_factory.py", source)
            direct = subprocess.run([sys.executable, str(path)], cwd=self.root, capture_output=True,
                                    text=True, timeout=10)
            found = subprocess.run([sys.executable, "-m", "unittest", "scripts.test_factory"],
                                   cwd=self.root, capture_output=True, text=True, timeout=10)
            self.assertEqual(direct.returncode, 0, direct.stderr)
            self.assertEqual(found.returncode, int(changed), found.stderr)
            self.assertEqual("second fixture" in found.stderr, changed)
            audit = self.suite_guard()
            self.assertEqual(audit.returncode, int(changed), audit.stderr)
            if changed:
                self.assertIn("direct unittest collection omitted Suite.test_check", audit.stderr)

        for default, first, later, actual in (
            ("", "1", "{}", "value"),
            (", value=value", "1", "{}", "value"),
            (", *, value=value", "1", "{}", "value"),
            ("", "SimpleNamespace(expected=1, tag=0)", "SimpleNamespace(tag=0, expected={})", "value.expected"),
            (", value=value", "Fixture([1])", "Fixture([{}])", "value.items[0]"),
            ("", "dict(a=1, b=2)", "dict(b=2, a=1) if {} == 2 else dict(a=1, b=2)", "next(iter(value.values()))"),
            ("", "len", "sum if {} == 2 else len", "value([1, 2]) - 1"),
            ("", "choose(1)", "choose({})", "value()"),
            ("", "capture(1)", "capture({})", "value()"),
            ("", "Fixture([1]).get", "Fixture([{}]).get", "value()"),
            ("", "partial(int, '1')", "partial(int, '{}')", "value()"),
        ):
            for changed in (False, True):
                with self.subTest(default=default, first=first, changed=changed):
                    compare_entries(f"""\
                        import unittest
                        from functools import partial
                        from types import SimpleNamespace
                        class Fixture:
                            __slots__ = ("items",)
                            def __init__(self, items): self.items = items
                            def get(self): return self.items[0]
                        def choose(number):
                            if number == 1:
                                def selected(): return 1
                            else:
                                def selected(): return 2
                            return selected
                        def capture(number):
                            def selected(): return number
                            return selected
                        def make_check(value):
                            def check(self{default}): self.assertEqual({actual}, 1, 'second fixture')
                            return check
                        class Suite(unittest.TestCase): pass
                        Suite.test_check = make_check({first})
                        if __name__ == "__main__": unittest.main()
                        Suite.test_check = make_check({later.format(2 if changed else 1)})
                        """, changed)

        for changed in (False, True):
            with self.subTest(partial=changed):
                compare_entries(f"""\
                    import functools
                    import unittest
                    def first(): unittest.TestCase().assertEqual(2 + 2, 4)
                    def second(): raise AssertionError('second fixture')
                    class Suite(unittest.TestCase): pass
                    Suite.test_check = functools.partial(first)
                    if __name__ == "__main__": unittest.main()
                    Suite.test_check = functools.partial(second if {changed} else first)
                    """, changed)
            with self.subTest(instance=changed):
                compare_entries(f"""\
                    import unittest
                    class Suite(unittest.TestCase):
                        __slots__ = ("value",)
                        def test_check(self): self.assertEqual(self.value, 1, 'second fixture')
                    one, two = Suite("test_check"), Suite("test_check")
                    one.value = two.value = 1
                    def load_tests(loader, tests, pattern):
                        return unittest.TestSuite([one, two])
                    if __name__ == "__main__": unittest.main()
                    two.value = {2 if changed else 1}
                    """, changed)

    def test_collection_preserves_temporary_fixture_identity(self) -> None:
        for selected in ("first", "second", "child"):
            with self.subTest(selected=selected):
                path = self.write("scripts/test_paths.py", f"""\
                    import tempfile, unittest
                    from pathlib import Path
                    class Suite(unittest.TestCase):
                        def test_path(self):
                            self.assertEqual(self.directory, self.expected, "wrong directory")
                    def load_tests(loader, tests, pattern):
                        case = Suite('test_path')
                        first = Path(case.enterContext(tempfile.TemporaryDirectory(prefix="case-")))
                        second = Path(case.enterContext(tempfile.TemporaryDirectory(prefix="case-")))
                        child = first / 'child'
                        case.expected = first
                        case.directory = first if __name__ == '__main__' else {selected}
                        case.spelling = str(case.directory)
                        return unittest.TestSuite([case])
                    if __name__ == '__main__': unittest.main()
                    """)
                direct = subprocess.run([sys.executable, path], cwd=self.root, capture_output=True, text=True)
                discovery = subprocess.run([sys.executable, "-m", "unittest", "scripts.test_paths"],
                                           cwd=self.root, capture_output=True, text=True)
                self.assertEqual(direct.returncode, 0, direct.stderr)
                self.assertEqual(discovery.returncode, int(selected != "first"), discovery.stderr)
                result = self.suite_guard()
                self.assertEqual(result.returncode, discovery.returncode, result.stderr)
                if selected != "first":
                    self.assertIn("wrong directory", discovery.stderr)
                    self.assertIn("direct unittest collection omitted Suite.test_path", result.stderr)

        if os.name == "posix":
            (self.root / "alias").symlink_to(self.root, target_is_directory=True)
            self.write("scripts/test_paths.py", """\
                import tempfile, unittest
                from pathlib import Path
                class Suite(unittest.TestCase):
                    def test_path(self): self.assertEqual(self.directory.parent.name, 'alias')
                def load_tests(loader, tests, pattern):
                    case = Suite('test_path')
                    path = Path(case.enterContext(tempfile.TemporaryDirectory(dir='alias')))
                    case.directory = path if __name__ == '__main__' else path.resolve()
                    return unittest.TestSuite([case])
                if __name__ == '__main__': unittest.main()
                """)
            self.assertIn("direct unittest collection omitted Suite.test_path", self.suite_guard().stderr)

    def test_same_id_cannot_hide_a_replacement_test_method(self) -> None:
        before = textwrap.dedent("""\
            import unittest
            class Suite(unittest.TestCase):
                def test_check(self): self.assertEqual(2+3, 5)
                def check_complete(self): self.fail("replacement executed")
            """)
        entry = 'if __name__ == "__main__": unittest.main()\n'
        register = "Suite.test_check = Suite.check_complete\n"
        for late in (True, False):
            with self.subTest(late=late):
                path = self.write("scripts/test_replace.py", before + (entry + register if late else register + entry))
                direct = subprocess.run([sys.executable, str(path)], cwd=self.root, capture_output=True,
                                        text=True, timeout=10)
                discovered = subprocess.run([sys.executable, "-m", "unittest", "scripts.test_replace"],
                                            cwd=self.root, capture_output=True, text=True, timeout=10)
                self.assertEqual(direct.returncode, int(not late), direct.stderr)
                self.assertEqual(discovered.returncode, 1, discovered.stderr)
                self.assertIn("replacement executed", discovered.stderr)
                for result in (direct, discovered):
                    self.assertEqual(suite.positive_unittest_counts(result.stderr), [1])
                audit = self.suite_guard()
                self.assertEqual(audit.returncode, int(late), audit.stderr)
                if late:
                    self.assertIn("direct unittest collection omitted Suite.test_check", audit.stderr)

    def test_direct_exit_before_collection_reports_discoverable_cases(self) -> None:
        source = textwrap.dedent("""\
            import argparse
            import sys
            import unittest

            class Current(unittest.TestCase):
                def test_current(self):
                    self.assertEqual(self.countTestCases(), 1)
            """)
        for entry, status, ran, omitted in (
            ("sys.exit()\n    unittest.main()", 0, False, True),
            ("raise SystemExit(0)", 0, False, True),
            ("sys.exit(unittest.main())", 0, True, False),
            ("unittest.installHandler()", 0, False, False),
            ('parser = argparse.ArgumentParser()\n    parser.add_argument("--binary", required=True)\n'
             '    parser.parse_args()\n    unittest.main()', 2, False, False),
        ):
            with self.subTest(entry=entry):
                path = self.write("scripts/test_exit.py", source + f'if __name__ == "__main__":\n    {entry}\n')
                direct = subprocess.run([sys.executable, str(path)], cwd=self.root,
                                        capture_output=True, text=True, timeout=10)
                discovered = subprocess.run([sys.executable, "-m", "unittest", "scripts.test_exit"],
                                            cwd=self.root, capture_output=True, text=True, timeout=10)
                self.assertEqual(direct.returncode, status, direct.stderr)
                self.assertEqual(discovered.returncode, 0, discovered.stderr)
                self.assertEqual(suite.positive_unittest_counts(discovered.stderr), [1])
                if ran:
                    self.assertEqual(suite.positive_unittest_counts(direct.stderr), [1])
                else:
                    self.assertNotIn("Ran ", direct.stderr)
                result = self.suite_guard()
                self.assertEqual(result.returncode, int(omitted), result.stderr)
                if omitted:
                    self.assertIn("test_exit.py: direct unittest collection omitted Current.test_current",
                                  result.stderr)

    def test_collection_includes_methods_and_hooks_registered_after_the_last_class(self) -> None:
        before = textwrap.dedent("""\
            import unittest

            class First(unittest.TestCase):
                def test_first(self): pass
                def additional(self): self.fail('late case ran')
            """)
        runner = '\nif __name__ == "__main__":\n    getattr(unittest, "main")()\n'
        hook = textwrap.dedent("""\

            def load_tests(loader, tests, pattern):
                tests.addTest(First("additional"))
                return tests
            """)
        for registration, method in (
            ("\nFirst.test_late = lambda self: self.fail('late case ran')\n", "test_late"),
            ("\nsetattr(First, 'test_late', First.additional)\n", "test_late"),
            (hook, "additional"),
        ):
            for early in (True, False):
                with self.subTest(registration=registration, early=early):
                    suffix = runner + registration if early else registration + runner
                    path = self.write("scripts/test_registered.py", before + suffix)
                    for args, count in (([str(path)], 1 if early else 2),
                                        (["-m", "unittest", "discover", "-s", "scripts"], 2)):
                        result = subprocess.run([sys.executable, *args], cwd=self.root,
                                                capture_output=True, text=True, timeout=10)
                        self.assertEqual(suite.positive_unittest_counts(result.stderr), [count])
                        self.assertEqual(result.returncode, int(count == 2), result.stderr)
                        if count == 2:
                            self.assertIn("AssertionError: late case ran", result.stderr)
                    result = self.suite_guard()
                    self.assertEqual(result.returncode, int(early), result.stderr)
                    if early:
                        self.assertIn(f"direct unittest collection omitted First.{method}", result.stderr)
                    self.assertNotIn("late case ran", result.stderr)

    def test_showcase_probe_uses_the_registered_load_tests_pattern(self) -> None:
        source = textwrap.dedent("""\
            import unittest
            class Probe(unittest.TestCase):
                def test_first(self): self.assertEqual(self.countTestCases(), 1)
                def extra(self): self.fail('pattern-only case')
            def register(loader, tests, pattern):
                if pattern == 'test_*.py':
                    tests.addTest(Probe('extra'))
                return tests
            if __name__ == '__main__': unittest.main()
            """)
        for folder, group, extra in (("tests/showcase_contract", "showcase", True),
                                     ("scripts", "scripts", False)):
            with self.subTest(group=group):
                path = self.write(f"{folder}/test_pattern.py", source + "load_tests = register\n")
                direct = subprocess.run([sys.executable, str(path)], cwd=self.root,
                                        capture_output=True, text=True, timeout=10)
                self.assertEqual(direct.returncode, 0, direct.stderr)
                self.assertEqual(suite.positive_unittest_counts(direct.stderr), [1])
                registered = self.suite_guard("--run-registered", group)
                self.assertEqual(registered.returncode, int(extra), registered.stderr)
                self.assertEqual(suite.positive_unittest_counts(registered.stderr), [2 if extra else 1])
                self.assertEqual("AssertionError: pattern-only case" in registered.stderr, extra)
                audit = self.suite_guard()
                self.assertEqual(audit.returncode, int(extra), audit.stderr)
                if extra:
                    self.assertIn("direct unittest collection omitted Probe.extra", audit.stderr)
                path.unlink()

    def test_explicit_selection_does_not_hide_late_registration_in_a_nested_package(self) -> None:
        directory = self.root / "tests/showcase_contract/guide/pages"
        directory.mkdir(parents=True)
        for package in (directory.parent, directory):
            (package / "__init__.py").write_text("", encoding="utf-8")
        before = textwrap.dedent("""\
            import unittest

            class Early(unittest.TestCase):
                def test_first(self): pass
            class Later(unittest.TestCase): pass
            def second(self): self.fail('late registration ran')
            """)
        registration = "\nLater.test_second = second\n"
        path = directory / "test_selection.py"
        for options, selects_all in (('defaultTest="Early"', False), ('argv=[__file__, "-k", "first"]', False),
                                     ('defaultTest=["Early", "Later"]', True), ('argv=[__file__, "-k", "test_"]', True)):
            runner = f'\nif __name__ == "__main__": unittest.main({options})\n'
            for early in (True, False):
                with self.subTest(options=options, early=early):
                    path.write_text(before + (runner + registration if early else registration + runner),
                                    encoding="utf-8")
                    direct = subprocess.run([sys.executable, str(path)], cwd=self.root,
                                            capture_output=True, text=True, timeout=10)
                    ran_late = selects_all and not early
                    self.assertEqual(direct.returncode, int(ran_late), direct.stderr)
                    self.assertEqual(suite.positive_unittest_counts(direct.stderr), [2 if ran_late else 1])
                    registered = self.suite_guard("--run-registered", "showcase")
                    self.assertEqual(registered.returncode, 1, registered.stderr)
                    self.assertEqual(suite.positive_unittest_counts(registered.stderr), [2])
                    self.assertIn("AssertionError: late registration ran", registered.stderr)
                    audit = self.suite_guard()
                    self.assertEqual(audit.returncode, int(not ran_late), audit.stderr)
                    if not ran_late:
                        self.assertIn("guide/pages/test_selection.py: direct unittest collection omitted "
                                      "Later.test_second", audit.stderr)

    @unittest.skipUnless(os.name == "posix", "directory symlink fixture")
    def test_showcase_probe_keeps_the_registered_name_through_a_directory_alias(self) -> None:
        showcase = self.root / "tests/showcase_contract"
        target = showcase.rename(self.root / "actual-showcase")
        showcase.symlink_to(target, target_is_directory=True)
        (target / "guide").mkdir()
        (target / "guide/__init__.py").touch()
        path = self.write("tests/showcase_contract/guide/test_alias.py", """\
            import unittest
            class First(unittest.TestCase):
                def test_first(self): pass
            if __name__ == "__main__": unittest.main()
            """)
        complete = self.suite_guard()
        self.assertEqual(complete.returncode, 0, complete.stderr)
        with path.open("a", encoding="utf-8") as stream:
            stream.write("First.test_late = lambda self: self.fail('late case ran')\n")
        early = self.suite_guard()
        self.assertEqual(early.returncode, 1, early.stderr)
        self.assertIn("guide/test_alias.py: direct unittest collection omitted First.test_late", early.stderr)

    @unittest.skipUnless(os.name == "posix", "directory symlink fixture")
    def test_nested_showcase_aliases_are_audited_under_each_discovered_name(self) -> None:
        nested = self.root / "tests/showcase_contract/guide"
        nested.mkdir()
        (nested / "__init__.py").touch()
        target = self.root / "shared"
        target.mkdir()
        (target / "__init__.py").touch()
        aliases = [nested / name for name in ("first", "second")]
        for alias in aliases:
            alias.symlink_to(target, target_is_directory=True)
        path = self.write("shared/test_alias.py", """\
            import unittest
            class First(unittest.TestCase):
                def test_first(self): pass
            if __name__ == "__main__": unittest.main()
            """)
        complete = self.suite_guard()
        self.assertEqual(complete.returncode, 0, complete.stderr)
        with path.open("a", encoding="utf-8") as stream:
            stream.write("First.test_late = lambda self: self.fail('late case ran')\n")
        direct = subprocess.run([sys.executable, str(aliases[0] / path.name)], cwd=self.root,
                                capture_output=True, text=True, timeout=10)
        self.assertEqual(direct.returncode, 0, direct.stderr)
        self.assertEqual(suite.positive_unittest_counts(direct.stderr), [1])
        registered = self.suite_guard("--run-registered", "showcase")
        self.assertEqual(registered.returncode, 1, registered.stderr)
        self.assertEqual(suite.positive_unittest_counts(registered.stderr), [4])
        self.assertEqual(registered.stderr.count("AssertionError: late case ran"), 2)
        audit = self.suite_guard()
        self.assertEqual(audit.returncode, 1, audit.stderr)
        for alias in aliases:
            self.assertIn(f"guide/{alias.name}/test_alias.py: direct unittest collection omitted First.test_late",
                          audit.stderr)

        (target / "back").symlink_to(nested, target_is_directory=True)
        cycle = self.suite_guard()
        self.assertEqual(cycle.returncode, 1, cycle.stderr)
        self.assertIn("back: cyclic showcase test package", cycle.stderr)

    def test_a_decorator_cannot_collect_before_its_class_is_bound(self) -> None:
        before = textwrap.dedent("""\
            import unittest

            class First(unittest.TestCase):
                def test_first(self): pass

            def collect(candidate):
                if __name__ == "__main__":
                    unittest.main()
                return candidate
            """)
        helper = "\n@collect\nclass Bootstrap: pass\n"
        case = "\nclass Later(First): pass\n"
        for suffix, skipped in ((helper + case, True), ("\n@collect" + case, True),
                                (case + helper, False)):
            with self.subTest(suffix=suffix):
                path = self.write("scripts/test_decorated_runner.py", before + suffix)
                for args, count in (([str(path)], 1 if skipped else 2),
                                    (["-m", "unittest", "discover", "-s", "scripts"], 2)):
                    result = subprocess.run([sys.executable, *args], cwd=self.root,
                                            capture_output=True, text=True, timeout=10)
                    self.assertEqual(result.returncode, 0, result.stderr)
                    self.assertEqual(suite.positive_unittest_counts(result.stderr), [count])
                result = self.suite_guard()
                self.assertEqual(result.returncode, int(skipped), result.stderr)
                if skipped:
                    self.assertIn("direct unittest collection omitted Later.test_first", result.stderr)

    def test_a_module_with_no_test_cases_is_only_accepted_when_something_runs_it(self) -> None:
        """`test_release_tools.py`'s shape must not come back as a passing module."""
        self.write("scripts/test_empty.py", """\
            #!/usr/bin/env python3
            \"\"\"Release-tool tests are split by module.\"\"\"
            """)
        self.write("scripts/test_live.py", """\
            import unittest

            class Live(unittest.TestCase):
                def test_value(self):
                    self.assertEqual(self.countTestCases(), 1)
            """)
        rejected = self.suite_guard("--run-registered", "scripts")
        self.assertEqual(rejected.returncode, 1, rejected.stderr)
        self.assertIn("scripts.test_empty: unittest collected no tests", rejected.stderr)
        # Launching a file that contains only a docstring is still a no-op.
        cli = self.root / "scripts/check_cli.sh"
        command = '"${python_cmd}" scripts/test_empty.py --binary "${binary}"\n'
        cli.write_text(command, encoding="utf-8")
        empty = self.suite_guard("--run-registered", "scripts")
        self.assertEqual(empty.returncode, 1, empty.stderr)
        self.assertIn("scripts.test_empty: unittest collected no tests", empty.stderr)
        self.write("scripts/test_empty.py", """\
            import sys
            if __name__ == "__main__":
                assert "--binary" in sys.argv
            """)
        cli.write_text("# " + command, encoding="utf-8")
        commented = self.suite_guard("--run-registered", "scripts")
        self.assertEqual(commented.returncode, 1, commented.stderr)
        cli.write_text(command, encoding="utf-8")
        allowed = self.suite_guard("--run-registered", "scripts")
        self.assertEqual(allowed.returncode, 0, allowed.stderr)
        self.assertEqual(suite.positive_unittest_counts(allowed.stderr), [1])

    def test_a_helper_another_test_imports_is_not_a_passing_suite(self) -> None:
        """`test_search_semantics.py` is imported support code, not zero assertion."""
        self.write("scripts/test_helper.py", """\
            def helper():
                return 1
            """)
        self.write("scripts/test_user.py", """\
            import unittest
            from test_helper import helper

            class UsesHelper(unittest.TestCase):
                def test_it(self):
                    self.assertEqual(helper(), 1)
            """)
        self.assertEqual(self.registered_modules(), ["scripts.test_user"])
        result = self.suite_guard("--run-registered", "scripts")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(suite.positive_unittest_counts(result.stderr), [1])

    def test_imported_helper_with_an_aliased_base_still_runs_as_a_registered_suite(self) -> None:
        aliased = self.write("scripts/test_aliased.py", """\
            import unittest

            BaseCase, _ = (unittest.TestCase, object)

            def helper():
                return 1

            class LocalBase(BaseCase):
                pass

            class Aliased(LocalBase):
                def test_alias(self):
                    self.assertEqual(helper(), 2, "aliased suite ran")
            """)
        self.write("scripts/test_consumer.py", """\
            import unittest
            from scripts.test_aliased import helper

            class Consumer(unittest.TestCase):
                def test_helper(self):
                    self.assertEqual(helper(), 1)
            """)
        result = subprocess.run(
            [sys.executable, str(Path(suite.__file__).resolve()), "--repo", str(self.root),
             "--run-registered", "scripts"], cwd=self.root, capture_output=True, text=True,
            timeout=20,
        )
        self.assertEqual(result.returncode, 1, result.stderr)
        self.assertEqual(suite.positive_unittest_counts(result.stderr), [2])
        self.assertIn("aliased suite ran", result.stderr)

        with aliased.open("a", encoding="utf-8") as script:
            script.write("\ndef load_tests(loader, tests, pattern):\n    return unittest.TestSuite()\n")
        result = self.suite_guard("--run-registered", "scripts")
        self.assertEqual(result.returncode, 1, result.stderr)
        self.assertIn("scripts.test_aliased: unittest collected no tests", result.stderr)

    def test_async_test_cases_cannot_be_mistaken_for_imported_helpers(self) -> None:
        self.write("scripts/test_consumer.py", """\
            import unittest
            from scripts.test_async import helper

            class Consumer(unittest.TestCase):
                def test_helper(self):
                    self.assertEqual(helper(), 1)
            """)
        for imports, base in (
            ("import unittest", "unittest.IsolatedAsyncioTestCase"),
            ("from unittest import IsolatedAsyncioTestCase as AsyncCase", "AsyncCase"),
            ("from unittest.async_case import IsolatedAsyncioTestCase as AsyncCase", "AsyncCase"),
        ):
            with self.subTest(base=base, imports=imports):
                self.write("scripts/test_async.py", f"""\
                    {imports}

                    def helper():
                        return 1

                    class Cases({base}):
                        async def test_runs(self):
                            self.fail("async assertion ran")
                    """)
                result = subprocess.run(
                    [sys.executable, str(Path(suite.__file__).resolve()), "--repo", str(self.root),
                     "--run-registered", "scripts"], cwd=self.root, capture_output=True, text=True, timeout=20)
                self.assertEqual(result.returncode, 1, result.stderr)
                self.assertEqual(suite.positive_unittest_counts(result.stderr), [2])
                self.assertIn("async assertion ran", result.stderr)

    def test_import_time_skip_cannot_supply_a_synthetic_case(self) -> None:
        for group, folder in (("scripts", "scripts"), ("showcase", "tests/showcase_contract")):
            with self.subTest(group=group):
                self.write(f"{folder}/test_real.py", """\
                    import unittest
                    class Real(unittest.TestCase):
                        def test_answer(self): self.assertEqual(self.countTestCases(), 1)
                    """)
                self.write(f"{folder}/test_optional.py", """\
                    import unittest
                    raise unittest.SkipTest("no module loaded")
                    """)
                result = self.suite_guard("--run-registered", group)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("test_optional: skipped before test collection", result.stderr)
                self.write(f"{folder}/test_optional.py", """\
                    import unittest
                    def setUpModule(): raise unittest.SkipTest("missing input")
                    class Optional(unittest.TestCase):
                        def test_optional(self): self.fail("missing input")
                    """)
                result = self.suite_guard("--run-registered", group)
                self.assertEqual(result.returncode, 1, result.stderr)
                self.assertIn("test_optional: module setup skipped all tests", result.stderr)
                self.assertEqual(suite.positive_unittest_counts(result.stderr), [1])
                self.assertIn("skipped=1", result.stderr)
                if group == "scripts":
                    self.write("scripts/check_cli.sh", '"${python_cmd}" scripts/test_optional.py --binary "${binary}"\n')
                    rejected = self.suite_guard("--run-registered", group)
                    self.assertEqual(rejected.returncode, 1, rejected.stderr)
                    self.assertIn("scripts.test_optional: module setup skipped all tests", rejected.stderr)

    def test_class_setup_cannot_leave_one_registered_module_idle(self) -> None:
        real = """\
            import unittest
            class Active(unittest.TestCase):
                def test_answer(self): self.assertEqual(self.countTestCases(), 1)
            """
        optional = """\
            import unittest
            class NeedsSdk(unittest.TestCase):
                @classmethod
                def setUpClass(cls): raise unittest.SkipTest("no SDK")
                def test_binary(self): self.fail("no binary supplied")
            """
        for group, folder in (("scripts", "scripts"), ("showcase", "tests/showcase_contract")):
            self.write(f"{folder}/test_active.py", real)
            for mixed in (False, True):
                with self.subTest(group=group, mixed=mixed):
                    self.write(f"{folder}/test_setup.py", f"{optional}\n{real}" if mixed else optional)
                    result = self.suite_guard("--run-registered", group)
                    self.assertEqual(result.returncode, int(not mixed), result.stderr)
                    self.assertEqual(suite.positive_unittest_counts(result.stderr), [2 if mixed else 1])
                    self.assertIn("skipped=1", result.stderr)
                    if not mixed:
                        self.assertIn("test_setup: unittest ran no tests", result.stderr)

    def test_explicit_registration_credits_imported_function_cases(self) -> None:
        for group, folder, prefix in (("scripts", "scripts", "scripts."), ("showcase", "tests/showcase_contract", "")):
            self.write(f"{folder}/support.py", """\
                import unittest
                def check(): unittest.TestCase().assertEqual(unittest.TestSuite().countTestCases(), 0)
                def unavailable(): raise unittest.SkipTest("no SDK")
                """)
            for callback in ("check", "unavailable"):
                with self.subTest(group=group, callback=callback):
                    self.write(f"{folder}/test_registered.py", f"""\
                        import unittest
                        from {prefix}support import {callback}
                        def load_tests(loader, tests, pattern):
                            return unittest.TestSuite([unittest.FunctionTestCase({callback})])
                        """)
                    result = self.suite_guard("--run-registered", group)
                    self.assertEqual(result.returncode, int(callback == "unavailable"), result.stderr)
                    self.assertEqual(suite.positive_unittest_counts(result.stderr), [1])
                    if callback == "unavailable":
                        self.assertIn("test_registered: unittest ran no tests", result.stderr)

    def test_explicit_registration_credits_only_added_passing_cases(self) -> None:
        for group, folder, prefix in (("scripts", "scripts", "scripts."), ("showcase", "tests/showcase_contract", "")):
            self.write(f"{folder}/support.py", """\
                import unittest
                class SharedCase(unittest.TestCase):
                    def test_value(self): self.assertEqual(self.countTestCases(), 1)
                    def unavailable(self): self.skipTest("no SDK")
                """)
            for body, count, passed in (
                ("return unittest.TestSuite([SharedCase('test_value')])", 1, True),
                ("return loader.loadTestsFromTestCase(SharedCase)", 1, True),
                ("return unittest.TestSuite([list(list(tests)[0])[0]])", 1, True),
                ("tests.addTest(SharedCase('test_value')); return tests", 2, True),
                ("tests.addTest(SharedCase('unavailable')); return tests", 2, False),
                ("return unittest.TestSuite([tests, SharedCase('unavailable')])", 2, False),
                ("return unittest.TestSuite([list(list(tests)[0])[0], SharedCase('unavailable')])", 2, True),
                ("return unittest.TestSuite([tests, SharedCase('test_value')])", 2, True),
                ("return tests", 1, False),
            ):
                with self.subTest(group=group, body=body):
                    self.write(f"{folder}/test_registered.py", f"""\
                        import unittest
                        from {prefix}support import SharedCase
                        def load_tests(loader, tests, pattern):
                            {body}
                        """)
                    result = self.suite_guard("--run-registered", group)
                    self.assertEqual(result.returncode, int(not passed), result.stderr)
                    self.assertEqual(suite.positive_unittest_counts(result.stderr), [count])
                    if not passed:
                        self.assertIn("test_registered: unittest ran no tests", result.stderr)

    def test_forwarding_hook_and_nested_module_both_contribute(self) -> None:
        for group, folder, prefix in (("scripts", "scripts", "scripts."), ("showcase", "tests/showcase_contract", "")):
            self.write(f"{folder}/test_registry.py", f"""\
                def load_tests(loader, tests, pattern):
                    return loader.loadTestsFromName("{prefix}test_worker")
                """)
            for callback in ("unittest.TestCase().assertEqual(unittest.TestSuite().countTestCases(), 0)", "raise unittest.SkipTest('offline')"):
                with self.subTest(group=group, callback=callback):
                    self.write(f"{folder}/test_worker.py", f"""\
                        import unittest
                        def check(): {callback}
                        def load_tests(loader, tests, pattern):
                            return unittest.TestSuite([unittest.FunctionTestCase(check)])
                        """)
                    result = self.suite_guard("--run-registered", group)
                    skipped = callback.startswith("raise")
                    self.assertEqual(result.returncode, int(skipped), result.stderr)
                    self.assertEqual(suite.positive_unittest_counts(result.stderr), [2])
                    if skipped:
                        for module in ("test_registry", "test_worker"):
                            self.assertIn(f"{module}: unittest ran no tests", result.stderr)

    def test_package_hook_keeps_child_function_registration(self) -> None:
        package = self.root / "tests/showcase_contract/guide"
        package.mkdir()
        self.write("tests/showcase_contract/guide/support.py", """\
            import unittest
            def check(): unittest.TestCase().assertEqual(unittest.TestSuite().countTestCases(), 0)
            """)
        for loader in ("loader", "unittest.defaultTestLoader", "unittest.TestLoader()"):
            self.write("tests/showcase_contract/guide/__init__.py",
                       "import unittest\ndef load_tests(loader, tests, pattern):\n"
                       f"    return {loader}.loadTestsFromName('guide.test_visible')\n")
            for callback in ("from .support import check", "def check(): unittest.TestCase().assertTrue(unittest.TestLoader().testMethodPrefix)"):
                with self.subTest(loader=loader, callback=callback):
                    self.write("tests/showcase_contract/guide/test_visible.py", f"""\
                        import unittest
                        {callback}
                        def load_tests(loader, tests, pattern):
                            return unittest.TestSuite([unittest.FunctionTestCase(check)])
                        """)
                    result = self.suite_guard("--run-registered", "showcase")
                    self.assertEqual(result.returncode, 0, result.stderr)
                    self.assertEqual(suite.positive_unittest_counts(result.stderr), [1])

    def test_imported_case_cannot_mask_an_idle_module(self) -> None:
        for group, folder, prefix in (("scripts", "scripts", "scripts."), ("showcase", "tests/showcase_contract", "")):
            self.write(f"{folder}/test_active.py", """\
                import unittest
                class Active(unittest.TestCase):
                    def test_answer(self): self.assertEqual(self.countTestCases(), 1)
                """)
            for idle in (True, False):
                with self.subTest(group=group, idle=idle):
                    self.write(f"{folder}/test_mixed.py", f"""\
                        import unittest
                        from {prefix}test_active import Active
                        class Local(unittest.TestCase):
                            @classmethod
                            def setUpClass(cls):
                                if {idle}: raise unittest.SkipTest("no SDK")
                            def test_local(self): self.assertEqual(self.countTestCases(), 1)
                        """)
                    result = self.suite_guard("--run-registered", group)
                    self.assertEqual(result.returncode, int(idle), result.stderr)
                    self.assertEqual(suite.positive_unittest_counts(result.stderr), [2 if idle else 3])
                    if idle:
                        self.assertIn("test_mixed: unittest ran no tests", result.stderr)

            for body, count, passed in (
                ("tests._tests.pop(); return tests", 2, False),
                ("tests._tests.reverse(); return tests", 3, False),
                ("tests._tests.pop(); return unittest.TestSuite([tests])", 2, False),
                ("tests._tests.clear(); tests.addTest(Active('test_answer')); return tests", 2, True),
                ("case = list(list(tests)[0])[0]; tests._tests.clear(); tests.addTest(case); return tests", 2, True),
                ("case = list(list(tests)[0])[0]; tests._tests.clear(); tests.addTests([case]); return tests", 2, True),
                ("case = list(list(tests)[0])[0]; tests.addTest(case); tests._tests.pop(); return tests", 3, False),
                ("tests.addTest(list(tests)[0]); tests._tests.pop(); return tests", 3, False),
                ("return unittest.TestSuite([list(list(tests)[0])[0]])", 2, True),
            ):
                with self.subTest(group=group, body=body):
                    self.write(f"{folder}/test_mixed.py", f"""\
                        import unittest
                        from {prefix}test_active import Active
                        @unittest.skip("no SDK")
                        class Local(unittest.TestCase):
                            def test_local(self): self.assertEqual(self.countTestCases(), 1)
                        def load_tests(loader, tests, pattern):
                            {body}
                        """)
                    result = self.suite_guard("--run-registered", group)
                    self.assertEqual(result.returncode, int(not passed), result.stderr)
                    self.assertEqual(suite.positive_unittest_counts(result.stderr), [count])
                    if not passed:
                        self.assertIn("test_mixed: unittest ran no tests", result.stderr)
            self.write(f"{folder}/test_active.py", """\
                import unittest
                from concurrent.futures import ThreadPoolExecutor
                from threading import Event
                ready = Event()
                class Active(unittest.TestCase):
                    def test_submit(self):
                        global pending
                        def check():
                            ready.wait(5)
                            self.assertEqual(self.countTestCases(), 1)
                        pending = ThreadPoolExecutor(1).submit(check)
                        self.assertEqual(self.countTestCases(), 1)
                """)
            self.write(f"{folder}/test_mixed.py", f"""\
                import unittest
                import {prefix}test_active as active
                class Local(unittest.TestCase):
                    def test_consume(self):
                        active.ready.set()
                        active.pending.result()
                """)
            result = self.suite_guard("--run-registered", group)
            self.assertEqual(result.returncode, 1, result.stderr)
            self.assertIn("test_mixed: unittest ran no tests", result.stderr)

    def test_package_hook_must_run_every_showcase_module(self) -> None:
        package = self.root / "tests/showcase_contract/guide"
        package.mkdir()
        for child in ("visible", "other"):
            self.write(f"tests/showcase_contract/guide/test_{child}.py", """\
                import unittest
                class Example(unittest.TestCase):
                    def test_answer(self): self.assertEqual(self.countTestCases(), 1)
                """)
        for both in (False, True):
            for manual in (False, True):
                with self.subTest(both=both, manual=manual):
                    loader = "unittest.defaultTestLoader" if manual else "loader"
                    names = ["guide.test_visible"] + (["guide.test_other"] if both else [])
                    self.write("tests/showcase_contract/guide/__init__.py",
                               "import unittest\ndef load_tests(loader, tests, pattern):\n"
                               f"    return {loader}.loadTestsFromNames({names!r})\n")
                    result = self.suite_guard("--run-registered", "showcase")
                    self.assertEqual(result.returncode, int(not both), result.stderr)
                    self.assertEqual(suite.positive_unittest_counts(result.stderr), [2 if both else 1])
                    if not both:
                        self.assertIn("guide.test_other: unittest ran no tests", result.stderr)

    def test_only_checked_successful_subtests_contribute(self) -> None:
        checked = "self.assertEqual(self.countTestCases(), 1)"
        skip = "self.skipTest('optional')"
        for group, folder in (("scripts", "scripts"), ("showcase", "tests/showcase_contract")):
            for first, second, active in ((checked, skip, True), (skip, checked, True),
                                          (skip, skip, False), (checked + "; " + skip, "pass", False)):
                with self.subTest(group=group, first=first, second=second):
                    self.write(f"{folder}/test_cases.py", f"""\
                        import unittest
                        class Mixed(unittest.TestCase):
                            def test_cases(self):
                                with self.subTest(case=1): {first}
                                with self.subTest(case=2): {second}
                        """)
                    result = self.suite_guard("--run-registered", group)
                    self.assertEqual(result.returncode, int(not active), result.stderr)
                    self.assertEqual(suite.positive_unittest_counts(result.stderr), [1])
                    self.assertIn("skipped=", result.stderr)
                    if not active:
                        self.assertIn("test_cases: unittest ran no tests", result.stderr)
            self.write(f"{folder}/test_cases.py", """\
                import unittest
                class Mixed(unittest.TestCase):
                    def test_cases(self):
                        with self.subTest(outer=True):
                            self.assertEqual(self.countTestCases(), 1)
                            with self.subTest(inner=True): pass
                            self.skipTest('outer skipped')
                """)
            nested = self.suite_guard("--run-registered", group)
            self.assertEqual(nested.returncode, 1, nested.stderr)
            self.assertIn("test_cases: unittest ran no tests", nested.stderr)

    def test_skipped_cases_do_not_make_an_idle_module_pass(self) -> None:
        real = "class Real(unittest.TestCase):\n    def test_answer(self): self.assertEqual(self.countTestCases(), 1)\n"
        for group, folder in (("scripts", "scripts"), ("showcase", "tests/showcase_contract")):
            self.write(f"{folder}/test_active.py", "import unittest\n" + real)
            for skip in ('@unittest.skip("not available")', 'def setUp(self): self.skipTest("not available")'):
                for mixed in (False, True):
                    with self.subTest(group=group, skip=skip, mixed=mixed):
                        source = (f"import unittest\nclass Idle(unittest.TestCase):\n    {skip}\n"
                                  "    def test_idle(self): self.fail('should be skipped')\n")
                        self.write(f"{folder}/test_skips.py", source + (real if mixed else ""))
                        result = self.suite_guard("--run-registered", group)
                        self.assertEqual(result.returncode, int(not mixed), result.stderr)
                        self.assertIn("skipped=1", result.stderr)
                        if not mixed:
                            self.assertIn("test_skips: unittest ran no tests", result.stderr)

    def test_node_suites_are_deferred_only_when_node_is_missing(self) -> None:
        self.write("scripts/test_active.py", """\
            import unittest
            class Active(unittest.TestCase):
                def test_answer(self): self.assertEqual(self.countTestCases(), 1)
            """)
        for name in ("test_html_navigation", "test_html_search"):
            self.write(f"scripts/{name}.py", """\
                import unittest
                @unittest.skip("no runner")
                class Browser(unittest.TestCase):
                    def test_script(self): self.fail("skip was ignored")
                """)
        with mock.patch.dict(os.environ, PATH=str(self.root)):
            result = self.suite_guard("--run-registered", "scripts")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("skipped=2", result.stderr)
        for name in ("test_html_navigation", "test_html_search"):
            self.assertIn(f"scripts.{name}: deferred to the Node.js", result.stderr)

        if shutil.which("node"):
            result = self.suite_guard("--run-registered", "scripts")
            self.assertEqual(result.returncode, 1, result.stderr)
            self.assertIn("scripts.test_html_search: unittest ran no tests", result.stderr)

    def test_a_skipped_optional_module_keeps_its_declared_tests(self) -> None:
        """An unavailable toolchain skips a suite; it does not empty it."""
        self.write("scripts/test_optional.py", """\
            import unittest

            class NeedsInput(unittest.TestCase):
                def test_it(self):
                    self.fail("missing toolchain should skip the module")

            def setUpModule():
                raise unittest.SkipTest("no binary here")
            """)
        self.assertEqual(suite.audit(self.root), [])
        self.assertEqual(self.registered_modules(), ["scripts.test_optional"])

    def test_child_document_arguments_require_linux_acceptance(self) -> None:
        (self.root / "docs").mkdir()
        inputs = ("docs/policy.md", "docs/two words=1.md", "docs/absolute.md", "docs/shell input.md")
        if os.name == "nt":
            inputs += ("docs/cmd.md",)
        elif shutil.which("bash"):
            inputs += ("docs/bash.md",)
        inline = "docs/inline.md"
        option_path = "docs/script-option.md"
        self.write("read_option.py", "import sys\nprint(open(sys.argv[2]).read())\n")
        names = (*inputs, inline, option_path, "docs/fixture.md", "docs/message.md")
        for name in names:
            self.write(name, "repository")
        self.write("input.txt", "\n".join(names))
        self.write("scripts/test_child.py", """\
            import os, shlex, subprocess, sys, tempfile, unittest
            from pathlib import Path

            class Child(unittest.TestCase):
                def test_inputs(self):
                    plain, option, absolute, *shell, inline, script, fixture, message = Path('input.txt').read_text().splitlines()
                    command = [sys.executable, 'read_option.py', '-c', script]
                    self.assertEqual(subprocess.check_output(command, text=True).strip(), 'repository')
                    child = f"print(open({inline!r}).read())"
                    self.assertEqual(subprocess.check_output([sys.executable, '-c', child], text=True).strip(),
                                     'repository')
                    def read(arg, cwd=None):
                        code = "import sys; print(open(sys.argv[1].removeprefix('--input=')).read())"
                        return subprocess.check_output([sys.executable, '-c', code, arg], cwd=cwd, text=True).strip()
                    self.assertEqual(read(plain), 'repository')
                    self.assertEqual(read('--input=../' + option, cwd='tests'), 'repository')
                    self.assertEqual(read(Path(absolute).resolve(), cwd=Path('tests').resolve()), 'repository')
                    if os.name == 'nt':
                        # Give cmd the spaced filename as one argument, without a second /c quoting layer.
                        args = [os.environ['COMSPEC'], '/c', 'type', str(Path(shell[0]))]
                        self.assertEqual(subprocess.check_output(args), b'repository')
                        command = 'type ' + str(Path(shell[1]))
                    else:
                        command = 'cat < ' + shlex.quote(shell[0])
                    self.assertEqual(subprocess.check_output(command, shell=True), b'repository')
                    if os.name == 'posix' and len(shell) > 1:
                        body = '# comment \\x5c\\ncat \\x5c\\n' + shlex.quote(shell[1])
                        args = ['bash', '--noprofile', '--norc', '-c', body]
                        self.assertEqual(subprocess.check_output(args), b'repository')
                    with tempfile.TemporaryDirectory() as temporary:
                        local = Path(temporary) / fixture
                        local.parent.mkdir()
                        local.write_text('local')
                        self.assertEqual(read(fixture, cwd=temporary), 'local')
                    code = f"import sys; print('see {message} here', sys.argv[1])"
                    output = subprocess.check_output([sys.executable, '-c', code, 'see ' + message], text=True)
                    self.assertEqual(output.strip(), f'see {message} here see {message}')

            if __name__ == '__main__':
                unittest.main()
            """)
        for command in (("--run-driver", "scripts/test_child.py"), ("--run-registered", "scripts")):
            with self.subTest(command=command):
                inventory = self.write("scripts/inventory.py", "DOC_INPUTS = ('docs/other.md',)")
                missed = self.suite_guard(*command)
                self.assertEqual(missed.returncode, 1, missed.stderr)
                for name in (*inputs, inline, option_path):
                    self.assertIn(f"{name}: missing Linux acceptance", missed.stderr)
                inventory.write_text(f"DOC_INPUTS = {(*inputs, inline, option_path)!r}", encoding="utf-8")
                covered = self.suite_guard(*command)
                self.assertEqual(covered.returncode, 0, covered.stderr)

    @unittest.skipUnless(sys.platform.startswith("linux"), "Linux acceptance input observation")
    def test_child_reads_need_routing_even_without_launch_operands(self) -> None:
        inputs = ("docs/from config.md", "docs/from stdin.md", "docs/from script.md")
        (self.root / "docs").mkdir()
        for name in (*inputs, "docs/unread.md"):
            self.write(name, "required")
        self.write("selection", "\n".join(inputs))
        self.write("scripts/read.py", """\
            from pathlib import Path
            import sys
            selected = sys.stdin.read() or Path('selection').read_text().splitlines()[0]
            print(Path(selected).read_text())
            """)
        self.write("scripts/test_child.py", """\
            import shutil, subprocess, sys, unittest
            from pathlib import Path

            class Child(unittest.TestCase):
                def test_reads(self):
                    _, page, script_page = Path('selection').read_text().splitlines()
                    for payload in ('', page):
                        result = subprocess.run([sys.executable, 'scripts/read.py'], input=payload,
                                                capture_output=True, text=True, check=True)
                        self.assertEqual(result.stdout.strip(), 'required')
                    if shutil.which('node'):
                        program = f"console.log(require('node:fs').readFileSync({script_page!r}, 'utf8'))"
                        result = subprocess.run(['node'], input=program, text=True, capture_output=True, check=True)
                        self.assertEqual(result.stdout.strip(), 'required')
            if __name__ == '__main__':
                unittest.main()
            """)
        expected = inputs if shutil.which("node") else inputs[:2]
        for command in (("--run-driver", "scripts/test_child.py"), ("--run-registered", "scripts")):
            with self.subTest(command=command):
                inventory = self.write("scripts/inventory.py", "DOC_INPUTS = ('docs/other.md',)")
                missed = self.suite_guard(*command)
                self.assertEqual(missed.returncode, 1, missed.stderr)
                for name in expected:
                    self.assertIn(f"{name}: missing Linux acceptance", missed.stderr)
                inventory.write_text(f"DOC_INPUTS = {expected!r}", encoding="utf-8")
                covered = self.suite_guard(*command)
                self.assertEqual(covered.returncode, 0, covered.stderr)
                self.assertFalse(ci_changes.classify_paths(["docs/unread.md"], repo=self.root)["native"])

    @unittest.skipUnless(sys.platform.startswith("linux") and shutil.which("node"), "Linux browser input audit")
    def test_browser_command_checks_the_checkout_not_the_staged_harness(self) -> None:
        (self.root / "docs").mkdir()
        self.write("docs/guide.md", "required")
        self.write("selection", "docs/guide.md")
        inventory = self.write("scripts/inventory.py", "DOC_INPUTS = ('docs/other.md',)")
        with tempfile.TemporaryDirectory() as temporary:
            harness = Path(temporary)
            (harness / "read.mjs").write_text("""
                import {readFileSync} from 'node:fs';
                import {resolve} from 'node:path';
                const project = process.argv[2];
                const guide = readFileSync(resolve(project, 'selection'), 'utf8');
                console.log(readFileSync(resolve(project, guide), 'utf8'));
            """, encoding="utf-8")
            command = [sys.executable, suite.__file__, "--repo", str(self.root), "--run-command",
                       "node", "read.mjs", str(self.root)]
            missed = subprocess.run(command, cwd=harness, capture_output=True, text=True, timeout=20)
            self.assertEqual(missed.stdout.strip(), "required")
            self.assertEqual(missed.returncode, 1, missed.stderr)
            self.assertIn("docs/guide.md: missing Linux acceptance", missed.stderr)
            inventory.write_text("DOC_INPUTS = ('docs/guide.md',)", encoding="utf-8")
            covered = subprocess.run(command, cwd=harness, capture_output=True, text=True, timeout=20)
            self.assertEqual(covered.returncode, 0, covered.stderr)
            self.assertEqual(covered.stdout.strip(), "required")

    @unittest.skipUnless(os.name == "posix", "POSIX shell file tests")
    def test_configured_shell_predicates_must_expose_their_operand(self) -> None:
        (self.root / "docs").mkdir()
        self.write("docs/guide.md", "required")
        self.write("selection", "docs/guide.md\n")
        inventory = self.write("scripts/inventory.py", "DOC_INPUTS = ('docs/other.md',)")
        helper = self.write("scripts/probe.sh", 'read -r page < selection\ntest -f "$page"\n')
        helper.chmod(0o700)
        command = ("--run-registered", "scripts")
        cases = [
            ('read -r page < selection\ntest -f "$page"\n', ["sh", "scripts/probe.sh"], "sh"),
            ('read -r page < selection\ntest -f "./$page"\n', ["sh", "scripts/probe.sh"], "sh"),
            ('read -r page < selection\ntest -f "./""$page"\n', ["sh", "scripts/probe.sh"], "sh"),
            ('read -r page < selection\ntest -f "$pa\\\nge"\n', ["sh", "scripts/probe.sh"], "sh"),
            ('read -r page < selection\n[ ! -a "$page" ] || :\n', ["sh", "scripts/probe.sh"], "sh"),
            ('sh -c \'test -f \'\'\'"$(cat selection)"\n', ["sh", "scripts/probe.sh"], "sh"),
            ('sh -c \'test -f \'"$(cat selection)"\' && :\'\n', ["sh", "scripts/probe.sh"], "sh"),
            ('read -r page < selection\ntest -f ./$page\n', ["sh", "scripts/probe.sh"], "sh"),
            ('page="$(cat selection)"\ntest -f "$page"\n', ["sh", "scripts/probe.sh"], "sh"),
            ('test -f "$(cat selection)"\n', ["sh", "scripts/probe.sh"], "sh"),
            ('test -f "`cat selection`"\n', ["sh", "scripts/probe.sh"], "sh"),
            ('test -f \\\n"$(cat selection)"\n', ["sh", "scripts/probe.sh"], "sh"),
            ('sh -c \'test -f "$(cat selection)"\'\n', ["sh", "scripts/probe.sh"], "sh"),
            ('if sh -c \'test -f "$(cat selection)"\'; then :; fi\n', ["sh", "scripts/probe.sh"], "sh"),
            ('sh -c -- \'test -f "$(cat selection)"\'\n', ["sh", "scripts/probe.sh"], "sh"),
            ('eval \'test -f "$(cat selection)"\'\n', ["sh", "scripts/probe.sh"], "sh"),
            ('read -r page < selection\ntest -f "$page"\n',
             ["sh", "-c", 'test -f "$(cat selection)"'], "sh"),
            ('#!/bin/sh\nread -r page < selection\ntest -f "$page"\n', ["scripts/probe.sh"], "sh"),
            ('read -r page < selection\n[ -n "$page" -a -f "$page" ]\n', ["sh", "scripts/probe.sh"], "sh"),
        ]
        if shutil.which("env"):
            cases.append(('read -r page < selection\ntest -f "$page"\n',
                          ["env", "-u", "UNUSED", "--", "X=1", "sh", "scripts/probe.sh"], "sh"))
        if bash := shutil.which("bash"):
            cases.append(('read -r page < selection\n[[ -n "$page" && -f "$page" ]]\n',
                          [bash, "scripts/probe.sh"], bash))
            cases.append(('read -r page < selection\n[[ -n "$page" &&\n-f "$page" ]]\n',
                          [bash, "scripts/probe.sh"], bash))
            cases.append(('bash -lc \'test -f "$(cat selection)"\'\n', [bash, "scripts/probe.sh"], bash))
            cases.append(('read -r page < selection\ntest -f "$page"\n',
                          [bash, "-o", "pipefail", "-c", 'test -f "$(cat selection)"'], bash))
            cases.append(('read -r page < selection\ntest -f "$page"\n',
                          [bash, "-c", "-o", "pipefail", 'test -f "$(cat selection)"'], bash))
            cases.append(('bash -c -o pipefail \'test -f "$(cat selection)"\'\n',
                          [bash, "scripts/probe.sh"], bash))
            cases.append(('read -r page < selection\ntest -f "$page"\n',
                          [bash, "+o", "errexit", "-c", 'test -f "$(cat selection)"'], bash))
        for body, caller, shell in cases:
            with self.subTest(caller=caller, body=body):
                self.write("scripts/test_probe.py", f"""\
                    import subprocess, unittest

                    class Probe(unittest.TestCase):
                        def test_page(self):
                            self.assertEqual(subprocess.call({caller!r}), 0)
                    """)
                helper.write_text(body, encoding="utf-8")
                subprocess.run([shell, "scripts/probe.sh"], cwd=self.root, check=True)
                missed = self.suite_guard(*command)
                self.assertNotEqual(missed.returncode, 0)
                self.assertIn("unobservable shell file test", missed.stderr)
        helper.write_text('read -r page < selection\n# test -f "$(cat selection)"\n'
                          'echo \'示例: test -f "$(cat selection)"\'\n'
                          'echo "example; test -f $page"\n'
                          'echo "if test -f $page"\n'
                          'msg="if test -f $page"\n'
                          "msg='if test -f $page'\n"
                          '[ -n "$page" -a "$page" = ok ]\n'
                          'echo sh -c \'test -f "$(cat selection)"\'\n'
                          'sh helper.sh -c \'test -f "$(cat selection)"\'\nexit 0\n', encoding="utf-8")
        self.write("helper.sh", "exit 0\n")
        self.write("scripts/test_probe.py", """\
            import subprocess, unittest

            class Probe(unittest.TestCase):
                def test_page(self):
                    self.assertEqual(subprocess.call(["sh", "scripts/probe.sh"]), 0)
            """)
        self.assertEqual(self.suite_guard(*command).returncode, 0)
        helper.write_text('#!/bin/sh\nwork="$(mktemp -d)"\n'
                          'trap \'rm -f "$work/file"; rmdir "$work"\' EXIT\n'
                          'touch "$work/file"\ntest -f "$work/file" && test -f "$1"\n', encoding="utf-8")
        probe_caller = '["env", "-C", "tests", "../scripts/probe.sh", "../" + page]' if shutil.which("env") \
            else '["scripts/probe.sh", page]'
        self.write("scripts/test_probe.py", f"""\
            import subprocess, unittest
            from pathlib import Path

            class Probe(unittest.TestCase):
                def test_page(self):
                    page = Path("selection").read_text().strip()
                    self.assertEqual(subprocess.call({probe_caller}), 0)
            """)
        self.assertIn("docs/guide.md: missing Linux acceptance", self.suite_guard(*command).stderr)
        inventory.write_text("DOC_INPUTS = ('docs/guide.md',)", encoding="utf-8")
        covered = self.suite_guard(*command)
        self.assertEqual(covered.returncode, 0, covered.stderr)
        if shutil.which("env"):
            (self.root / "docs/reference").mkdir(exist_ok=True)
            self.write("docs/reference/guide.md", "required")
            self.write("directory.txt", "docs/reference")
            helper.write_text("#!/bin/sh\ntest -f guide.md\n", encoding="utf-8")
            self.write("scripts/test_probe.py", """\
                import subprocess, unittest
                from pathlib import Path

                class Probe(unittest.TestCase):
                    def test_page(self):
                        folder = Path("directory.txt").read_text().strip()
                        self.assertEqual(subprocess.call(["env", "-C", folder, "../../scripts/probe.sh"]), 0)
                """)
            inventory.write_text("DOC_INPUTS = ('docs/other.md',)", encoding="utf-8")
            no_args = self.suite_guard(*command)
            self.assertEqual(no_args.returncode, 1, no_args.stderr)
            self.assertIn("docs/reference/: missing Linux acceptance", no_args.stderr)
            inventory.write_text("DOC_INPUTS = ('docs/reference/',)", encoding="utf-8")
            self.assertEqual(self.suite_guard(*command).returncode, 0)
            self.write("selection", "../docs/guide.md")
            self.write("scripts/test_probe.py", """\
                import subprocess, unittest
                from pathlib import Path

                class Probe(unittest.TestCase):
                    def test_page(self):
                        page = Path("selection").read_text().strip()
                        self.assertEqual(
                            subprocess.call(["env", "-C", "tests", f"PAGE={page}", "sh", "-c", 'test -f "$PAGE"']),
                            0,
                        )
                """)
            inventory.write_text("DOC_INPUTS = ('docs/other.md',)", encoding="utf-8")
            env_miss = self.suite_guard(*command)
            self.assertEqual(env_miss.returncode, 1, env_miss.stderr)
            self.assertIn("docs/guide.md: missing Linux acceptance", env_miss.stderr)
            inventory.write_text("DOC_INPUTS = ('docs/guide.md',)", encoding="utf-8")
            self.assertEqual(self.suite_guard(*command).returncode, 0)

    def test_restored_environment_is_not_a_child_input(self) -> None:
        (self.root / "docs").mkdir()
        self.write("docs/active.md", "required")
        self.write("docs/ambient.md", "unrelated")
        self.write("selection", "docs/active.md")
        inventory = self.write("scripts/inventory.py", "DOC_INPUTS = ('docs/other.md',)")
        self.write("scripts/driver.py", """\
            import os, subprocess, sys
            from pathlib import Path
            from unittest.mock import patch

            with patch.dict(os.environ, GUIDE=Path("selection").read_text()):
                code = "import os; print(open(os.environ['GUIDE']).read())"
                subprocess.run([sys.executable, "-c", code], check=True)
            for env in (None, dict(os.environ)):
                subprocess.run([sys.executable, "-c", "pass"], env=env, check=True)
            """)
        with mock.patch.dict(os.environ, GUIDE="docs/ambient.md"):
            missed = self.suite_guard("--run-driver", "scripts/driver.py")
            self.assertEqual(missed.stdout.strip(), "required")
            self.assertEqual(missed.returncode, 1, missed.stderr)
            self.assertIn("docs/active.md: missing Linux acceptance", missed.stderr)
            self.assertNotIn("docs/ambient.md", missed.stderr)
            inventory.write_text("DOC_INPUTS = ('docs/active.md',)", encoding="utf-8")
            covered = self.suite_guard("--run-driver", "scripts/driver.py")
            self.assertEqual(covered.returncode, 0, covered.stderr)

    def test_optional_child_inputs_require_routing_before_creation(self) -> None:
        (self.root / "docs").mkdir()
        inputs = ("docs/optional.md", "docs/from env.md", "docs/inherited.md", "docs/from outside.md")
        explicit = inputs[1]
        if os.name == "posix":
            (self.root / "guides").symlink_to(self.root / "docs", target_is_directory=True)
            (self.root / "tests/link").symlink_to(self.root / "tests", target_is_directory=True)
            explicit = "guides/from env.md"
        self.write("input.txt", "\n".join((inputs[0], explicit, *inputs[2:])))
        inventory = self.write("scripts/inventory.py", "DOC_INPUTS = ('docs/other.md',)")
        self.write("scripts/test_optional.py", """\
            import os, subprocess, sys, tempfile, unittest
            from pathlib import Path
            from unittest.mock import patch

            class Optional(unittest.TestCase):
                def test_document(self):
                    path, explicit, inherited, external = Path('input.txt').read_text().splitlines()
                    def check(source, *args, **kwargs):
                        code = "import os,sys; from pathlib import Path; print(Path(" + source + ").is_file())"
                        return subprocess.check_output([sys.executable, '-c', code, *args], text=True,
                                                       **kwargs).strip()
                    direct = check('sys.argv[1]', path)
                    print(direct)
                    key = "os.environ['CHECK_GUIDE']"
                    env = dict(os.environ, CHECK_GUIDE='../' + explicit)
                    cwd = 'tests/link' if os.name == 'posix' else 'tests'
                    self.assertEqual(check(key, cwd=cwd, env=env), direct)
                    with patch.dict(os.environ, CHECK_GUIDE=inherited):
                        self.assertEqual(check(key), direct)
                    with tempfile.TemporaryDirectory(dir=Path.cwd().parent) as temporary:
                        operand = os.path.relpath(external, temporary)
                        self.assertEqual(check(key, env=dict(os.environ, CHECK_GUIDE=operand), cwd=temporary), direct)
                        self.assertEqual(check(key, env=dict(os.environ, CHECK_GUIDE='docs/local.md'),
                                               cwd=temporary), 'False')
            if __name__ == '__main__':
                unittest.main()
            """)
        for command in (("--run-driver", "scripts/test_optional.py"), ("--run-registered", "scripts")):
            for present in (False, True):
                with self.subTest(command=command, present=present):
                    if present:
                        for name in inputs:
                            self.write(name, "required")
                    inventory.write_text("DOC_INPUTS = ('docs/other.md',)", encoding="utf-8")
                    missed = self.suite_guard(*command)
                    self.assertEqual(missed.stdout.strip(), str(present))
                    self.assertEqual(missed.returncode, 1, missed.stderr)
                    for name in inputs:
                        self.assertIn(f"{name}: missing Linux acceptance", missed.stderr)
                    inventory.write_text(f"DOC_INPUTS = {inputs!r}", encoding="utf-8")
                    covered = self.suite_guard(*command)
                    self.assertEqual(covered.returncode, 0, covered.stderr)
                    self.assertFalse(ci_changes.classify_paths(["docs/local.md"], repo=self.root)["native"])
            for name in inputs:
                (self.root / name).unlink()

    def test_child_directory_reads_cover_deleted_and_configured_files(self) -> None:
        (self.root / "docs/guides").mkdir(parents=True)
        page = self.write("docs/guides/policy.md", "required")
        self.write("scripts/inventory.py", "DOC_INPUTS = ('docs/other.md',)")
        self.write("input.txt", "docs/guides")
        driver = self.write("scripts/read.py", """\
            from pathlib import Path
            import subprocess, sys
            selected = Path('input.txt').read_text()
            code = "from pathlib import Path; import sys; print(*(p.read_text() for p in Path(sys.argv[1]).rglob('*.md')))"
            print(subprocess.check_output([sys.executable, '-c', code, selected], text=True).strip())
            """)
        missed = self.suite_guard("--run-driver", "scripts/read.py")
        self.assertEqual(missed.stdout.strip(), "required")
        self.assertEqual(missed.returncode, 1, missed.stderr)
        self.assertIn("docs/guides/: missing Linux acceptance", missed.stderr)
        source = driver.read_text(encoding="utf-8")
        for directory in ("docs/guides", "docs"):
            with self.subTest(directory=directory):
                driver.write_text(source.replace("Path('input.txt').read_text()", repr(directory)), encoding="utf-8")
                covered = self.suite_guard("--run-driver", "scripts/read.py")
                self.assertEqual(covered.returncode, 0, covered.stderr)
                self.assertEqual(covered.stdout.strip(), "required")
                page.unlink()
                for target in ci_changes.tool_inputs(repo=self.root):
                    self.assertTrue(ci_changes.classify_paths([target], repo=self.root)["native"], target)
                self.assertTrue(ci_changes.classify_paths(["docs/guides/policy.md"], repo=self.root)["native"])
                self.assertEqual(ci_changes.classify_paths(["docs/elsewhere.md"], repo=self.root)["native"],
                                 directory == "docs")
                page.write_text("required", encoding="utf-8")

    def test_configured_directory_enumeration_and_child_cwd_require_routing(self) -> None:
        (self.root / "docs/guides").mkdir(parents=True)
        page = self.write("docs/guides/policy.md", "required")
        self.write("input.txt", "docs/guides")
        inventory = self.write("scripts/inventory.py", "DOC_INPUTS = ('docs/other.md',)")
        command = ("--run-driver", "scripts/read.py")
        for read in (
            "print(*os.listdir(selected))",
            "print(*(p.name for p in os.scandir(selected)))",
            "print(*(p.name for p in Path(selected).glob('*.md')))",
            """subprocess.run([sys.executable, '-c', "print(open('policy.md').name)"], cwd=selected, check=True)""",
        ):
            with self.subTest(read=read):
                driver = self.write("scripts/read.py", "from pathlib import Path\nimport os, subprocess, sys\n"
                                    "selected = Path('input.txt').read_text()\n" + read)
                inventory.write_text("DOC_INPUTS = ('docs/other.md',)", encoding="utf-8")
                missed = self.suite_guard(*command)
                self.assertEqual(missed.stdout.strip(), "policy.md")
                self.assertEqual(missed.returncode, 1, missed.stderr)
                self.assertIn("docs/guides/: missing Linux acceptance", missed.stderr)
                inventory.write_text("DOC_INPUTS = ('docs/guides/',)", encoding="utf-8")
                covered = self.suite_guard(*command)
                self.assertEqual(covered.returncode, 0, covered.stderr)
                self.assertEqual(covered.stdout.strip(), "policy.md")
        inventory.write_text("DOC_INPUTS = ('docs/other.md',)", encoding="utf-8")
        driver.write_text(driver.read_text().replace("Path('input.txt').read_text()", "'docs/guides'"),
                          encoding="utf-8")
        covered = self.suite_guard(*command)
        self.assertEqual(covered.returncode, 0, covered.stderr)
        driver.write_text("import subprocess, sys\n"
                          "args = [sys.executable, '-c', \"print(open('policy.md').read())\"]\n"
                          "subprocess.run(args, cwd='docs/guides', check=True)\n", encoding="utf-8")
        aliased = self.suite_guard(*command)
        self.assertEqual(aliased.returncode, 0, aliased.stderr)
        self.assertEqual(aliased.stdout.strip(), "required")
        page.unlink()
        self.assertTrue(ci_changes.classify_paths(["docs/guides/policy.md"], repo=self.root)["native"])
        self.assertFalse(ci_changes.classify_paths(["docs/guides-extra/policy.md"], repo=self.root)["native"])
        self.write("operand.txt", "../policy.md")
        driver.write_text("import subprocess, sys\nfrom pathlib import Path\n"
                          "operand = Path('operand.txt').read_text()\n"
                          "code = 'import sys; from pathlib import Path; print(Path(sys.argv[1]).exists())'\n"
                          "subprocess.run([sys.executable, '-c', code, operand], cwd='docs/guides', check=True)\n",
                          encoding="utf-8")
        self.assertEqual(subprocess.check_output([sys.executable, driver], cwd=self.root, text=True).strip(), "False")
        self.write("docs/policy.md", "new input")
        self.assertEqual(subprocess.check_output([sys.executable, driver], cwd=self.root, text=True).strip(), "True")
        with self.assertRaisesRegex(LookupError, "dynamic documentation read"):
            ci_changes.classify_paths(["docs/policy.md"], repo=self.root)
        page.parent.rmdir()
        inventory.write_text("DOC_INPUTS = ('docs/guides',)", encoding="utf-8")
        driver.write_text("from pathlib import Path\n"
                          "print(list(Path(Path('input.txt').read_text()).glob('*.md')))\n", encoding="utf-8")
        absent = self.suite_guard(*command)
        self.assertEqual(absent.stdout.strip(), "[]")
        self.assertEqual(absent.returncode, 1, absent.stderr)
        self.assertIn("docs/guides/: missing Linux acceptance", absent.stderr)
        inventory.write_text("DOC_INPUTS = ('docs/guides/',)", encoding="utf-8")
        covered = self.suite_guard(*command)
        self.assertEqual(covered.returncode, 0, covered.stderr)

    def test_registered_document_reads_require_linux_acceptance(self) -> None:
        (self.root / "docs").mkdir()
        self.write("docs/policy.md", "required")
        self.write("docs/other.md", "other")
        selected = self.write("input.txt", "docs/policy.md")
        if os.name == "posix":
            (self.root / "alias").symlink_to(self.root, target_is_directory=True)
            (self.root / "guides").symlink_to(self.root / "docs", target_is_directory=True)
            (self.root / "manual").symlink_to(self.root / "docs/policy.md")
        for folder, group in (("scripts", "scripts"), ("tests/showcase_contract", "showcase")):
            with self.subTest(group=group):
                policy = self.write(f"{folder}/test_policy.py", """\
                    import unittest
                    from pathlib import Path
                    import os
                    import tempfile
                    selected = Path('input.txt').read_text(encoding='utf-8')
                    class Policy(unittest.TestCase):
                        def test_input(self):
                            with tempfile.TemporaryDirectory() as temporary:
                                (Path(temporary) / 'docs').mkdir()
                            if os.name == 'posix':
                                os.close(os.open('docs', os.O_RDONLY))
                            self.assertEqual(Path(selected).read_bytes(), b'required')
                            self.assertEqual(Path('docs/other.md').read_bytes(), b'other')
                """)
                inventory = self.write("scripts/inventory.py", "DOC_INPUTS = ('docs/other.md',)")
                missed = self.suite_guard("--run-registered", group)
                self.assertEqual(missed.returncode, 1, missed.stderr)
                self.assertIn("docs/policy.md: missing Linux acceptance", missed.stderr)
                self.assertNotIn("docs/other.md: missing", missed.stderr)
                if os.name == "posix":
                    for spelling in ("alias/docs/policy.md", "guides/policy.md", "manual"):
                        selected.write_text(spelling, encoding="utf-8")
                        aliased = self.suite_guard("--run-registered", group)
                        self.assertEqual(aliased.returncode, 1, aliased.stderr)
                        self.assertIn("docs/policy.md: missing Linux acceptance", aliased.stderr)
                inventory.write_text("DOC_INPUTS = ('docs/other.md', 'docs/policy.md')", encoding="utf-8")
                covered = self.suite_guard("--run-registered", group)
                self.assertEqual(covered.returncode, 0, covered.stderr)
                selected.write_text("docs/policy.md", encoding="utf-8")
                policy.unlink()

    def test_verifying_schema_directory_does_not_consume_all_manuals(self) -> None:
        (self.root / "docs/schema").mkdir(parents=True)
        (self.root / "docs/reference").mkdir()
        self.write("scripts/inventory.py", "DOC_INPUTS = ('docs/other.md',)")
        shutil.copyfile(Path(suite.__file__).with_name("safe_output_root.py"),
                        self.root / "scripts/safe_output_root.py")
        selected = self.write("directory.txt", "docs/schema")
        self.write("scripts/check_input.py", """\
            from pathlib import Path
            from safe_output_root import verify_directory_chain
            verify_directory_chain(Path(Path('directory.txt').read_text()))
            """)
        command = ("--run-driver", "scripts/check_input.py")
        schema = self.suite_guard(*command)
        self.assertEqual(schema.returncode, 0, schema.stderr)
        selected.write_text("docs/reference", encoding="utf-8")
        guide = self.suite_guard(*command)
        self.assertEqual(guide.returncode, 1, guide.stderr)
        self.assertIn("docs/reference/: missing Linux acceptance", guide.stderr)
        selected.write_text("docs", encoding="utf-8")
        root = self.suite_guard(*command)
        self.assertEqual(root.returncode, 1, root.stderr)
        self.assertIn("docs/: missing Linux acceptance", root.stderr)
        selected.write_text("docs/optional", encoding="utf-8")
        self.write("scripts/check_input.py", """\
            from pathlib import Path
            from safe_output_root import verify_directory_chain
            verify_directory_chain(Path(Path('directory.txt').read_text()), allow_missing=True)
            """)
        self.write("scripts/inventory.py", "DOC_INPUTS = ('docs/optional',)")
        missing = self.suite_guard(*command)
        self.assertEqual(missing.returncode, 1, missing.stderr)
        self.assertIn("docs/optional/: missing Linux acceptance", missing.stderr)
        self.write("scripts/inventory.py", "DOC_INPUTS = ('docs/optional/',)")
        optional = self.suite_guard(*command)
        self.assertEqual(optional.returncode, 0, optional.stderr)
        self.assertTrue(ci_changes.classify_paths(["docs/optional/policy.md"], repo=self.root)["native"])
        self.assertFalse(ci_changes.classify_paths(["docs/optional-extra"], repo=self.root)["native"])

    def test_configured_document_metadata_requires_linux_acceptance(self) -> None:
        (self.root / "docs").mkdir()
        self.write("docs/policy.md", "required")
        self.write("input.txt", "docs/policy.md")
        inventory = self.write("scripts/inventory.py", "DOC_INPUTS = ('docs/other.md',)")
        for check in ("self.assertTrue(page.is_file())", "self.assertTrue(os.path.exists(page))",
                      "probe = page.is_file; self.assertTrue(probe())", "self.assertGreater(os.stat(page).st_size, 0)"):
            self.write("scripts/test_policy.py", f"""\
                import os, unittest
                from pathlib import Path

                class Policy(unittest.TestCase):
                    def test_policy(self):
                        page = Path(Path('input.txt').read_text())
                        {check}

                if __name__ == '__main__':
                    unittest.main()
                """)
            for command in (("--run-driver", "scripts/test_policy.py"), ("--run-registered", "scripts")):
                with self.subTest(check=check, command=command):
                    missed = self.suite_guard(*command)
                    self.assertEqual(missed.returncode, 1, missed.stderr)
                    self.assertIn("docs/policy.md: missing Linux acceptance", missed.stderr)
        inventory.write_text("DOC_INPUTS = ('docs/policy.md',)", encoding="utf-8")
        covered = self.suite_guard("--run-registered", "scripts")
        self.assertEqual(covered.returncode, 0, covered.stderr)

    def test_configured_document_cwd_cannot_hide_presence_checks(self) -> None:
        (self.root / "docs/reference").mkdir(parents=True)
        self.write("docs/reference/policy.md", "required")
        selected = self.write("directory.txt", "docs/reference")
        self.write("scripts/check_policy.py", """\
            import contextlib
            from pathlib import Path
            with contextlib.chdir(Path('directory.txt').read_text()):
                assert Path('policy.md').is_file()
            """)
        inventory = self.write("scripts/inventory.py", "DOC_INPUTS = ('docs/other.md',)")
        command = ("--run-driver", "scripts/check_policy.py")
        missed = self.suite_guard(*command)
        self.assertEqual(missed.returncode, 1, missed.stderr)
        self.assertIn("docs/reference/: missing Linux acceptance", missed.stderr)
        inventory.write_text("DOC_INPUTS = ('docs/reference/',)", encoding="utf-8")
        covered = self.suite_guard(*command)
        self.assertEqual(covered.returncode, 0, covered.stderr)
        selected.write_text("scripts", encoding="utf-8")
        self.write("scripts/policy.md", "unrelated")
        inventory.write_text("DOC_INPUTS = ('docs/other.md',)", encoding="utf-8")
        ordinary = self.suite_guard(*command)
        self.assertEqual(ordinary.returncode, 0, ordinary.stderr)

    def test_gate_driver_checks_configured_reads_without_changing_its_command(self) -> None:
        (self.root / "docs").mkdir()
        self.write("docs/policy.md", "required")
        self.write("ordinary.txt", "required")
        selected = self.write("input.txt", "docs/policy.md")
        self.write("scripts/inputs.py", """\
            from pathlib import Path
            selected = Path('input.txt').read_text(encoding='utf-8')
            content = Path(selected).read_bytes()
            """)
        self.write("scripts/test_driver.py", """\
            import sys
            from inputs import content
            if __name__ == '__main__':
                assert content == b'required'
                print(sys.argv)
                raise SystemExit(int(sys.argv[-1]))
            """)
        inventory = self.write("scripts/inventory.py", "DOC_INPUTS = ('docs/other.md',)")
        command = ["scripts/test_driver.py", "--binary", "a b", "--repo", "another", "0"]
        missed = self.suite_guard("--run-driver", *command)
        self.assertEqual(missed.stdout.strip(), repr(command))
        self.assertEqual(missed.returncode, 1, missed.stderr)
        self.assertIn("docs/policy.md: missing Linux acceptance", missed.stderr)
        failed = self.suite_guard("--run-driver", *command[:-1], "17")
        self.assertEqual(failed.returncode, 17, failed.stderr)
        selected.write_text("ordinary.txt", encoding="utf-8")
        ordinary = self.suite_guard("--run-driver", *command)
        self.assertEqual(ordinary.returncode, 0, ordinary.stderr)
        selected.write_text("docs/policy.md", encoding="utf-8")
        inventory.write_text("DOC_INPUTS = ('docs/policy.md',)", encoding="utf-8")
        covered = self.suite_guard("--run-driver", *command)
        self.assertEqual(covered.returncode, 0, covered.stderr)

    def test_gate_drivers_cannot_bypass_document_checks(self) -> None:
        # Check the actual stage commands, not standalone example gates used by
        # collection tests. The runner itself is the sole direct script entry.
        commands = suite.gate_text().replace("\\\n", " ")
        direct = re.findall(
            r'(?m)(?:^|\))[ \t]*(?:\w+=[^\s(]+[ \t]+)*(?:"?\$(?:\{python_cmd\}|python_cmd)"?|python(?:3(?:\.\d+)?)?)'
            r'[ \t]+["\']?(?:\./)?scripts/([\w./-]+\.py)\b', commands)
        self.assertEqual(set(direct) - {"check_test_suite.py"}, set(), "use run_driver for acceptance scripts")

    def test_cli_driver_registration_requires_an_active_gate_command(self) -> None:
        self.write("scripts/test_driver.py", """\
            import sys
            if __name__ == '__main__':
                assert '--binary' in sys.argv
            """)
        self.write("scripts/test_optional.py", """\
            import unittest
            def setUpModule(): raise unittest.SkipTest("CLI binary required")
            class Optional(unittest.TestCase):
                def test_optional(self): self.fail("requires CLI")
            """)
        self.write("scripts/test_live.py", """\
            import unittest
            class Live(unittest.TestCase):
                def test_value(self): self.assertEqual(self.countTestCases(), 1)
            """)
        command = 'run_driver scripts/test_driver.py --binary "$binary"\n'
        optional = 'run_driver scripts/test_optional.py --binary "$binary"\n'
        self.write("scripts/check_cli.sh", "# " + command + optional)
        missing = self.suite_guard("--run-registered", "scripts")
        self.assertIn("scripts.test_driver: unittest collected no tests", missing.stderr)
        for invocation in (optional, "never_called() {\n" + optional + "}\n"):
            with self.subTest(invocation=invocation):
                self.write("scripts/check_cli.sh", command + invocation)
                rejected = self.suite_guard("--run-registered", "scripts")
                self.assertEqual(rejected.returncode, 1, rejected.stderr)
                self.assertIn("scripts.test_optional: module setup skipped all tests", rejected.stderr)

        (self.root / "scripts/test_optional.py").unlink()
        active = self.suite_guard("--run-registered", "scripts")
        self.assertEqual(active.returncode, 0, active.stderr)
        self.assertEqual(suite.positive_unittest_counts(active.stderr), [1])

    def test_deferred_cli_suites_must_run_checks_with_native_inputs(self) -> None:
        self.write("scripts/test_live.py", """\
            import unittest
            class Live(unittest.TestCase):
                def test_value(self): self.assertEqual(self.countTestCases(), 1)
            """)
        for name in ("test_query_mcp", "test_doc_ir_gc"):
            self.write(f"scripts/{name}.py", """\
                import sys, unittest
                def setUpModule():
                    if '--binary' not in sys.argv: raise unittest.SkipTest("missing input")
                class Native(unittest.TestCase):
                    def test_binary(self): self.assertIn('--snapshot', sys.argv)
                if __name__ == '__main__': unittest.main(argv=sys.argv[:1])
                """)
        registered = self.suite_guard("--run-registered", "scripts")
        self.assertEqual(registered.returncode, 0, registered.stderr)
        for name in ("test_query_mcp", "test_doc_ir_gc"):
            self.assertIn(f"scripts.{name}: deferred to the CLI stage", registered.stderr)
            skipped = self.suite_guard("--run-driver", f"scripts/{name}.py")
            self.assertEqual(skipped.returncode, 1, skipped.stderr)
            self.assertIn("CLI suite ran no successful checks", skipped.stderr)

        shell = usable_shell()
        if not shell or Path(shell).stem != "bash":
            return
        for enabled in ("neither", "query", "failed", "both"):
            with self.subTest(enabled=enabled):
                result = subprocess.run([shell, "-c", textwrap.dedent("""\
                    set -euo pipefail
                    repo_root=$1 python_cmd=$2
                    source "$repo_root/scripts/check_cli.sh"
                    run_driver() {
                        "$python_cmd" "$repo_root/scripts/check_test_suite.py" --repo "$PWD" --run-driver "$@"
                    }
                    completed_cli_suites=()
                    run_gc() {
                        run_cli_suite scripts/test_doc_ir_gc.py --binary main --snapshot basic
                    }
                    if [[ "$3" != neither ]]; then
                        run_cli_suite scripts/test_query_mcp.py --binary main --snapshot site
                    fi
                    if [[ "$3" == failed ]]; then
                        run_cli_suite scripts/test_doc_ir_gc.py --binary main || echo "driver failed"
                    fi
                    if [[ "$3" == both ]]; then run_gc; fi
                    verify_cli_suites
                    """), "cli", str(suite.ROOT), sys.executable, enabled],
                    cwd=self.root, capture_output=True, text=True, timeout=20)
                self.assertEqual(result.returncode, int(enabled != "both"), result.stderr)
                if enabled == "both":
                    self.assertEqual(suite.positive_unittest_counts(result.stderr), [1, 1])
                else:
                    self.assertIn("CLI stage did not run: scripts/test_doc_ir_gc.py", result.stderr)
                    self.assertEqual("scripts/test_query_mcp.py" in result.stderr, enabled == "neither")
                    if enabled == "failed":
                        self.assertIn("AssertionError", result.stderr)
                        self.assertIn("driver failed", result.stdout)

    def test_smoke_audits_both_drivers_but_not_worktree_identity_hashes(self) -> None:
        shell = usable_shell()
        if not shell or Path(shell).stem != "bash":
            self.skipTest("check.sh needs Bash")
        (self.root / "docs").mkdir()
        self.write("docs/guide.md", "guide")
        self.write("docs/policy.md", "policy")
        self.write("docs/prose.md", "prose")
        self.write("guide.txt", "docs/guide.md")
        self.write("policy.txt", "docs/policy.md")
        self.write("scripts/check_heap_guide.py", """\
            from pathlib import Path
            assert Path(Path('guide.txt').read_text()).read_bytes() == b'guide'
            raise SystemExit(0)
            """)
        self.write("scripts/real_repository_smoke.py", """\
            import hashlib
            from pathlib import Path
            from worktree_identity import HeadEntry, verify_working_files
            policy = Path(Path('policy.txt').read_text())
            entries = {}
            for name in ('guide', 'policy', 'prose'):
                data = name.encode()
                digest = hashlib.sha1(b'blob %d\\0' % len(data) + data, usedforsecurity=False)
                entries[(policy.parent / (name + '.md')).as_posix()] = HeadEntry('100644', 'blob', digest.hexdigest())
            verify_working_files(Path.cwd(), Path.cwd() / policy.parent, entries)
            assert policy.read_bytes() == b'policy'
            """)
        for script in ("worktree_identity.py", "safe_output_root.py"):
            shutil.copyfile(suite.ROOT / "scripts" / script, self.root / "scripts" / script)
        for inputs, missing in ((("docs/other.md",), "guide"), (("docs/guide.md",), "policy"),
                                (("docs/guide.md", "docs/policy.md"), None)):
            with self.subTest(inputs=inputs):
                self.write("scripts/inventory.py", f"DOC_INPUTS = {inputs!r}")
                result = subprocess.run(
                    [shell, str(suite.ROOT / "scripts/check.sh"), "--inner", "smoke", "--repo", str(self.root)],
                    cwd=self.root, capture_output=True, text=True, timeout=20,
                    env=dict(os.environ, CJDOC_PYTHON=sys.executable, CJDOC_STDX_DIGEST="bound",
                             CJDOC_STDX_PATH=str(self.root)),
                )
                self.assertEqual(result.returncode, int(missing is not None), result.stderr)
                if missing:
                    self.assertIn(f"docs/{missing}.md: missing Linux acceptance", result.stderr)
                self.assertNotIn("docs/prose.md: missing", result.stderr)

    def test_the_collected_list_excludes_assertion_free_and_preflight_modules(self) -> None:
        self.write("scripts/test_real.py", """\
            import unittest

            class Real(unittest.TestCase):
                def test_it(self):
                    self.assertEqual(self.countTestCases(), 1)
            """)
        self.write("scripts/test_empty.py", "\"\"\"Nothing here.\"\"\"\n")
        self.write("scripts/test_install_cangjie_sdk.py", """\
            import unittest

            class Installer(unittest.TestCase):
                def test_it(self):
                    self.assertEqual(self.countTestCases(), 1)
            """)
        self.assertEqual(self.registered_modules(), ["scripts.test_real"])

    def test_only_literal_operands_cannot_supply_a_module_contribution(self) -> None:
        checks = {
            "computed": "self.assertTrue(True); self.assertEqual(self.countTestCases(), 1)",
            "bare": "answer = self.countTestCases(); assert answer == 1",
            "variable": "answer = bool(self.countTestCases()); self.assertTrue(answer)",
            "module_input": "self.assertTrue(READY)",
            "active_or": "self.assertTrue(False or self.countTestCases())",
            "active_and": "self.assertTrue(READY and self.countTestCases())",
            "active_choice": "self.assertEqual(self.countTestCases() if READY else 2, 1)",
            "module_reassigned": "self.assertTrue(READY)",
            "local_shadow": "READY = bool(self.countTestCases()); self.assertTrue(READY)",
            "module_attribute": "self.assertIsNotNone(unittest.TestCase)",
            "separate": "left = self.countTestCases(); right = 1; self.assertEqual(left, right)",
            "reassigned": "value = 0; value = self.countTestCases(); self.assertEqual(value, 1)",
            "alias_rebound": "x = object(); y = x; x = object(); self.assertIsNot(x, y)",
            "non_reflexive": "x = parse(); self.assertNotEqual(x, x)",
            "non_reflexive_bare": "x = parse(); assert x != x",
            "non_reflexive_order": "x = parse(); self.assertFalse(x <= x)",
            "non_reflexive_negated": "x = parse(); assert not (x >= x)",
            "non_reflexive_result": "x = parse(); self.assertEqual(x <= x, False)",
            "non_reflexive_bool": "x = parse(); self.assertEqual(bool(x <= x), False)",
            "non_reflexive_int": "x = parse(); self.assertEqual(int(x >= x), 0)",
            "negative_pair": "x = parse(); self.assertTrue(False == bool(x <= x))",
            "independent": "x = self.countTestCases(); y = self.countTestCases(); self.assertEqual(x, y)",
            "builtin_input": "self.assertEqual(sum([self.countTestCases(), 1]), 2)",
            "packed_input": "self.assertEqual(*(self.countTestCases(), 1))",
            "keyword_input": "self.assertEqual(**{'first': self.countTestCases(), 'second': 1})",
            "changed_dict": "data = {'ok': False}; data.update(ok=bool(self.countTestCases())); self.assertTrue(data['ok'])",
            "changed_alias": "x = []; y = x; y.append(self.countTestCases()); self.assertTrue(y)",
            "distinct_slots": "data = [self.countTestCases(), 1]; self.assertEqual(data[0], data[1])",
            "actual_slot": "data = {'status': self.countTestCases()}; self.assertEqual(data['status'], 1)",
            "changing_item": "data = Reader(); self.assertEqual(data[0], data[0])",
            "member_input": "x = self.countTestCases(); self.assertIn(x, (1, 2))",
            "member_rebound": "x = object(); seen = [x]; x = object(); self.assertNotIn(x, seen)",
            "member_cell": "seen = [sample]; sample = lambda: sample; self.assertNotIn(sample, seen)",
            "member_nonlocal": ("\n        def change():\n            nonlocal sample\n            sample = object()"
                                "\n        seen = [sample]; change(); self.assertNotIn(sample, seen)"),
            "member_loop": ("\n        for i in range(2):\n            x = object()"
                            "\n            if not i: seen = [x]\n        self.assertNotIn(x, seen)"),
            "cell_loop": ("\n        for i in range(2):\n            x = lambda: x"
                          "\n            if not i: seen = [x]\n        self.assertNotIn(x, seen)"),
            "revisited_member": ("\n        x = object(); seen = [x]\n        for i in range(2):"
                                 "\n            if i: self.assertNotIn(x, seen)\n            x = object()"),
            "member_value": "x = self.countTestCases(); self.assertIn(x, {1: x})",
            "child_status": "result = subprocess.run(command); self.assertEqual(result.returncode, 13)",
            "child_order": "status = subprocess.run(command).returncode; self.assertGreaterEqual(status, 1)",
            "child_length": "result = subprocess.run(command, capture_output=True); self.assertEqual(len(result.stdout), 0)",
            "global_pair_input": "self.assertEqual(*ARGS)",
            "repeated_call": "values = iter([1, 1]); self.assertEqual(next(values), next(values))",
            "shadowed": "int = iter([1, 1]).__next__; self.assertEqual(int(), int())",
            "module_shadow": "self.assertEqual(int('1'), int('1'))",
            "global_shadow": "global int; int = iter([1, 1]).__next__; self.assertEqual(int(), int())",
            "global_input": "global READY; READY = bool(self.countTestCases()); self.assertTrue(READY)",
            "conditional": "result = bool(self.countTestCases()); self.assertTrue(result or False)",
            "imported": "self.assertTrue(__name__ != '__main__' and self.countTestCases())",
            "helper": "self.compare(self.countTestCases())",
            "call": "self.assertFalse(bool(unittest.TestSuite().countTestCases()))",
        }
        placeholders = {
            "true": "self.assertTrue(True)",
            "false": "self.assertFalse(False)",
            "named_literal": "answer = True; self.assertTrue(answer)",
            "module_literal": "self.assertTrue(READY)",
            "inactive_or": "self.assertTrue(True or self.fail())",
            "inactive_and": "self.assertFalse(False and self.fail())",
            "inactive_named": "ready = True; self.assertTrue(ready or self.fail())",
            "inactive_choice": "self.assertEqual(1 if READY else self.fail(), 1)",
            "guaranteed_true": "result = bool(0); self.assertTrue(result or True)",
            "guaranteed_false": "result = bool(1); self.assertFalse(result and False)",
            "guaranteed_nested": "result = bool(0); self.assertFalse(not (result or READY))",
            "module_bare": "assert READY, str(self)",
            "module_message": "self.assertEqual(READY, True, msg=str(self))",
            "named_pair": "value = 1; self.assertEqual(value, value)",
            "named_inputs": "result = int('1'); self.assertEqual(result, result, str(self))",
            "named_identity": "value = object(); self.assertIs(value, value)",
            "alias_identity": "actual = object(); alias = actual; self.assertIs(actual, alias)",
            "alias_assigned": "actual = alias = object(); self.assertIs(actual, alias)",
            "named_conversion": "x = int('2a', 16); self.assertEqual(x, 42)",
            "named_boolean": "x = bool(int('0')); self.assertFalse(x)",
            "alias_chain": "x = object(); y = x; z = y; assert z is x",
            "alias_branch": "\n        x = object()\n        if self.countTestCases():\n            y = x; self.assertIs(x, y)",
            "alias_truth": "x = object(); y = x; self.assertFalse(x is not y)",
            "fixed_conversion": "self.assertFalse(bool(0))",
            "fixed_nested": "self.assertEqual(int('2a', 16), 42)",
            "fixed_bare": "assert sum([1, 2]) == 3",
            "packed": "self.assertEqual(*(42, 42))",
            "packed_list": "self.assertEqual(42, *[42, str(self)])",
            "packed_named": "args = (42, 42); self.assertEqual(*args)",
            "packed_keywords": "self.assertEqual(**{'first': 42, 'second': 42, 'msg': str(self)})",
            "packed_mapping": "args = {'first': 42, 'second': 42}; self.assertEqual(**args)",
            "assigned_dict": "actual = {'ok': True}; self.assertEqual(actual, {'ok': True})",
            "assigned_list": "actual = [True]; self.assertTrue(actual[0])",
            "immutable_alias": "x = (1,); y = x; self.assertEqual(y + y, (1, 1))",
            "same_item": "data = {'status': self.countTestCases()}; self.assertEqual(data['status'], data['status'])",
            "same_index": "data = [self.countTestCases()]; assert data[0] == data[0]",
            "self_member": "x = self.countTestCases(); self.assertIn(x, (x,))",
            "alias_member": "x = self.countTestCases(); y = x; choices = [0, y]; assert x in choices",
            "current_member": "x = None; x = object(); seen = [x]; self.assertIn(x, seen)",
            "current_cell": "sample = lambda: sample; seen = [sample]; self.assertIn(sample, seen)",
            "after_loop": "\n        for _ in range(2): x = object()\n        seen = [x]; self.assertIn(x, seen)",
            "after_check": "x = object(); seen = [x]; self.assertIn(x, seen); x = None",
            "self_key": "x = self.countTestCases(); self.assertFalse(x not in {x: True})",
            "self_field": "result = subprocess.run(command); self.assertEqual(result.returncode, result.returncode)",
            "self_order": "status = subprocess.run(command).returncode; self.assertGreaterEqual(status, status)",
            "self_order_bare": "x = self.countTestCases(); assert x <= x",
            "self_order_result": "x = self.countTestCases(); self.assertEqual(x <= x, True)",
            "self_order_negative": "x = self.countTestCases(); self.assertFalse(not (x >= x))",
            "self_order_bool": "x = self.countTestCases(); self.assertEqual(bool(x >= x), True)",
            "self_order_pair": "x = self.countTestCases(); self.assertTrue(bool(x <= x) == True)",
            "self_order_int": "x = self.countTestCases(); assert 0 != int(x >= x)",
            "self_length": ("result = subprocess.run(command, capture_output=True); "
                            "self.assertEqual(len(result.stdout), len(result.stdout))"),
            "global_pair": "self.assertEqual(*ARGS)",
            "alias_field": "result = subprocess.run(command); other = result; assert other.stdout == result.stdout",
            "repeated_conversion": "self.assertEqual(int('1'), int('1'))",
            "repeated_bare": "assert sum([1, 2]) == sum([1, 2])",
            "repeated_nested": "self.assertTrue(str(int('1')) == str(int('1')))",
            "named_truth": "result = int('1'); self.assertTrue(result == result)",
            "named_bare": "value = int('1'); assert value == value",
            "equal": "self.assertEqual(42, 42)",
            "folded": "self.assertEqual(2 + 3, 5)",
            "compound": "self.assertTrue(2 + 3 == 5, str(self))",
            "container": "self.assertEqual([2 + 3], [5])",
            "bare_folded": "assert 2 + 3 == 5, str(self)",
            "bare_literal": "assert 'same' == 'same'",
            "message": "self.assertTrue(1, str(self))",
            "keywords": "self.assertEqual(\n            second=42, msg=str(self), first=42)",
            "string": "label = '例'; self.assertEqual('same', 'same')",
            "alias": "check = self.assertIsNone; check(None)",
        }

        # Keep identical test bodies at the same location across distinct modules.
        child = "import subprocess, sys\ncommand = [sys.executable, '-c', 'raise SystemExit(13)']"
        declarations = {
            "child_status": child, "self_field": child, "alias_field": child,
            "child_order": child, "self_order": child, "child_length": child, "self_length": child,
            "global_pair": "ARGS = (42, 42)",
            "global_pair_input": "ARGS = (unittest.TestCase().countTestCases(), 1)",
            "module_input": "READY = bool(unittest.TestLoader().testMethodPrefix)",
            "global_input": "READY = False",
            "non_reflexive": "def parse(): return float('nan')",
            "non_reflexive_bare": "def parse(): return float('nan')",
            "non_reflexive_order": "def parse(): return float('nan')",
            "non_reflexive_negated": "def parse(): return float('nan')",
            "non_reflexive_result": "def parse(): return float('nan')",
            "non_reflexive_bool": "def parse(): return float('nan')",
            "non_reflexive_int": "def parse(): return float('nan')",
            "negative_pair": "def parse(): return float('nan')",
            "changing_item": "class Reader:\n    values = iter([1, 1])\n    def __getitem__(self, key): return next(self.values)",
            "repeated_conversion": "N = int('1')",
            "module_reassigned": "READY = False; READY = bool(unittest.TestLoader().testMethodPrefix)",
            "module_attribute": "TestCase = None",
            "module_shadow": "values = iter([1, 1])\ndef int(value): return next(values)",
        }

        def write_case(folder, name, body):
            self.write(f"{folder}/test_{name}.py",
                       f"import unittest\n{declarations.get(name, 'READY = True')}\n"
                       "class Example(unittest.TestCase):\n"
                       "    def compare(self, value): self.assertEqual(value, 1)\n"
                       f"    def test_one(self, sample=None): {body}\n")

        for folder, group in (("scripts", "scripts"), ("tests/showcase_contract", "showcase")):
            with self.subTest(group=group):
                for name, body in checks.items():
                    write_case(folder, name, body)
                result = self.suite_guard("--run-registered", group)
                self.assertEqual(result.returncode, 0, result.stderr)

                for name, body in placeholders.items():
                    write_case(folder, name, body)
                if group == "scripts":
                    self.assertEqual(self.registered_modules(), [f"scripts.test_{name}" for name in sorted(checks)])
                result = self.suite_guard("--run-registered", group)
                self.assertEqual(result.returncode, 1, result.stderr)
                self.assertEqual(suite.positive_unittest_counts(result.stderr), [len(checks) + len(placeholders)])
                for name in placeholders:
                    self.assertIn(f"test_{name}: unittest ran no tests", result.stderr)

                write_case(folder, "failure", "self.assertEqual(41, 42, 'mismatch')")
                result = self.suite_guard("--run-registered", group)
                self.assertEqual(result.returncode, 1, result.stderr)
                self.assertIn("AssertionError: 41 != 42 : mismatch", result.stderr)

    def test_fixture_guards_do_not_credit_an_empty_test_body(self) -> None:
        for folder, group in (("scripts", "scripts"), ("tests/showcase_contract", "showcase")):
            for hook in ("setUp", "tearDown", "asyncSetUp", "asyncTearDown"):
                prefix = "async " if hook.startswith("async") else ""
                base = "IsolatedAsyncioTestCase" if prefix else "TestCase"
                for active in (False, True):
                    with self.subTest(group=group, hook=hook, active=active):
                        self.write(f"{folder}/test_fixture.py", f"""\
                            import unittest
                            from pathlib import Path
                            class Example(unittest.{base}):
                                {prefix}def {hook}(self):
                                    if not Path(__file__).is_file(): raise FileNotFoundError('fixture')
                                    self.assertTrue(Path(__file__).is_file())
                                {prefix}def test_one(self):
                                    {"self.assertEqual(self.countTestCases(), 1)" if active else "pass"}
                        """)
                        result = self.suite_guard("--run-registered", group)
                        self.assertEqual(result.returncode, int(not active), result.stderr)
                        self.assertEqual(suite.positive_unittest_counts(result.stderr), [1])
                        if not active:
                            self.assertIn("test_fixture: unittest ran no tests", result.stderr)

    def test_conditional_failure_counts_only_an_executed_mismatch_check(self) -> None:
        for folder, group in (("scripts", "scripts"), ("tests/showcase_contract", "showcase")):
            for body, listed, diagnostic in (
                ("if actual != expected: self.fail('wrong result')", True, ""),
                ("if actual == expected: self.fail('wrong result')", True, "AssertionError: wrong result"),
                ("if actual != expected: print('wrong result')", False, "unittest ran no tests"),
                ("if actual == expected: print('ok')", False, "unittest ran no tests"),
                ("if 2 + 3 != 5: self.fail('wrong result')", False, "unittest ran no tests"),
                ("if actual < 0:\n    if actual != expected: self.fail('wrong result')", True, "unittest ran no tests"),
                ("other = Other()\nif actual != expected: other.fail('wrong result')", False, "unittest ran no tests"),
            ):
                with self.subTest(group=group, body=body):
                    method = textwrap.indent(body, " " * 32)
                    self.write(f"{folder}/test_result.py", f"""\
                        import unittest
                        class Other:
                            def fail(self, message): print(message)
                        class Example(unittest.TestCase):
                            def test_one(self):
                                actual, expected = int("2a", 16), 42
{method}
                        """)
                    if group == "scripts":
                        self.assertEqual(self.registered_modules(), ["scripts.test_result"] if listed else [])
                    result = self.suite_guard("--run-registered", group)
                    self.assertEqual(result.returncode, int(bool(diagnostic)), result.stderr)
                    self.assertEqual(suite.positive_unittest_counts(result.stderr), [1])
                    if diagnostic:
                        self.assertIn(diagnostic, result.stderr)

    def test_expected_failure_requires_an_executed_check(self) -> None:
        checks = {
            "completed": "self.assertEqual(self.countTestCases(), 1); self.fail('later')",
            "value": "self.assertEqual(self.countTestCases(), 0)",
            "bare": "assert self.countTestCases() == 0, str(self)",
            "guard": "if self.countTestCases() != 0: self.fail('bad')",
            "raise": "if self.countTestCases() != 0: raise AssertionError('bad')",
            "helper": "self.compare(self.countTestCases())",
            "context": "with self.assertRaises(ValueError): int('42')",
            "mock": "Mock().assert_called_once()",
        }
        placeholders = {
            "direct": "raise AssertionError('TODO')",
            "fail": "self.fail('TODO')",
            "false": "assert False",
            "literal": "self.assertTrue(False, str(self))",
            "delegated": "self.assertEqual('a', 'b')",
            "constant": "if 2 + 3 != 4: self.fail('bad')",
            "nested": "self.placeholder()",
        }
        for folder, group in (("scripts", "scripts"), ("tests/showcase_contract", "showcase")):
            def write_case(name, body):
                self.write(f"{folder}/test_{name}.py",
                           "import unittest\nfrom unittest.mock import Mock\n"
                           "class Example(unittest.TestCase):\n"
                           "    def compare(self, value): self.assertEqual(value, 41)\n"
                           "    def placeholder(self): self.fail('TODO')\n"
                           "    @unittest.expectedFailure\n"
                           "    def test_one(self):\n" + textwrap.indent(body, " " * 8))

            with self.subTest(group=group):
                for name, body in checks.items():
                    write_case(name, body)
                result = self.suite_guard("--run-registered", group)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertIn(f"expected failures={len(checks)}", result.stderr)

                for name, body in placeholders.items():
                    write_case(name, body)
                write_case("untaken", "if int('0'): self.compare(42)\nself.fail('TODO')")
                if group == "scripts":
                    self.assertEqual(self.registered_modules(),
                                     [f"scripts.test_{name}" for name in sorted([*checks, "untaken"])])
                result = self.suite_guard("--run-registered", group)
                self.assertEqual(result.returncode, 1, result.stderr)
                self.assertIn(f"expected failures={len(checks) + len(placeholders) + 1}", result.stderr)
                for name in (*placeholders, "untaken"):
                    self.assertIn(f"test_{name}: unittest ran no tests", result.stderr)

    def test_placeholder_methods_cannot_supply_a_module_contribution(self) -> None:
        for folder, group in (("scripts", "scripts"), ("tests/showcase_contract", "showcase")):
            self.write(f"{folder}/support.py", """\
                import unittest
                def check(value): unittest.TestCase().assertEqual(value, 42)
                def expect(case, value): case.assertEqual(value, 42)
                def compare_value(value): assert value == 42
                def empty(): pass
                """)
            for prefix, body, active in (
                ("", "pass", False), ("", "...", False), ("", "'not implemented'", False),
                ("", "return None", False), ("", "self.fixture = None", False), ("", "unused = []", False),
                ("", "print('not implemented')", False), ("", "self.fixture = dict()", False),
                ("", "logging.info('not implemented')", False), ("", "empty()", False),
                ("", "def deferred(): check(answer())", False), ("", "print(self.assertEqual)", False),
                ("", "def local(): check(answer())\nlocal()", True),
                ("", "local = lambda: self.assertEqual(answer(), 42)\nlocal()", True),
                ("", "def local(): check(answer())\nlocal = empty\nlocal()", False),
                ("", "local = lambda: check(answer())\ndef clear(): nonlocal local; local = empty\nclear()\nlocal()", False),
                ("", "local = lambda: check(answer())\ndef shadow(): local = empty\nshadow()\nlocal()", True),
                ("async ", "self.fixture = 1", False), ("async ", "pass", False),
                ("async ", "await idle()", False), ("", "assert answer() == 42", True),
                ("", "if answer() != 42: raise AssertionError", True),
                ("", "if answer() != 42: raise ValueError('wrong answer')", True),
                ("", "self.assertEqual(answer(), 42)", True), ("", "check(answer())", True),
                ("", "expect(self, answer())", True), ("", "expect(value=answer(), case=self)", True),
                ("", "verify = self.assertEqual; verify(answer(), 42)", True),
                ("", "self.compare(answer())", True), ("async ", "check(answer())", True),
                ("async ", "await compare()", True),
                ("", "try: raise NotImplementedError\nexcept NotImplementedError: pass", False),
                ("", "self.assertRaises(ValueError)", False),
                ("", "with self.assertRaises(ValueError): int('bad')", True),
                ("", "self.assertRaises(ValueError, int, 'bad')", True),
                ("", "self.addCleanup(self.assertEqual, answer(), 42)", True),
                ("", "self.addCleanup(compare_value, answer())", True),
                ("", "self.addCleanup(empty)", False),
                ("async ", "self.addAsyncCleanup(compare)", True),
            ):
                with self.subTest(group=group, prefix=prefix, body=body):
                    base = "IsolatedAsyncioTestCase" if prefix else "TestCase"
                    method = textwrap.indent(body, " " * 32)
                    self.write(f"{folder}/test_placeholder.py", f"""\
                        import logging, unittest
                        from support import check, compare_value, empty, expect
                        def answer(): return int("2a", 16)
                        async def idle(): empty()
                        async def compare(): check(answer())
                        class Placeholder(unittest.{base}):
                            def compare(self, value): self.assertEqual(value, 42)
                            {prefix}def test_one(self):
{method}
                        """)
                    if group == "scripts":
                        self.assertEqual(self.registered_modules(), ["scripts.test_placeholder"] if active else [])
                    result = self.suite_guard("--run-registered", group)
                    self.assertEqual(result.returncode, int(not active), result.stderr)
                    self.assertEqual(suite.positive_unittest_counts(result.stderr), [1])
                    if not active:
                        self.assertIn("test_placeholder: unittest ran no tests", result.stderr)

            # Identical inventory, different executed paths. The marker also
            # distinguishes collection from an extra execution of the case.
            marker = self.root / "calls"
            for body in ("self.assertEqual(answer(), 42)", "assert answer() == 42",
                         "if answer() != 42: raise AssertionError('wrong answer')",
                         "self.addCleanup(self.assertEqual, answer(), 42)", "check(answer())"):
                with self.subTest(group=group, conditional=body):
                    self.write(f"{folder}/test_placeholder.py", f"""\
                        import os, unittest
                        from support import check
                        def answer(): return int("2a", 16)
                        class Conditional(unittest.TestCase):
                            def test_one(self):
                                with open("calls", "a") as stream: stream.write("x")
                                if os.environ["RUN_CHECK"] == "yes":
                                    {body}
                        """)
                    marker.unlink(missing_ok=True)
                    if group == "scripts":
                        self.assertEqual(self.registered_modules(), ["scripts.test_placeholder"])
                        self.assertFalse(marker.exists())
                    for enabled, expected in (("no", 1), ("yes", 0)):
                        with mock.patch.dict(os.environ, RUN_CHECK=enabled):
                            result = self.suite_guard("--run-registered", group)
                        self.assertEqual(result.returncode, expected, result.stderr)
                        self.assertEqual(suite.positive_unittest_counts(result.stderr), [1])
                        if expected:
                            self.assertIn("test_placeholder: unittest ran no tests", result.stderr)
                    self.assertEqual(marker.read_text(), "xx")

    def test_mock_checks_require_an_executed_standard_assertion(self) -> None:
        for folder, group in (("scripts", "scripts"), ("tests/showcase_contract", "showcase")):
            for name, body in (
                ("called", "item = Mock(); item(42); item.assert_called_once_with(42)"),
                ("magic", "from unittest import mock; item = mock.MagicMock(); "
                          "sorted([], key=item); item.assert_not_called()"),
                ("awaited", "from unittest.mock import AsyncMock; item = AsyncMock(); "
                            "await item(42); item.assert_awaited_once_with(42)"),
            ):
                self.write(f"{folder}/test_{name}.py", f"""\
                    import unittest
                    from unittest.mock import Mock
                    class Calls(unittest.IsolatedAsyncioTestCase):
                        async def test_calls(self): {body}
                    """)
            with self.subTest(group=group):
                result = self.suite_guard("--run-registered", group)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(suite.positive_unittest_counts(result.stderr), [3])
                for name, body in (
                    ("fake", "Imitation().assert_called_once_with(42)"),
                    ("unused", "check = Mock().assert_not_called"),
                    ("disabled", "item = Mock(); sorted([], key=item); self.enabled and item.assert_not_called()"),
                    ("fresh", "from unittest import mock; mock.MagicMock().assert_not_called()"),
                    ("fresh_named", "item = Mock(); item.assert_not_called()"),
                    ("fresh_async", "from unittest.mock import AsyncMock as Callback; Callback().assert_not_awaited()"),
                    ("caught", "self.ignore_failure(Mock().assert_called)"),
                ):
                    self.write(f"{folder}/test_{name}.py", f"""\
                        import unittest
                        from unittest.mock import Mock
                        class Imitation:
                            def assert_called_once_with(self, value): pass
                        class Idle(unittest.TestCase):
                            enabled = False
                            def ignore_failure(self, check):
                                try: check()
                                except AssertionError: pass
                            def test_idle(self): {body}
                        """)
                if group == "scripts":
                    self.assertEqual(self.registered_modules(), [
                        "scripts.test_awaited", "scripts.test_called", "scripts.test_caught",
                        "scripts.test_disabled", "scripts.test_magic",
                    ])
                result = self.suite_guard("--run-registered", group)
                self.assertEqual(result.returncode, 1, result.stderr)
                self.assertEqual(suite.positive_unittest_counts(result.stderr), [10])
                for name in ("fake", "unused", "disabled", "caught", "fresh", "fresh_named", "fresh_async"):
                    self.assertIn(f"test_{name}: unittest ran no tests", result.stderr)

    def test_doctest_requires_a_matched_nonempty_expectation(self) -> None:
        for folder, group in (("scripts", "scripts"), ("tests/showcase_contract", "showcase")):
            for example, options, listed, diagnostic in (
                (">>> 6 * 7\n42", "", True, ""),
                (">>> 6 * 7\n41", "", True, "Failed example:"),
                ("No examples.", "", False, "unittest collected no tests"),
                (">>> value = 42", "", False, "unittest ran no tests"),
                (">>> 6 * 7  # doctest: +SKIP\n42", "", False, "unittest ran no tests"),
                (">>> 6 * 7\n42", "setUp=lambda test: test.examples.clear()", True, "unittest ran no tests"),
            ):
                with self.subTest(group=group, example=example, options=options):
                    self.write(f"{folder}/test_examples.py", f"""\
                        {example!r}
                        import doctest
                        def load_tests(loader, tests, pattern):
                            return doctest.DocTestSuite({options})
                        """)
                    if group == "scripts":
                        self.assertEqual(self.registered_modules(), ["scripts.test_examples"] if listed else [])
                    result = self.suite_guard("--run-registered", group)
                    self.assertEqual(result.returncode, int(bool(diagnostic)), result.stderr)
                    if diagnostic:
                        self.assertIn(diagnostic, result.stderr)
                    if diagnostic != "unittest collected no tests":
                        self.assertEqual(suite.positive_unittest_counts(result.stderr), [1])

    def test_suspended_bodies_cannot_supply_a_module_contribution(self) -> None:
        for folder, group in (("scripts", "scripts"), ("tests/showcase_contract", "showcase")):
            for base, method in (
                ("TestCase", "def test_one(self): self.fail('not run'); yield"),
                ("TestCase", "async def test_one(self): self.fail('not awaited')"),
                ("IsolatedAsyncioTestCase", "async def test_one(self): self.fail('not run'); yield"),
            ):
                with self.subTest(group=group, base=base, method=method):
                    self.write(f"{folder}/test_suspended.py", f"""\
                        import unittest
                        class Suspended(unittest.{base}):
                            {method}
                        """)
                    if group == "scripts":
                        self.assertEqual(self.registered_modules(), [])
                    result = self.suite_guard("--run-registered", group)
                    self.assertEqual(result.returncode, 1, result.stderr)
                    self.assertIn("test_suspended: unittest ran no tests", result.stderr)

            for task, consume, diagnostic in (
                ("self.assertEqual, int('2a', 16), 42", "future.result()", ""),
                ("compare, int('2a', 16)", "future.result()", ""),
                ("self.assertEqual, int('2a', 16), 41", "future.result()", "AssertionError: 42 != 41"),
                ("compare, int('2a', 16)", "pool.submit(int).result()", "test_suspended: unittest ran no tests"),
            ):
                with self.subTest(group=group, task=task, consume=consume):
                    self.write(f"{folder}/test_suspended.py", f"""\
                        import unittest
                        from concurrent.futures import ThreadPoolExecutor
                        def compare(value): assert value == 42
                        class Worker(unittest.TestCase):
                            def test_one(self):
                                with ThreadPoolExecutor(1) as pool:
                                    future = pool.submit({task})
                                    {consume}
                        """)
                    result = self.suite_guard("--run-registered", group)
                    self.assertEqual(result.returncode, int(bool(diagnostic)), result.stderr)
                    self.assertEqual(suite.positive_unittest_counts(result.stderr), [1])
                    if diagnostic:
                        self.assertIn(diagnostic, result.stderr)

    def test_the_gate_collects_testcases_with_an_imported_local_base(self) -> None:
        self.write("scripts/shared_cases.py", """\
            from unittest import TestCase as UnitCase

            class ContractCase(UnitCase):
                pass

            class SharedAssertions(ContractCase):
                def test_inherited(self):
                    self.fail("shared assertion ran through its child")

            class TestCase:
                pass
            """)
        self.write("scripts/test_imported.py", """\
            from shared_cases import ContractCase as Shared
            from . import shared_cases as cases
            from .test_assignment_alias import fixture

            class NamedBase(Shared):
                def test_named(self):
                    self.assertEqual(fixture(), 3)

            class QualifiedBase(cases.ContractCase):
                def test_qualified(self):
                    self.fail("qualified shared base was tested")

            class InheritedOnly(cases.SharedAssertions):
                pass
            """)
        self.write("scripts/test_assignment_alias.py", """\
            import unittest

            Base = unittest.TestCase
            Alias: type = Base
            if False:
                Alias = object
            if len(()) == 0:
                ActiveBase = Alias
            else:
                ActiveBase = object

            ConditionalBase = ActiveBase if len(()) == 0 else object

            class AssignedBase(ConditionalBase):
                def test_assigned_base(self):
                    self.fail("an alias must not hide the test's assertion")

            Base = Alias = object

            def fixture():
                return 3
            """)
        plain = self.write("scripts/test_plain.py", """\
            from .shared_cases import TestCase
            import unittest

            Base = unittest.TestCase
            if True:
                Base = TestCase

            class Plain(Base):
                def test_not_a_testcase(self):
                    raise AssertionError("unittest does not discover this")
            """)
        self.assertEqual(self.registered_modules(), ["scripts.test_assignment_alias", "scripts.test_imported"])
        rejected = self.suite_guard("--run-registered", "scripts")
        self.assertEqual(rejected.returncode, 1, rejected.stderr)
        self.assertIn("scripts.test_plain: unittest collected no tests", rejected.stderr)
        plain.unlink()
        result = self.suite_guard("--run-registered", "scripts")
        self.assertEqual(result.returncode, 1, result.stderr)
        self.assertEqual(suite.positive_unittest_counts(result.stderr), [4])
        self.assertIn("qualified shared base was tested", result.stderr)
        self.assertIn("shared assertion ran through its child", result.stderr)
        self.assertIn("an alias must not hide the test's assertion", result.stderr)

    def test_a_case_nested_outside_module_scope_is_not_a_suite(self) -> None:
        """`-m unittest` loads module attributes; a nested class is never one.

        Each of these modules was counted by a whole-tree walk, so the collector
        reported it as a passing suite while an actual collection ran nothing. The
        assertion compares the guard with `unittest`'s own loader instead of with a
        second opinion about the same source, so it cannot drift from the tool the
        gate runs.
        """
        shapes = {
            "test_uncalled_then_cases": """\
                import unittest

                class Cases(unittest.TestCase):
                    def test_it(self):
                        self.assertEqual(self.countTestCases(), 1)
                """,
            "test_case_in_function": """\
                import unittest

                def helper():
                    class Nested(unittest.TestCase):
                        def test_it(self):
                            pass
                """,
            "test_case_in_main_guard": """\
                import unittest

                if __name__ == "__main__":
                    class Guarded(unittest.TestCase):
                        def test_it(self):
                            pass
                """,
            "test_method_in_guard": """\
                import unittest

                class Cases(unittest.TestCase):
                    if __name__ == "__main__":
                        def test_it(self):
                            pass
                """,
            "test_method_in_function": """\
                import unittest

                class Cases(unittest.TestCase):
                    def factory(self):
                        def test_it(self):
                            pass
                """,
            "test_body_only_docstring": '''\
                """The split-out placeholder the collector counted as a pass."""
                ''',
        }
        for name, text in shapes.items():
            self.write(f"scripts/{name}.py", text)
        self.assertEqual(self.registered_modules(), ["scripts.test_uncalled_then_cases"])
        for name in sorted(shapes):
            with self.subTest(module=name):
                if name == "test_uncalled_then_cases":
                    continue
                result = self.suite_guard("--run-registered", "scripts")
                self.assertEqual(result.returncode, 1, result.stderr)
                self.assertIn(f"scripts.{name}: unittest collected no tests", result.stderr)
                (self.root / "scripts" / f"{name}.py").unlink()
        self.assertEqual(self.suite_guard("--run-registered", "scripts").returncode, 0)

    def test_the_gate_rejects_a_module_that_imports_with_no_cases(self) -> None:
        self.write("scripts/test_active.py", """\
            import unittest

            class Active(unittest.TestCase):
                def test_answer(self):
                    self.assertEqual(self.countTestCases(), 1)
            """)
        for directory, group in (("scripts", "scripts"), ("tests/showcase_contract", "showcase")):
            with self.subTest(collector=directory):
                inactive = self.write(f"{directory}/test_inactive.py", """\
                    import unittest

                    if False:
                        class Inactive(unittest.TestCase):
                            def test_unreachable(self):
                                self.fail("unreachable")
                    """)
                result = subprocess.run(
                    [sys.executable, str(Path(suite.__file__).resolve()), "--repo", str(self.root),
                     "--run-registered", group], cwd=self.root, capture_output=True, text=True,
                    timeout=20,
                )
                self.assertEqual(result.returncode, 1, result.stderr)
                self.assertIn("test_inactive: unittest collected no tests", result.stderr)
                inactive.unlink()

    def test_standalone_imports_do_not_borrow_the_guard_search_path(self) -> None:
        for package in ("scripts", "tests", "tests/showcase_contract"):
            self.write(f"{package}/__init__.py", "")
        self.write("scripts/checkout_only.py", "def answer(): return int('2a', 16)\n")
        source = textwrap.dedent("""\
            import unittest
            from checkout_only import answer
            class Example(unittest.TestCase):
                def test_value(self): self.assertEqual(answer(), 42)
            if __name__ == "__main__": unittest.main()
            """)
        setup = ("import sys\nfrom pathlib import Path\n"
                 "sys.path.insert(0, str(Path(__file__).resolve().parents[{}] / 'scripts'))\n")
        for name in ("test_ci_stage", "test_ci_candidate_source"):
            self.write(f"scripts/{name}.py", setup.format(1) + source)
        filename = "tests/showcase_contract/test_build_integration.py"
        target = self.write(filename, source)
        with mock.patch.dict(os.environ, PYTHONPATH=str(self.root / "scripts")):
            for arguments, diagnostic in (((), "direct collection probe exited"),
                                          (("--verify-direct-collection",), "direct unittest exited")):
                with self.subTest(arguments=arguments):
                    result = self.suite_guard(*arguments)
                    self.assertEqual(result.returncode, 1, result.stderr)
                    self.assertIn(f"{filename}: {diagnostic}", result.stderr)
            target.write_text(setup.format(2) + source, encoding="utf-8")
            for arguments in ((), ("--verify-direct-collection",)):
                result = self.suite_guard(*arguments)
                self.assertEqual(result.returncode, 0, result.stderr)
            self.assertIn(f"{filename}: direct and discovery each ran 1 tests", result.stdout)

    def test_direct_collection_rejects_a_zero_run_alongside_a_positive_summary(self) -> None:
        self.write("scripts/test_ci_stage.py", """\
            import unittest

            class Active(unittest.TestCase):
                def test_answer(self):
                    self.assertEqual(1 + 2, 3)

            if __name__ == "__main__":
                unittest.TextTestRunner().run(unittest.TestSuite())
                unittest.main()
            """)
        result = subprocess.run(
            [sys.executable, str(Path(suite.__file__).resolve()), "--repo", str(self.root),
             "--verify-direct-collection"], cwd=self.root, capture_output=True, text=True, timeout=20)
        self.assertEqual(result.returncode, 1, result.stderr)
        self.assertIn("scripts/test_ci_stage.py: direct: unittest log contains a zero-test run",
                      result.stderr)

    def test_a_registered_suite_that_executes_no_cases_cannot_pass(self) -> None:
        self.write("scripts/test_optional.py", """\
            import unittest

            def setUpModule():
                raise unittest.SkipTest("optional dependency is unavailable")

            class Optional(unittest.TestCase):
                def test_answer(self):
                    self.assertEqual(self.countTestCases(), 1)
            """)
        result = subprocess.run(
            [sys.executable, str(Path(suite.__file__).resolve()), "--repo", str(self.root),
             "--run-registered", "scripts"], cwd=self.root, capture_output=True, text=True, timeout=20)
        self.assertEqual(result.returncode, 1, result.stderr)
        self.assertIn("scripts: unittest ran no tests", result.stderr)

    def load_count(self, loader: unittest.TestLoader, module: str) -> int:
        """Cases `unittest` itself counts for a fixture module, imported by path."""
        import importlib.util
        path = self.root / "scripts" / f"{module.split('.')[-1]}.py"
        specification = importlib.util.spec_from_file_location(f"fixture_{module}", path)
        assert specification and specification.loader
        loaded = importlib.util.module_from_spec(specification)
        specification.loader.exec_module(loaded)
        return loader.loadTestsFromModule(loaded).countTestCases()

    def test_the_guard_agrees_with_the_unittest_loader_on_a_local_fixture(self) -> None:
        """A module counts as a suite only when `unittest` really collects cases.

        The guard decides collectability, not the exact case count: a base class
        written in the module runs once by itself and again through each subclass,
        so the loader reports more cases than the source declares. Truthiness is
        the fact the gate acts on, and it must match the loader.
        """
        self.write("scripts/test_real.py", """\
            import unittest

            class Real(unittest.TestCase):
                def test_it(self):
                    pass
            """)
        self.write("scripts/test_helper.py", """\
            import unittest

            class Base(unittest.TestCase):
                def test_shared(self):
                    pass

            class Derived(Base):
                def test_own(self):
                    pass
            """)
        self.write("scripts/test_nested_only.py", """\
            import unittest

            def build():
                class Nested(unittest.TestCase):
                    def test_it(self):
                        pass
            """)
        loader = unittest.TestLoader()
        for name in ("test_real", "test_helper"):
            with self.subTest(module=name):
                tree = ast.parse((self.root / f"scripts/{name}.py").read_text(encoding="utf-8"))
                self.assertTrue(suite.declared_tests(tree))
                self.assertGreater(self.load_count(loader, f"scripts.{name}"), 0)
        with self.subTest(module="test_nested_only"):
            tree = ast.parse((self.root / "scripts/test_nested_only.py").read_text(encoding="utf-8"))
            self.assertEqual(suite.declared_tests(tree), 0)
            self.assertEqual(self.load_count(loader, "scripts.test_nested_only"), 0)

    def test_direct_collection_check_rejects_silent_exit_and_mismatched_counts(self) -> None:
        source = textwrap.dedent("""\
            import unittest

            class Real(unittest.TestCase):
                def test_one(self):
                    self.assertEqual(int("12", 10), 12)

                def test_two(self):
                    self.assertEqual(int("12", 16), 18)
            """)
        main = 'if __name__ == "__main__":\n    unittest.main({})\n'
        files = ("scripts/test_ci_stage.py", "scripts/test_ci_candidate_source.py",
                 "tests/showcase_contract/test_build_integration.py")
        for filename in files:
            self.write(filename, source + main.format(""))
        command = [sys.executable, suite.__file__, "--repo", str(self.root), "--verify-direct-collection"]
        passing = subprocess.run(command, text=True, capture_output=True, timeout=30)
        self.assertEqual(passing.returncode, 0, passing.stderr)
        target = self.root / files[0]
        for entry, diagnostic in (
                ("", "direct run did not report exactly one positive unittest count"),
                (main.format('defaultTest="Real.test_one"'), "direct ran 1 tests, discovery ran 2")):
            with self.subTest(entry=entry):
                target.write_text(source + entry, encoding="utf-8")
                failing = subprocess.run(command, text=True, capture_output=True, timeout=30)
                self.assertEqual(failing.returncode, 1, failing.stderr)
                self.assertIn(diagnostic, failing.stderr)

    def test_the_repository_itself_passes_the_guard(self) -> None:
        """The live tree is the real subject; a clean fixture proves nothing."""
        self.assertEqual(suite.audit(), [], "the checked-in test layout is not collectable")
        names = self.registered_modules(suite.ROOT)
        self.assertIn("scripts.test_ci_stage", names)
        self.assertNotIn("scripts.test_search_semantics", names)


if __name__ == "__main__":
    unittest.main()
