"""Keep the current-only upgrade instructions aligned with the Doc IR wire."""
from pathlib import Path
import re
import unittest

REPO = Path(__file__).resolve().parents[1]


class ReleaseNotesTest(unittest.TestCase):
    def test_current_upgrade_instructions_match_the_supported_doc_ir(self) -> None:
        primitives = (REPO / "src/model/doc_ir_primitives.cj").read_text(encoding="utf-8")
        versions = re.findall(r'DOC_IR_SCHEMA_VERSION\s*=\s*"cjdoc\.doc-ir/(\d+)"', primitives)
        self.assertEqual(len(versions), 1, "expected one Doc IR contract version")
        version = int(versions[0])
        notes = (REPO / "docs/release-notes.md").read_text(encoding="utf-8")
        heading = "## 当前源码（尚未发布）\n"
        self.assertIn(heading, notes)
        current = notes.split(heading, 1)[1].split("\n## ", 1)[0]
        self.assertEqual(re.findall(r"Doc IR v(\d+)", current), [str(version)])
        self.assertIn(f"`render` 不读取 v{version - 1} 及更早版本", current)
        artifacts = (REPO / "docs/reference/artifacts.md").read_text(encoding="utf-8")
        self.assertIn(f"`cjdoc.doc-ir/{version}` 是当前 Doc IR wire", artifacts)
        self.assertIn(f"都不接受 `/{version - 1}` 及更早版本", artifacts)

    def test_historical_upgrade_instructions_keep_their_release_wire(self) -> None:
        notes = (REPO / "docs/release-notes.md").read_text(encoding="utf-8")
        guidance = (
            ("0.7.9", (r"现有 Doc IR v18 快照仍可离线重放，无需迁移",)),
            ("0.7.8", (r"采用 Doc IR v18",
                       r"cjdoc 0\.7\.8 只读取 `cjdoc\.doc-ir/18`",
                       r"`render` 只接受 `cjdoc\.doc-ir/18`")),
        )
        for release, claims in guidance:
            with self.subTest(release=release):
                section = re.search(rf"^## {re.escape(release)}(?=[（\n])[^\n]*\n(.*?)(?=^## |\Z)",
                                    notes, flags=re.MULTILINE | re.DOTALL)
                self.assertIsNotNone(section, f"missing release notes for {release}")
                for claim in claims:
                    self.assertRegex(section.group(1), claim)
