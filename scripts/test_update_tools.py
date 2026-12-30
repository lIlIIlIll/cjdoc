from __future__ import annotations

import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest
from unittest.mock import patch

from scripts import fixture_snapshot


PROJECT_ROOT = Path(__file__).resolve().parent.parent
GOLDEN_NAMES = (
    "basic",
    "functions",
    "types",
    "extend",
    "source-edges",
    "unsupported",
    "workspace",
    "conditional-linux",
    "path-dependencies",
)
from scripts.repository_inputs.contracts import SCHEMA_NAMES


class UpdateToolsTest(unittest.TestCase):
    def test_fixture_snapshot_ignores_generated_cache_but_rejects_source_drift(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            repo = Path(temporary) / "repo"
            self.make_repo(repo)
            ignore = repo / ".gitignore"
            ignore.write_text("target/\n", encoding="utf-8")
            self.git(repo, "add", ".gitignore")
            self.git(repo, "commit", "-q", "-m", "ignore generated outputs")
            cache = repo / "tests/fixtures/projects/basic/target/cjdoc/cache"
            cache.mkdir(parents=True)
            (cache / "source.cache").write_bytes(b"generated cache")
            receipt = Path(temporary) / "receipt.json"
            fixture_snapshot.prepare(repo, Path(temporary) / "snapshot", receipt)
            fixture_snapshot.verify(receipt)
            source = repo / "tests/fixtures/projects/basic/src/fixture.cj"
            source.write_text("package changed\n", encoding="utf-8")
            with self.assertRaisesRegex(ValueError, "dirty|mixed"):
                fixture_snapshot.prepare(repo, Path(temporary) / "changed-snapshot", Path(temporary) / "changed.json")

    def test_snapshot_prefix_directories_preserve_strict_byte_and_mode_checks(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            repo = Path(temporary) / "repo"
            self.make_repo(repo)
            sibling = repo / "tests/fixtures/projects/basic-extra/src/fixture.cj"
            sibling.parent.mkdir(parents=True)
            sibling.write_text("package extra\n", encoding="utf-8")
            self.git(repo, "add", "tests/fixtures/projects/basic-extra")
            self.git(repo, "commit", "-q", "-m", "add prefix sibling")
            receipt = Path(temporary) / "receipt.json"
            destination = Path(temporary) / "snapshot"
            fixture_snapshot.prepare(repo, destination, receipt)
            fixture_snapshot.verify(receipt)
            source = repo / "tests/fixtures/projects/basic/src/fixture.cj"
            original = source.read_bytes()
            self.assertEqual(
                (destination / "tests/fixtures/projects/basic/src/fixture.cj").read_bytes(),
                original,
            )
            self.assertEqual(
                (destination / "tests/fixtures/projects/basic-extra/src/fixture.cj").read_bytes(),
                sibling.read_bytes(),
            )
            mode = source.stat().st_mode
            mutations = ["modified", "missing", "untracked"]
            if os.name != "nt":
                mutations.append("mode")
            extra = source.with_name("extra.cj")
            for mutation in mutations:
                with self.subTest(mutation=mutation):
                    try:
                        if mutation == "modified":
                            source.write_bytes(original + b"// changed\n")
                        elif mutation == "missing":
                            source.unlink()
                        elif mutation == "untracked":
                            extra.write_text("package basic\n", encoding="utf-8")
                        else:
                            source.chmod(mode | 0o111)
                        with self.assertRaises(ValueError):
                            fixture_snapshot.prepare(
                                repo, Path(temporary) / (mutation + "-snapshot"),
                                Path(temporary) / (mutation + ".json"),
                            )
                        with self.assertRaises(ValueError):
                            fixture_snapshot.verify(receipt)
                    finally:
                        source.write_bytes(original)
                        source.chmod(mode)
                        extra.unlink(missing_ok=True)

    def git(self, repo: Path, *args: str) -> str:
        result = subprocess.run(
            ["git", "-c", "commit.gpgSign=false", "-c", "core.hooksPath=/dev/null",
             "-c", "core.autocrlf=false",
             "-C", str(repo), *args],
            text=True, capture_output=True, check=True,
        )
        return result.stdout.strip()

    def make_repo(self, root: Path) -> None:
        scripts = root / "scripts"
        schemas = root / "docs/schema"
        fixture = root / "tests/fixtures/projects/basic/src"
        # This is a Git Bash shebang wrapper, not a Windows PE executable.
        binary = root / "target/release/bin/main"
        for directory in (scripts, schemas, fixture, binary.parent, root / "fake-schemas"):
            directory.mkdir(parents=True, exist_ok=True)
        for name in (
            "fixture_snapshot.py", "update_goldens.sh", "update_schemas.sh",
            "verify_repository_inputs.py", "safe_output_root.py", "strict_json.py",
            "worktree_identity.py",
            "release_package_contracts.py",
            "showcase_inputs.py",
        ):
            shutil.copyfile(PROJECT_ROOT / "scripts" / name, scripts / name)
        shutil.copytree(PROJECT_ROOT / "scripts/repository_inputs", scripts / "repository_inputs",
                        ignore=shutil.ignore_patterns("__pycache__"))
        for script in (scripts / "update_goldens.sh", scripts / "update_schemas.sh"):
            script.chmod(0o755)

        for name in SCHEMA_NAMES:
            value = json.loads(
                (PROJECT_ROOT / "docs/schema" / f"{name}.schema.json").read_text(
                    encoding="utf-8"
                )
            )
            value["generation"] = "old"
            text = json.dumps(value, sort_keys=True) + "\n"
            (schemas / f"{name}.schema.json").write_text(text, encoding="utf-8")
            generated = {**value, "generation": "new"}
            (root / "fake-schemas" / f"{name}.schema.json").write_text(
                json.dumps(generated, sort_keys=True) + "\n", encoding="utf-8"
            )
        (fixture / "fixture.cj").write_text("package basic\n", encoding="utf-8")

        binary.write_text(
            "#!/usr/bin/env python\n"
            "import json,sys\n"
            "from pathlib import Path\n"
            "repo=Path(__file__).resolve().parents[3]\n"
            "args=sys.argv[1:]\n"
            "if args[:2] == ['schema','list']:\n"
            f" print({chr(10).join(SCHEMA_NAMES)!r})\n"
            "elif args and args[0] == 'schema':\n"
            " name={'navigation-index-v1':'navigation-index','navigation-index':'navigation-index-v2'}.get(args[1],args[1])\n"
            " print((repo/'fake-schemas'/f'{name}.schema.json').read_text(encoding='utf-8'),end='')\n"
            "elif args and args[0] == 'generate':\n"
            " out=Path(args[args.index('--output')+1])/'doc-ir'; out.mkdir(parents=True,exist_ok=True)\n"
            " (out/'files.json').write_text('{}\\n',encoding='utf-8')\n"
            " (out/'manifest.json').write_text(json.dumps({'schemaVersion':'cjdoc.doc-ir-manifest/23','shards':[{'path':'files.json'}]})+'\\n',encoding='utf-8')\n"
            "else:\n"
            " raise SystemExit(2)\n",
            encoding="utf-8",
        )
        binary.chmod(0o755)

        self.git(root, "init", "-q")
        self.git(root, "config", "user.name", "Fixture")
        self.git(root, "config", "user.email", "fixture@example.invalid")
        self.git(root, "add", "-f", ".")
        self.git(root, "commit", "-q", "-m", "fixture")

    @staticmethod
    def bash_command(script: str) -> list[str]:
        if os.name != "nt":
            return ["bash", script]
        git = shutil.which("git")
        if git is None:
            raise AssertionError("Git for Windows is required by update-tool tests")
        git_path = Path(git).resolve()
        anchors = list(git_path.parents[:6])
        exec_path = subprocess.run(
            [git, "--exec-path"], text=True, capture_output=True, check=False,
        )
        if exec_path.returncode == 0 and exec_path.stdout.strip():
            anchors.extend(Path(exec_path.stdout.strip()).resolve().parents[:6])
        candidates = []
        for anchor in anchors:
            candidates.extend((
                anchor / "bash.exe",
                anchor / "bin/bash.exe",
                anchor / "usr/bin/bash.exe",
            ))
        for candidate in candidates:
            if candidate.is_file():
                return [str(candidate), script]
        raise AssertionError("Git for Windows bash.exe was not found beside git.exe")

    @staticmethod
    def run_script(repo: Path, script: str,
                   environment: dict[str, str] | None = None) -> subprocess.CompletedProcess[str]:
        result = subprocess.run(
            UpdateToolsTest.bash_command(f"scripts/{script}"), cwd=repo,
            text=True, capture_output=True, check=False,
            # Golden fixtures own their producer, not the acceptance stage's binary.
            env={**os.environ, "CJDOC_BINARY": "", **(environment or {})},
        )
        return result

    def test_schema_update_publishes_complete_current_set(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            repo = Path(temporary)
            self.make_repo(repo)
            result = self.run_script(repo, "update_schemas.sh")
            self.assertEqual(result.returncode, 0, msg=result.stderr)
            self.assertEqual(
                {path.name for path in (repo / "docs/schema").iterdir()},
                {f"{name}.schema.json" for name in SCHEMA_NAMES},
            )
            current = json.loads((repo / "docs/schema/doc-ir-v23.schema.json").read_text())
            self.assertEqual(current["generation"], "new")
            self.assertEqual(list((repo / "docs").glob(".schema.*")), [])

    def test_schema_update_rejects_current_contract_drift_without_partial_publish(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            repo = Path(temporary)
            self.make_repo(repo)
            before = {
                path.name: path.read_bytes() for path in (repo / "docs/schema").iterdir()
            }
            (repo / "fake-schemas/doc-ir-v23.schema.json").write_text(
                '{"properties":{"schemaVersion":{"const":"cjdoc.doc-ir/17"}},'
                '"drift":true}\n', encoding="utf-8"
            )
            result = self.run_script(repo, "update_schemas.sh")
            self.assertNotEqual(result.returncode, 0)
            after = {
                path.name: path.read_bytes() for path in (repo / "docs/schema").iterdir()
            }
            self.assertEqual(after, before)
            self.assertEqual(list((repo / "docs").glob(".schema.*")), [])

    def test_golden_update_rejects_dirty_fixture_inputs_before_publish(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            repo = Path(temporary)
            self.make_repo(repo)
            fixture = repo / "tests/fixtures/projects/basic/src/fixture.cj"
            fixture.write_text("package dirty\n", encoding="utf-8")
            result = self.run_script(repo, "update_goldens.sh")
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("dirty repository fixture inputs", result.stderr)
            self.assertFalse((repo / "tests/fixtures/golden-v23").exists())
            self.assertEqual(list((repo / "tests/fixtures").glob(".golden-v23.*")), [])

    def test_snapshot_accepts_matching_bytes_despite_stale_status(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            repo = Path(temporary)
            self.make_repo(repo)
            fixture = repo / "tests/fixtures/projects/basic/src/fixture.cj"
            original_bytes = fixture.read_bytes()
            destination = repo / "target/fixture-snapshot"
            receipt_path = repo / "target/fixture-snapshot.json"
            stale_status = " M tests/fixtures/projects/basic/src/fixture.cj"
            with patch.object(
                fixture_snapshot, "scoped_status", return_value=stale_status
            ):
                prepared = fixture_snapshot.prepare(repo, destination, receipt_path)
                verified = fixture_snapshot.verify(receipt_path)
            snapshot_file = destination / "tests/fixtures/projects/basic/src/fixture.cj"
            self.assertEqual(snapshot_file.read_bytes(), original_bytes)
            self.assertEqual(
                prepared["snapshot"]["sha256"],
                verified["snapshot"]["sha256"],
            )
            self.assertIn("verifiedAfter", verified)

    def test_golden_update_publishes_only_a_complete_v23_set(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            repo = Path(temporary)
            self.make_repo(repo)
            result = self.run_script(repo, "update_goldens.sh")
            self.assertEqual(result.returncode, 0, msg=result.stderr)
            golden = repo / "tests/fixtures/golden-v23"
            self.assertEqual({path.name for path in golden.iterdir()}, set(GOLDEN_NAMES))
            for path in golden.iterdir():
                self.assertEqual(
                    json.loads((path / "manifest.json").read_text())["schemaVersion"],
                    "cjdoc.doc-ir-manifest/23",
                )
            self.assertEqual(list((repo / "tests/fixtures").glob(".golden-v23.*")), [])

    def test_golden_update_uses_explicit_binary_without_replacing_default(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary).resolve()
            repo = root / "repo"
            self.make_repo(repo)
            obsolete = repo / "tests/fixtures/golden-v22"
            obsolete.mkdir()
            (obsolete / "basic.docs.json").write_text("obsolete bytes\n", encoding="utf-8")
            default = repo / "target/release/bin/main"
            original = default.read_bytes()
            binary = root / "producer path with spaces; literal" / "main"
            binary.parent.mkdir()
            text = default.read_text().replace(
                "{'schemaVersion':'cjdoc.doc-ir-manifest/23','shards':[{'path':'files.json'}]}",
                "{'schemaVersion':'cjdoc.doc-ir-manifest/23','shards':[{'path':'files.json'}],'producer':'explicit'}")
            binary.write_text(text, encoding="utf-8")
            binary.chmod(0o755)
            result = self.run_script(repo, "update_goldens.sh", {"CJDOC_BINARY": binary.as_posix()})
            self.assertEqual(result.returncode, 0, result.stderr)
            golden = repo / "tests/fixtures/golden-v23"
            self.assertEqual({path.name for path in golden.iterdir()}, set(GOLDEN_NAMES))
            for path in golden.iterdir():
                self.assertEqual(json.loads((path / "manifest.json").read_text()).get("producer"), "explicit")
            self.assertFalse(obsolete.exists())
            self.assertEqual(default.read_bytes(), original)

    def test_golden_update_rejects_missing_explicit_binary_without_fallback(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            repo = Path(temporary).resolve()
            self.make_repo(repo)
            result = self.run_script(repo, "update_goldens.sh", {
                "CJDOC_BINARY": (repo / "missing producer").as_posix()})
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("cjdoc binary is missing", result.stderr)
            self.assertFalse((repo / "tests/fixtures/golden-v23").exists())

    def test_golden_update_rejects_noncurrent_output_without_partial_publish(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            repo = Path(temporary)
            self.make_repo(repo)
            obsolete = repo / "tests/fixtures/golden-v22"
            obsolete.mkdir()
            (obsolete / "basic.docs.json").write_text("obsolete bytes\n", encoding="utf-8")
            golden = repo / "tests/fixtures/golden-v23"
            golden.mkdir()
            for name in GOLDEN_NAMES:
                bundle = golden / name
                bundle.mkdir()
                (bundle / "manifest.json").write_text("previous bytes\n", encoding="utf-8")
            before = {path.name: (path / "manifest.json").read_bytes() for path in golden.iterdir()}
            binary = repo / "target/release/bin/main"
            binary.write_text(
                binary.read_text().replace("cjdoc.doc-ir-manifest/23", "cjdoc.doc-ir/19"),
                encoding="utf-8",
            )
            result = self.run_script(repo, "update_goldens.sh")
            self.assertNotEqual(result.returncode, 0)
            self.assertEqual({path.name: (path / "manifest.json").read_bytes() for path in golden.iterdir()}, before)
            self.assertEqual((obsolete / "basic.docs.json").read_text(encoding="utf-8"),
                             "obsolete bytes\n")
            self.assertEqual(list((repo / "tests/fixtures").glob(".golden-v23.*")), [])

    def test_update_tools_reject_a_symlinked_target_root(self) -> None:
        for script in ("update_goldens.sh", "update_schemas.sh"):
            with self.subTest(script=script), tempfile.TemporaryDirectory() as temporary:
                root = Path(temporary)
                repo = root / "repo"
                self.make_repo(repo)
                outside = root / "outside-target"
                (repo / "target").rename(outside)
                (repo / "target").symlink_to(outside, target_is_directory=True)
                result = self.run_script(repo, script)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("contains a symlink", result.stderr)

    def test_schema_update_rejects_a_symlinked_docs_parent_without_writes(self) -> None:
        if not hasattr(os, "symlink"):
            self.skipTest("symlink creation is unavailable")
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            repo = root / "repo"
            self.make_repo(repo)
            outside = root / "outside-docs"
            (repo / "docs").rename(outside)
            (repo / "docs").symlink_to(outside, target_is_directory=True)
            before = {
                path.relative_to(outside).as_posix(): path.read_bytes()
                for path in outside.rglob("*") if path.is_file()
            }

            result = self.run_script(repo, "update_schemas.sh")

            self.assertNotEqual(result.returncode, 0)
            self.assertIn("contains a symlink", result.stderr)
            after = {
                path.relative_to(outside).as_posix(): path.read_bytes()
                for path in outside.rglob("*") if path.is_file()
            }
            self.assertEqual(after, before)
            self.assertEqual(list(outside.glob(".schema.*")), [])

    def test_golden_update_requires_commit_and_tree_for_source_edges_override(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            repo = Path(temporary) / "repo"
            self.make_repo(repo)
            override = Path(temporary) / "override"
            self.make_repo(override)
            result = self.run_script(repo, "update_goldens.sh", {
                "CJDOC_SOURCE_EDGES_PROJECT": str(override / "tests/fixtures/projects/basic"),
            })
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("requires expected commit and subtree tree ids", result.stderr)
            self.assertFalse((repo / "tests/fixtures/golden-v23").exists())

    def test_golden_update_accepts_clean_commit_bound_override(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            repo = Path(temporary) / "repo"
            self.make_repo(repo)
            override = Path(temporary) / "override"
            self.make_repo(override)
            user_fixture = repo / "tests/fixtures/projects/source_edges/src/fixture.cj"
            user_fixture.parent.mkdir(parents=True)
            user_fixture.write_text("package user_dirty\n", encoding="utf-8")
            project = override / "tests/fixtures/projects/basic"
            commit = self.git(override, "rev-parse", "HEAD")
            tree = self.git(
                override, "rev-parse", "HEAD:tests/fixtures/projects/basic"
            )
            result = self.run_script(repo, "update_goldens.sh", {
                "CJDOC_SOURCE_EDGES_PROJECT": str(project),
                "CJDOC_SOURCE_EDGES_COMMIT": commit,
                "CJDOC_SOURCE_EDGES_TREE": tree,
            })
            self.assertEqual(result.returncode, 0, msg=result.stderr)
            receipt = json.loads(
                (repo / "target/golden-update/fixture-snapshot.json").read_text()
            )
            self.assertEqual(receipt["sourceEdgesOverride"]["commit"], commit)
            self.assertEqual(receipt["sourceEdgesOverride"]["tree"], tree)
            self.assertEqual(
                receipt["sourceEdgesOverride"]["workingTreeSha256Before"],
                receipt["verifiedAfter"]["sourceEdgesWorkingTreeSha256"],
            )
            self.assertEqual(user_fixture.read_text(encoding="utf-8"), "package user_dirty\n")

    def test_override_accepts_noncanonical_committed_crlf_despite_eol_status(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            repo = root / "repo"
            self.make_repo(repo)
            override = root / "override"
            self.make_repo(override)
            project = override / "tests/fixtures/projects/basic"
            fixture = project / "src/fixture.cj"
            committed_bytes = b"package basic\r\n\r\npublic func rawCrlf(): Unit {}\r\n"
            fixture.write_bytes(committed_bytes)
            self.git(override, "add", "tests/fixtures/projects/basic/src/fixture.cj")
            self.git(override, "commit", "-q", "-m", "commit raw CRLF blob")
            (override / ".gitattributes").write_text("*.cj text eol=crlf\n", encoding="utf-8")
            self.git(override, "add", ".gitattributes")
            self.git(override, "commit", "-q", "-m", "declare CRLF checkout")

            committed = subprocess.run(
                ["git", "-C", str(override), "show",
                 "HEAD:tests/fixtures/projects/basic/src/fixture.cj"],
                capture_output=True, check=True,
            ).stdout
            self.assertEqual(fixture.read_bytes(), committed)
            self.assertEqual(committed, committed_bytes)
            eol_status = self.git(
                override, "status", "--porcelain=v1", "--",
                "tests/fixtures/projects/basic",
            )
            if eol_status:
                self.assertIn(
                    "M tests/fixtures/projects/basic/src/fixture.cj", eol_status
                )
            commit = self.git(override, "rev-parse", "HEAD")
            tree = self.git(
                override, "rev-parse", "HEAD:tests/fixtures/projects/basic"
            )
            identity = fixture_snapshot.override_identity(project, commit, tree)
            self.assertEqual(identity["commit"], commit)
            self.assertEqual(identity["tree"], tree)

    def test_override_exact_tree_check_rejects_all_worktree_inventory_drift(self) -> None:
        mutations = ("modified", "mode", "missing", "untracked", "symlink", "special")
        for mutation in mutations:
            with self.subTest(mutation=mutation), tempfile.TemporaryDirectory() as temporary:
                override = Path(temporary) / "override"
                self.make_repo(override)
                project = override / "tests/fixtures/projects/basic"
                fixture = project / "src/fixture.cj"
                commit = self.git(override, "rev-parse", "HEAD")
                tree = self.git(
                    override, "rev-parse", "HEAD:tests/fixtures/projects/basic"
                )
                if mutation == "modified":
                    fixture.write_text("package modified\n", encoding="utf-8")
                elif mutation == "mode":
                    if os.name == "nt":
                        continue
                    fixture.chmod(fixture.stat().st_mode | 0o111)
                elif mutation == "missing":
                    fixture.unlink()
                elif mutation == "untracked":
                    (project / "src/extra.cj").write_text(
                        "package basic\n", encoding="utf-8"
                    )
                elif mutation == "symlink":
                    fixture.unlink()
                    fixture.symlink_to("../cjpm.toml")
                else:
                    if not hasattr(os, "mkfifo"):
                        self.skipTest("special-file fixture requires mkfifo")
                    fixture.unlink()
                    os.mkfifo(fixture)
                with self.assertRaises(ValueError):
                    fixture_snapshot.override_identity(project, commit, tree)

    def test_override_rejects_a_symlinked_project_root(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            override = root / "override"
            self.make_repo(override)
            project = override / "tests/fixtures/projects/basic"
            commit = self.git(override, "rev-parse", "HEAD")
            tree = self.git(
                override, "rev-parse", "HEAD:tests/fixtures/projects/basic"
            )
            linked = root / "linked-project"
            linked.symlink_to(project, target_is_directory=True)
            with self.assertRaisesRegex(ValueError, "canonical regular directory"):
                fixture_snapshot.override_identity(linked, commit, tree)


if __name__ == "__main__":
    unittest.main()
