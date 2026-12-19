"""Regression checks for the CLI acceptance input guides."""

from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

if __package__:
    from .accept_cli_diagnostics import check_cfg_guides, check_lint_reference
    from .ci_changes import classify_paths
else:
    from accept_cli_diagnostics import check_cfg_guides, check_lint_reference
    from ci_changes import classify_paths


SCRIPT = Path(__file__).with_name("accept_cli_diagnostics.py")
REPO = SCRIPT.resolve().parents[1]
GUIDES = ("docs/how-to/select-inputs.md", "docs/how-to/troubleshoot.md")
REFERENCE = "docs/reference/configuration.md"


class CfgGuideTest(unittest.TestCase):
    def test_both_published_guides_pass(self) -> None:
        check_cfg_guides(REPO)

    def test_cli_acceptance_requires_each_guides_prose_and_remedy(self) -> None:
        originals = {path: (REPO / path).read_text(encoding="utf-8") for path in GUIDES}
        for missing, original in originals.items():
            paragraph, = (block for block in original.split("\n\n")
                          if "does not match compiler target" in block and "CJDOC3031" in block)
            contradicted = paragraph.replace("可以为其它平台生成文档", "不可以为其它平台生成文档").replace(
                "只改变文档的条件选择，不会切换编译目标", "不能为其它平台生成文档")
            self.assertNotEqual(contradicted, paragraph)
            for mutation, replacement in (
                ("removed", ""),
                ("fenced", f"~~~text\n\n{paragraph}\n\n~~~~"),
                ("commented", f"<!--\n\n{paragraph}\n\n-->"),
                ("missing remedy", paragraph.split("'os=Linux'", 1)[0] + "'os=Linux'）。"),
                ("generation denied", contradicted),
            ):
                with self.subTest(guide=missing, mutation=mutation), tempfile.TemporaryDirectory() as directory:
                    repo = Path(directory)
                    for path, content in originals.items():
                        copy = repo / path
                        copy.parent.mkdir(parents=True, exist_ok=True)
                        copy.write_text(content.replace(paragraph, replacement) if path == missing else content,
                                        encoding="utf-8")
                    # The real entry point must reject the guide before opening a
                    # binary or running unrelated CLI fixtures.
                    result = subprocess.run(
                        [sys.executable, str(SCRIPT), "--repo", str(repo), "--binary", str(repo / "absent"),
                         "--workdir", str(repo / "work")], capture_output=True, text=True, timeout=10,
                    )
                    self.assertEqual(result.returncode, 2, result.stderr)
                    self.assertIn(f"{missing}: missing non-host --cfg / --check-examples CJDOC3031",
                                  result.stderr)

    def test_lint_table_requires_each_rule_and_its_own_explanation(self) -> None:
        check_lint_reference(REPO)
        original = (REPO / REFERENCE).read_text(encoding="utf-8")
        with tempfile.TemporaryDirectory() as directory:
            repo = Path(directory)
            for path in GUIDES:
                (repo / path).parent.mkdir(parents=True, exist_ok=True)
                (repo / path).write_bytes((REPO / path).read_bytes())
            copy = repo / REFERENCE
            copy.parent.mkdir(parents=True)
            for rule, code in (("trivial-summary", "CJDOC3047"), ("trivial-param-description", "CJDOC3048"),
                               ("trivial-return-description", "CJDOC3049")):
                row, = (line for line in original.splitlines() if line.startswith(f"| `{rule}` |"))
                for replacement in ("", f"| `{rule}` | `{code}` |", row + "\n" + row):
                    with self.subTest(rule=rule, replacement=replacement):
                        copy.write_text(original.replace(row, replacement), encoding="utf-8")
                        result = subprocess.run(
                            [sys.executable, str(SCRIPT), "--repo", str(repo), "--binary", str(repo / "absent"),
                             "--workdir", str(repo / "work")], capture_output=True, text=True, timeout=10)
                        self.assertEqual(result.returncode, 2, result.stderr)
                        self.assertIn(f"{REFERENCE}: expected one [lint] row explaining {rule}", result.stderr)

    def test_each_guide_change_requires_cli_acceptance(self) -> None:
        for path in (*GUIDES, REFERENCE):
            with self.subTest(guide=path):
                plan = classify_paths([path])
                self.assertTrue(plan["docs"])
                self.assertTrue(plan["jobSet"]["candidate-linux"])
                self.assertTrue(plan["jobSet"]["linux-acceptance"])


if __name__ == "__main__":
    unittest.main()
