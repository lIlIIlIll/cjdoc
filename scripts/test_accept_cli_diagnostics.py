"""Regression checks for the CLI acceptance input guides."""

from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

if __package__:
    from .accept_cli_diagnostics import check_cfg_guides
    from .ci_changes import classify_paths
else:
    from accept_cli_diagnostics import check_cfg_guides
    from ci_changes import classify_paths


SCRIPT = Path(__file__).with_name("accept_cli_diagnostics.py")
REPO = SCRIPT.resolve().parents[1]
GUIDES = ("docs/how-to/select-inputs.md", "docs/how-to/troubleshoot.md")


class CfgGuideTest(unittest.TestCase):
    def test_both_published_guides_pass(self) -> None:
        check_cfg_guides(REPO)

    def test_cli_acceptance_requires_each_guides_prose_and_remedy(self) -> None:
        originals = {path: (REPO / path).read_text(encoding="utf-8") for path in GUIDES}
        for missing, original in originals.items():
            paragraph, = (block for block in original.split("\n\n")
                          if "does not match compiler target" in block and "CJDOC3031" in block)
            for mutation, replacement in (
                ("removed", ""),
                ("fenced", f"~~~text\n\n{paragraph}\n\n~~~~"),
                ("commented", f"<!--\n\n{paragraph}\n\n-->"),
                ("missing remedy", paragraph.split("'os=Linux'", 1)[0] + "'os=Linux'）。"),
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

    def test_each_guide_change_requires_cli_acceptance(self) -> None:
        for path in GUIDES:
            with self.subTest(guide=path):
                plan = classify_paths([path])
                self.assertTrue(plan["docs"])
                self.assertTrue(plan["jobSet"]["candidate-linux"])
                self.assertTrue(plan["jobSet"]["linux-acceptance"])


if __name__ == "__main__":
    unittest.main()
