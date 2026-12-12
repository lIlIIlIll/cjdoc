"""Do not let header-only native test files silently enter the suite."""
from pathlib import Path
import re
import unittest


REPO = Path(__file__).resolve().parents[1]
HEADER = re.compile(r"\s*(?:(?:(?:public|protected|internal)\s+)?package\s+[\w.]+\s*)?\Z")
COMMENTS = re.compile(r"//[^\n]*|/\*.*?\*/", re.DOTALL)


def is_header_only(source: str) -> bool:
    return HEADER.fullmatch(COMMENTS.sub(" ", source)) is not None


class NativeTestSourcesTest(unittest.TestCase):
    def test_rejects_package_only_sources_but_keeps_fixture_helpers(self) -> None:
        for header in ("package cjdoc", "public package cjdoc", "protected /* access */ package cjdoc.cli",
                       "internal package cjdoc.cli"):
            with self.subTest(header=header):
                source = f"// Fixture module\n{header} // package header\n/* no declarations here */\n"
                self.assertTrue(is_header_only(source))
                self.assertFalse(is_header_only(source + "\nprivate func fixtureValue(): Int64 { 1 }\n"))

    def test_source_tree_has_no_header_only_test_modules(self) -> None:
        empty = []
        for path in sorted((REPO / "src").rglob("*_test.cj")):
            source = path.read_text(encoding="utf-8")
            # Fixture-helper modules are valid even without an @Test; only
            # modules containing no code beyond the package header are empty.
            if is_header_only(source):
                empty.append(path.relative_to(REPO).as_posix())
        self.assertEqual(empty, [], "remove header-only native test modules")
