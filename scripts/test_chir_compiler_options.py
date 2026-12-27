"""Check manifest language options through the CLI and real CHIR worker."""
from __future__ import annotations

import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest


REPO = Path(__file__).resolve().parent.parent


@unittest.skipIf(os.name == "nt", "compiler argv capture requires a POSIX executable script")
class ChirCompilerOptionsTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.binary = Path(os.environ.get("CJDOC_BINARY", REPO / "target/release/bin/main"))
        candidates = [REPO / "tools/chir-worker/target/release/bin/main",
                      cls.binary.parent / "chir-worker-main"]
        default_worker = next((path for path in candidates if path.is_file()), candidates[-1])
        cls.worker = Path(os.environ.get("CJDOC_CHIR_WORKER", default_worker))
        if not cls.binary.is_file() or not cls.worker.is_file():
            raise AssertionError("CHIR option contracts require built cjdoc and worker binaries")

    def generate(self, package_options, *, target_options="", dependencies=None):
        with tempfile.TemporaryDirectory(prefix="cjdoc-chir-options-") as directory:
            root = Path(directory).resolve()
            (root / "src").mkdir()
            (root / "src/api.cj").write_text(
                "package options\npublic func foo(value: Int64): Int64 { value }\n",
                encoding="utf-8")
            manifest = '[package]\nname = "options"\n' + package_options
            if dependencies is not None:
                (root / "dep/src").mkdir(parents=True)
                (root / "src/api.cj").write_text(
                    "package options\nimport dep.*\n"
                    "public func foo(value: Int64): Int64 { helper(value) }\n", encoding="utf-8")
                (root / "dep/src/api.cj").write_text(
                    "package dep\npublic func helper(value: Int64): Int64 { value }\n", encoding="utf-8")
                (root / "dep/cjpm.toml").write_text(
                    '[package]\nname = "dep"\n' + dependencies, encoding="utf-8")
                manifest += '\n[dependencies]\ndep = { path = "dep", output-type = "static" }\n'
            (root / "cjpm.toml").write_text(manifest + target_options, encoding="utf-8")
            compiler = root / "compiler"
            compiler.write_text(
                "#!/usr/bin/env python3\n"
                "import json, sys\nfrom pathlib import Path\n"
                "if sys.argv[1:] in (['-v'], ['--version']):\n"
                "    print('Cangjie Compiler: 1.2.0 (cjnative)')\n"
                "    print('Target: x86_64-unknown-linux-gnu')\n"
                "    sys.exit(0)\n"
                "log = Path(__file__).with_suffix('.jsonl')\n"
                "with log.open('a') as stream:\n"
                "    stream.write(json.dumps(sys.argv[1:]) + '\\n')\n"
                "sys.exit(1)\n", encoding="utf-8")
            compiler.chmod(0o700)
            dependency_options = ["--include-path-dependencies"] if dependencies is not None else []
            result = subprocess.run([
                str(self.binary), "generate", "--project", str(root),
                "--format", "json", "--stdout", "--no-cache", "--lint-profile", "off",
                "--semantic", "chir", "--chir-worker", str(self.worker), "--cjc", str(compiler),
                *dependency_options,
            ], capture_output=True, text=True, timeout=60)
            self.assertEqual(result.returncode, 0, result.stderr)
            document = json.loads(result.stdout)
            self.assertTrue(any(item["name"] == "foo" for item in document["declarations"]))
            log = compiler.with_suffix(".jsonl")
            calls = [json.loads(line) for line in log.read_text().splitlines()] if log.exists() else []
            return document, result.stderr, calls

    def assert_forwarded(self, options, expected, *, dependencies=None):
        document, stderr, calls = self.generate(options, dependencies=dependencies)
        self.assertNotIn("CJDOC2102", stderr)
        self.assertIn("CJDOC2103", stderr)  # The recording compiler intentionally stops here.
        self.assertTrue(calls, stderr)
        for arguments in calls:
            forwarded = [arg for arg in arguments if arg in ("--experimental", "--enable-local-mode")]
            self.assertEqual(forwarded, expected)
            self.assertIn("--emit-chir=raw", arguments)
            self.assertEqual(arguments[arguments.index("--output-type") + 1], "staticlib")
        self.assertTrue(all(item["semantic"]["state"] == "unavailable"
                            for item in document["declarations"] if item["name"] == "foo"))

    def test_real_chir_keeps_standard_library_type_links(self):
        with tempfile.TemporaryDirectory(prefix="cjdoc-chir-stdlib-") as directory:
            root = Path(directory).resolve()
            (root / "src").mkdir()
            (root / "cjpm.toml").write_text('[package]\nname = "core_links"\n', encoding="utf-8")
            (root / "src/api.cj").write_text(
                "package core_links\n"
                "public func accept(number: Int64, text: String, values: Array<Int64>): Int64 { number }\n",
                encoding="utf-8")
            result = subprocess.run([
                str(self.binary), "generate", "--project", str(root), "--no-cache",
                "--format", "html", "--semantic", "chir", "--chir-worker", str(self.worker),
                "--lint-profile", "off",
            ], capture_output=True, text=True, timeout=60)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertNotIn("CJDOC21", result.stderr)
            output = root / "target/doc/html"
            document = json.loads((output / "agent/docs.json").read_text(encoding="utf-8"))
            function = next(item for item in document["declarations"] if item["name"] == "accept")
            number, text, array = [item["type"] for item in function["parameters"]]
            types = [(number, "#int64"), (text, "#struct-string"),
                     (array, "#struct-arrayt"), (array["arguments"][0], "#int64"),
                     (function["returnType"], "#int64")]
            index = json.loads((output / "symbol-index.json").read_text(encoding="utf-8"))
            destinations = [row["href"] for row in index["entries"] if row["id"] == function["id"]]
            self.assertEqual(destinations, ["core_links/accept/index.html"])
            html = (output / destinations[0]).read_text(encoding="utf-8")
            for value, anchor in types:
                with self.subTest(type=value["spelling"]):
                    self.assertEqual(value["semanticState"], "resolved")
                    navigation = value["navigation"]
                    self.assertIsInstance(navigation, dict)
                    self.assertEqual(navigation["state"], "resolved")
                    self.assertEqual(navigation["matchLevel"], "manual")
                    self.assertTrue(navigation["url"].endswith(anchor), navigation)
                    self.assertIn('href="' + navigation["url"] + '"', html)

    def test_real_chir_collects_derived_api_with_authored_documentation(self):
        with tempfile.TemporaryDirectory(prefix="cjdoc-chir-collection-") as directory:
            root = Path(directory).resolve()
            (root / "src").mkdir()
            (root / "cjpm.toml").write_text('[package]\nname = "chir_collection"\n', encoding="utf-8")
            (root / "src/api.cj").write_text(
                """package chir_collection
import std.deriving.Derive

/** The source enum's documentation. */
@Derive[Equatable]
public enum Kind {
    | Empty
    | Item
}
""", encoding="utf-8")
            (root / "src/api.cj.generated.md").write_text(
                "## Kind.==\n\nCompare with another kind.\n\n"
                "@param other The right operand.\n@return True for matching kinds.\n",
                encoding="utf-8")
            result = subprocess.run([
                str(self.binary), "generate", "--project", str(root), "--no-cache",
                "--format", "json", "--stdout", "--semantic", "chir",
                "--chir-worker", str(self.worker),
            ], capture_output=True, text=True, timeout=60)
            self.assertEqual(result.returncode, 0, result.stderr)
            document = json.loads(result.stdout)
            self.assertEqual(document["apiCollectionState"], "resolved", document["diagnostics"])
            authored = [d for d in document["declarations"] if d["name"] == "Kind" and d["kind"] == "enum"]
            self.assertEqual(len(authored), 1)
            self.assertIn("The source enum's documentation.", json.dumps(authored[0]["documentation"]))
            anchor = authored[0]["source"]["start"]["line"]
            generated = [d for d in document["declarations"] if d["origin"] != "source" and d["origin"]["kind"] == "macro"]
            equality = [d for d in generated if d["kind"] == "function"]
            self.assertEqual({d["name"] for d in equality}, {"==", "!="})
            self.assertTrue(all(d["source"]["start"]["line"] == anchor for d in equality))
            self.assertTrue(all(d["source"]["path"] == "src/api.cj" for d in equality))
            equal = next(d for d in equality if d["name"] == "==")
            unequal = next(d for d in equality if d["name"] == "!=")
            self.assertIn("Compare with another kind.", json.dumps(equal["documentation"]))
            self.assertIn("The right operand.", json.dumps(equal["parameters"][0]["documentation"]))
            self.assertIn("True for matching kinds.", json.dumps(equal["documentation"]))
            self.assertIsNone(unequal["documentation"])

    def test_real_chir_preserves_macro_owners_and_retires_captured_fallbacks(self):
        with tempfile.TemporaryDirectory(prefix="cjdoc-chir-member-expansion-") as directory:
            root = Path(directory).resolve()
            (root / "src").mkdir()
            macros = root / "macros"
            macros.mkdir()
            (macros / "echo.cj").write_text(
                "macro package echo_macro\nimport std.ast.*\n"
                "public macro Echo(input: Tokens): Tokens { input }\n"
                "public macro Add(input: Tokens): Tokens {\n"
                "    quote($(input); public func extra(): Int64 { 2 })\n"
                "}\n"
                "public macro Generate(_: Tokens): Tokens {\n"
                "    quote(public func standalone(): Int64 { 3 })\n"
                "}\n", encoding="utf-8")
            build = subprocess.run(["cjc", "--compile-macro", "echo.cj"], cwd=macros,
                                   capture_output=True, text=True, timeout=60)
            self.assertEqual(build.returncode, 0, build.stderr)
            (root / "cjpm.toml").write_text('[package]\nname = "member_capture"\n', encoding="utf-8")
            (root / "src/api.cj").write_text(
                """package member_capture
import echo_macro.*

private class Owner {
    @Echo
    public func value(): Int64 { 1 }
}

public class Visible {
    @Add
    public func original(): Int64 { 1 }
}

@Generate()
""", encoding="utf-8")
            (root / "src/api.cj.generated.md").write_text(
                "## Visible.extra\n\nAuthored documentation for the extra member.\n",
                encoding="utf-8")
            result = subprocess.run([
                str(self.binary), "generate", "--project", str(root), "--no-cache",
                "--format", "json", "--stdout", "--semantic", "chir",
                "--chir-worker", str(self.worker), "--chir-import-path", str(macros),
                "--audience", "external", "--lint-profile", "off",
            ], capture_output=True, text=True, timeout=60)
            self.assertEqual(result.returncode, 0, result.stderr)
            document = json.loads(result.stdout)
            self.assertEqual(document["apiCollectionState"], "resolved", document["diagnostics"])
            owner, = (d for d in document["declarations"] if d["name"] == "Owner")
            member, = (d for d in document["declarations"] if d["name"] == "value")
            self.assertEqual(member["ownerId"], owner["id"])
            self.assertEqual(member["origin"], "source")
            self.assertEqual(document["macroInvocations"], [])
            self.assertEqual(document["unsupportedDeclarations"], [])
            visible, = (d for d in document["declarations"] if d["name"] == "Visible")
            extra, = (d for d in document["declarations"] if d["name"] == "extra")
            self.assertEqual(extra["ownerId"], visible["id"])
            self.assertEqual(extra["origin"]["kind"], "macro")
            self.assertEqual(extra["documentation"]["summary"], "Authored documentation for the extra member.")
            standalone, = (d for d in document["declarations"] if d["name"] == "standalone")
            self.assertIsNone(standalone["ownerId"])
            self.assertEqual(standalone["origin"]["kind"], "macro")

    def test_real_chir_disambiguates_same_arity_overloads(self):
        with tempfile.TemporaryDirectory(prefix="cjdoc-chir-overloads-") as directory:
            root = Path(directory).resolve()
            (root / "src").mkdir()
            (root / "cjpm.toml").write_text('[package]\nname = "chir_overloads"\n', encoding="utf-8")
            (root / "src/api.cj").write_text(
                """package chir_overloads
public struct Values {
    public func get(item: Int64): Int64 { item }
    public func get(item: String): String { item }
    public func nested(items: Array<Array<Byte>>): Array<Array<Byte>> { items }
    public func nested(items: Array<Array<Rune>>): Array<Array<Rune>> { items }
}
""", encoding="utf-8")
            result = subprocess.run([
                str(self.binary), "generate", "--project", str(root), "--no-cache",
                "--format", "json", "--stdout", "--semantic", "chir",
                "--chir-worker", str(self.worker), "--lint-profile", "off",
            ], capture_output=True, text=True, timeout=60)
            self.assertEqual(result.returncode, 0, result.stderr)
            document = json.loads(result.stdout)
            self.assertEqual(document["apiCollectionState"], "resolved", document["diagnostics"])
            overloads = [d for d in document["declarations"] if d["name"] == "get"]
            self.assertEqual(len(overloads), 2)
            identities = {
                d["parameters"][0]["type"]["spelling"]: d["parameters"][0]["type"]["semanticCanonical"]
                for d in overloads
            }
            self.assertEqual(identities, {"Int64": "Int64", "String": "std.core.String"})
            nested = [d["parameters"][0]["type"] for d in document["declarations"] if d["name"] == "nested"]
            self.assertEqual(len(nested), 2)
            self.assertEqual({
                t["arguments"][0]["arguments"][0]["spelling"]:
                    t["arguments"][0]["arguments"][0]["semanticCanonical"]
                for t in nested
            }, {"Byte": "UInt8", "Rune": "Rune"})

    def test_package_string_and_empty_override(self):
        self.assert_forwarded(
            'compile-option = "--experimental --enable-local-mode"\n'
            'override-compile-option = ""\n', ["--experimental", "--enable-local-mode"])

    def test_quoted_key_and_multiline_array(self):
        for key in ['"compile-option"', "'compile-option'", '"compile\\u002doption"']:
            with self.subTest(key=key):
                self.assert_forwarded(
                    key + ' = [\n "-O2", # ignored optimization flag\n'
                    ' "--experimental",\n "--enable-local-mode",\n]\n',
                    ["--experimental", "--enable-local-mode"])

    def test_nonempty_override_replaces_compile_options(self):
        self.assert_forwarded(
            'compile-option = "--experimental --enable-local-mode"\n'
            'override-compile-option = "-O2"\n', [])

    def test_override_options_are_forwarded(self):
        self.assert_forwarded(
            'compile-option = "-O2"\n'
            'override-compile-option = "--experimental --enable-local-mode"\n',
            ["--experimental", "--enable-local-mode"])

    def test_comments_do_not_enable_language_features(self):
        self.assert_forwarded('compile-option = "-O2" # --experimental --enable-local-mode\n', [])

    def test_duplicate_flags_are_forwarded_once(self):
        self.assert_forwarded(
            'compile-option = "--experimental --experimental --enable-local-mode"\n',
            ["--experimental", "--enable-local-mode"])

    def test_conflicting_options_still_reject_and_keep_source(self):
        for flag in ["-p alternate", "-B alternate", "--output-dir elsewhere", "--emit-chir=opt"]:
            for key in ["compile-option", "override-compile-option"]:
                with self.subTest(flag=flag, key=key):
                    _, stderr, calls = self.generate(f'{key} = "--experimental {flag}"\n')
                    self.assertIn("CJDOC2102", stderr)
                    self.assertEqual(calls, [])

    def test_target_language_options_are_not_applied_globally(self):
        _, stderr, calls = self.generate(
            'compile-option = "-O2"\n',
            target_options='\n[target.aarch64-apple-darwin]\ncompile-option = "--experimental"\n')
        self.assertIn("CJDOC2102", stderr)
        self.assertEqual(calls, [])

    def test_dependency_options_are_selected_per_module(self):
        # A dependency with a distinct language option must not inherit root flags.
        _, stderr, calls = self.generate(
            'compile-option = "--experimental"\n',
            dependencies='compile-option = "--enable-local-mode"\n')
        self.assertNotIn("unsupported compiler options", stderr)
        self.assertIn("CJDOC2103", stderr)
        self.assertTrue(calls, stderr)
        for arguments in calls:
            self.assertIn("--enable-local-mode", arguments)
            self.assertNotIn("--experimental", arguments)


if __name__ == "__main__":
    unittest.main()
