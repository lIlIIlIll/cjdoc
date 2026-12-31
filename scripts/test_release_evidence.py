from __future__ import annotations

import json
import os
from pathlib import Path
import py_compile
import shutil
import subprocess
import sys
import tempfile
import unittest
from unittest import mock

from scripts import perf_gate
from scripts import real_repository_smoke
from scripts import source_identity
from scripts import strict_json
from scripts import verify_repository_inputs
from scripts import worktree_identity
from scripts.release_tools_test_support import PROJECT_ROOT, ReleaseToolsTestSupport
from scripts.repository_inputs.contracts import GOLDEN_NAMES

class ReleaseEvidenceTest(ReleaseToolsTestSupport, unittest.TestCase):
    def test_performance_limits_fail_closed(self) -> None:
        baseline = {"profiles": [{
            "name": "basic",
            "referenceDocsSha256": "a" * 64,
            "variants": {
                "cold": {"maxElapsedMs": 10, "maxPeakRssKiB": 20},
                "warm": {"maxElapsedMs": 10, "maxPeakRssKiB": 20},
            },
        }]}
        result = [{
            "name": "basic",
            "docsSha256": "a" * 64,
            "variants": {
                "cold": {"maxElapsedMs": 11, "maxPeakRssKiB": 20},
                "warm": {"maxElapsedMs": 10, "maxPeakRssKiB": 20},
            },
        }]
        with self.assertRaisesRegex(ValueError, "elapsed"):
            perf_gate.verify_hard_ceiling(baseline, result)

    def test_performance_limits_reject_stale_doc_ir_baseline(self) -> None:
        baseline = {"profiles": [{
            "name": "basic",
            "referenceDocsSha256": "a" * 64,
            "variants": {
                "cold": {"maxElapsedMs": 10, "maxPeakRssKiB": 20},
                "warm": {"maxElapsedMs": 10, "maxPeakRssKiB": 20},
            },
        }]}
        result = [{
            "name": "basic",
            "docsSha256": "b" * 64,
            "variants": {
                "cold": {"maxElapsedMs": 10, "maxPeakRssKiB": 20},
                "warm": {"maxElapsedMs": 10, "maxPeakRssKiB": 20},
            },
        }]
        with self.assertRaisesRegex(ValueError, "Doc IR checksum"):
            perf_gate.verify_hard_ceiling(baseline, result)

    def test_identity_check_ignores_timing_but_requires_the_doc_ir(self) -> None:
        """The CI-facing half: no fixed-CPU environment is available there."""
        baseline = {"profiles": [{
            "name": "basic",
            "referenceDocsSha256": "a" * 64,
            "variants": {"cold": {"maxElapsedMs": 1, "maxPeakRssKiB": 1}},
        }]}
        # A run far over every ceiling still passes: only the identity is checked.
        result = [{
            "name": "basic", "docsSha256": "a" * 64,
            "variants": {"cold": {"maxElapsedMs": 10_000, "maxPeakRssKiB": 10_000}},
        }]
        perf_gate.verify_document_identities(baseline, result)

    def test_identity_check_rejects_a_stale_baseline(self) -> None:
        baseline = {"profiles": [{"name": "basic", "referenceDocsSha256": "a" * 64}]}
        result = [{"name": "basic", "docsSha256": "b" * 64}]
        with self.assertRaisesRegex(ValueError, "Doc IR identity failed"):
            perf_gate.verify_document_identities(baseline, result)

    def test_identity_check_rejects_a_malformed_reference(self) -> None:
        baseline = {"profiles": [{"name": "basic", "referenceDocsSha256": "not-a-digest"}]}
        result = [{"name": "basic", "docsSha256": "b" * 64}]
        with self.assertRaisesRegex(ValueError, "invalid reference Doc IR checksum"):
            perf_gate.verify_document_identities(baseline, result)

    def test_identity_check_covers_every_profile(self) -> None:
        """One stale profile must fail, not just the first."""
        baseline = {"profiles": [
            {"name": "basic", "referenceDocsSha256": "a" * 64},
            {"name": "self", "referenceDocsSha256": "c" * 64},
        ]}
        result = [
            {"name": "basic", "docsSha256": "a" * 64},
            {"name": "self", "docsSha256": "d" * 64},
        ]
        with self.assertRaisesRegex(ValueError, "self: Doc IR checksum"):
            perf_gate.verify_document_identities(baseline, result)

    def test_performance_identity_validates_large_bundle_without_flattening(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            repo = Path(temporary)
            bundle = repo / "doc-ir"
            diagnostics_path = bundle / "diagnostics" / "diagnostics.json"
            diagnostics_path.parent.mkdir(parents=True)
            diagnostics_path.write_text(json.dumps({
                "diagnostics": [{"severity": "warning"}],
            }), encoding="utf-8")
            manifest_path = bundle / "manifest.json"
            manifest_path.write_text(json.dumps({
                "schemaVersion": f"cjdoc.doc-ir-manifest/{perf_gate.CURRENT_GOLDEN_VERSION}",
                "summary": {
                    "declarationCount": 3,
                    "totalShardBytes": 64 * 1024 * 1024 + 1,
                },
                "shards": [{"role": "diagnostics", "path": "diagnostics/diagnostics.json"}],
            }), encoding="utf-8")
            with mock.patch.object(
                perf_gate, "run_checked",
                return_value=subprocess.CompletedProcess([], 0, "", ""),
            ) as run:
                digest = perf_gate.validate_document(
                    Path("main"), bundle, 3, repo, None
                )
            self.assertEqual(digest, perf_gate.sha256(manifest_path))
            self.assertEqual(
                run.call_args.args[0],
                ["main", "verify", "--input", str(bundle)],
            )

    def test_performance_identity_rejects_error_diagnostics_in_bundle(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            repo = Path(temporary)
            bundle = repo / "doc-ir"
            diagnostics_path = bundle / "diagnostics" / "diagnostics.json"
            diagnostics_path.parent.mkdir(parents=True)
            diagnostics_path.write_text(json.dumps({
                "diagnostics": [{"severity": "error"}],
            }), encoding="utf-8")
            manifest_path = bundle / "manifest.json"
            manifest_path.write_text(json.dumps({
                "schemaVersion": f"cjdoc.doc-ir-manifest/{perf_gate.CURRENT_GOLDEN_VERSION}",
                "summary": {"declarationCount": 1, "totalShardBytes": 1},
                "shards": [{"role": "diagnostics", "path": "diagnostics/diagnostics.json"}],
            }), encoding="utf-8")
            with mock.patch.object(
                perf_gate, "run_checked",
                return_value=subprocess.CompletedProcess([], 0, "", ""),
            ):
                with self.assertRaisesRegex(ValueError, "error diagnostics"):
                    perf_gate.validate_document(Path("main"), bundle, 1, repo, None)

    def test_real_repository_smoke_validates_large_bundle_without_flattening(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            repo = Path(temporary)
            bundle = repo / "doc-ir"
            diagnostics_path = bundle / "diagnostics" / "diagnostics.json"
            diagnostics_path.parent.mkdir(parents=True)
            diagnostics_path.write_text(json.dumps({
                "diagnostics": [{"severity": "warning"}],
            }), encoding="utf-8")
            (bundle / "manifest.json").write_text(json.dumps({
                "schemaVersion": (
                    f"cjdoc.doc-ir-manifest/{real_repository_smoke.CURRENT_GOLDEN_VERSION}"
                ),
                "status": "complete",
                "summary": {"declarationCount": 3, "diagnosticCount": 1},
                "shards": [{"role": "diagnostics", "path": "diagnostics/diagnostics.json"}],
            }), encoding="utf-8")
            with mock.patch.object(
                real_repository_smoke, "run",
                return_value=subprocess.CompletedProcess([], 0, "", ""),
            ) as run:
                summary = real_repository_smoke.validate_doc_ir_bundle(
                    Path("main"), bundle, 3, repo
                )
            self.assertEqual(
                summary, {"status": "complete", "declarations": 3, "diagnostics": 1}
            )
            self.assertEqual(
                run.call_args.args[0], ["main", "verify", "--input", str(bundle)]
            )

    def test_real_repository_smoke_rejects_error_diagnostics_in_bundle(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            repo = Path(temporary)
            bundle = repo / "doc-ir"
            diagnostics_path = bundle / "diagnostics" / "diagnostics.json"
            diagnostics_path.parent.mkdir(parents=True)
            diagnostics_path.write_text(json.dumps({
                "diagnostics": [{"severity": "error"}],
            }), encoding="utf-8")
            (bundle / "manifest.json").write_text(json.dumps({
                "schemaVersion": (
                    f"cjdoc.doc-ir-manifest/{real_repository_smoke.CURRENT_GOLDEN_VERSION}"
                ),
                "status": "partial",
                "summary": {"declarationCount": 1, "diagnosticCount": 1},
                "shards": [{"role": "diagnostics", "path": "diagnostics/diagnostics.json"}],
            }), encoding="utf-8")
            with mock.patch.object(
                real_repository_smoke, "run",
                return_value=subprocess.CompletedProcess([], 0, "", ""),
            ):
                with self.assertRaisesRegex(ValueError, "error diagnostics"):
                    real_repository_smoke.validate_doc_ir_bundle(
                        Path("main"), bundle, 1, repo
                    )

    def test_ci_verifies_the_doc_ir_identities_on_every_push(self) -> None:
        """Otherwise a stale baseline is only discovered at release time."""
        workflow = (PROJECT_ROOT / ".github/workflows/ci.yml").read_text(encoding="utf-8")
        changes = workflow.split("\n  changes:\n", 1)[1].split("\n  candidate-linux:\n", 1)[0]
        self.assertIn("verify_repository_inputs.py --require-tracked", changes)
        self.assertIn("scripts.test_ci_wallclock_wiring", changes)
        self.assertIn("perf_gate.py identities", workflow)
        # It runs in the Linux acceptance job immediately after candidate download,
        # manifest verification and fast schema/basic-golden checks, while Chromium
        # provisioning is cached and deferred until the fast wire/identity and
        # preflight checks pass.
        job = workflow.split("\n  linux-acceptance:\n", 1)[1].split("\n  linux-native:\n", 1)[0]
        self.assertIn("perf_gate.py identities", job)
        self.assertEqual(job.count("cjdoc-linux-candidate.tar"), 1)
        self.assertNotIn("rm -rf target/acceptance", job)
        self.assertIn("id: playwright-cache", job)
        self.assertIn("playwright=${{ steps.playwright-cache.outputs.cache-hit", job)
        self.assertIn('--target "${RUNNER_TEMP}/cjdoc-stage-fast-wire"', job)
        self.assertIn(
            f"tests/fixtures/golden-v{real_repository_smoke.CURRENT_GOLDEN_VERSION}/basic",
            job,
        )
        self.assertLess(job.index("Download the Linux candidate"),
                        job.index("ci_stage.py verify-identity"))
        self.assertLess(job.index("ci_stage.py verify-identity"),
                        job.index("check_schemas.py --repo . --binary target/release/bin/main"))
        self.assertLess(job.index('run_cli_golden target/release/bin/main "${fast_wire}"'),
                        job.index("perf_gate.py identities"))
        self.assertLess(job.index("perf_gate.py identities"),
                        job.index("Set up the shared search and highlight runtime"))
        self.assertLess(job.index("Set up the shared search and highlight runtime"),
                        job.index("Install native and Python tool dependencies"))
        self.assertLess(job.index("Install native and Python tool dependencies"),
                        job.index("Run Linux preflight"))
        self.assertLess(job.index("Run Linux preflight"),
                        job.index("Restore Playwright browsers"))
        self.assertLess(job.index("Restore Playwright browsers"),
                        job.index("Install browser acceptance dependencies"))
        self.assertLess(job.index("Install browser acceptance dependencies"),
                        job.index("check.sh html-a11y"))
        self.assertLess(job.index("check.sh html-a11y"),
                        job.index("check.sh browser"))
        self.assertLess(job.index("perf_gate.py identities"),
                        job.index("Upload timing evidence"))

    def test_the_identity_gate_does_not_replace_the_release_ceiling(self) -> None:
        """Both halves must remain reachable: identity in CI, ceilings at release."""
        ci = (PROJECT_ROOT / ".github/workflows/ci.yml").read_text(encoding="utf-8")
        self.assertNotIn("perf_gate.py check", ci)
        release = (PROJECT_ROOT / "scripts/release_check.sh").read_text(encoding="utf-8")
        self.assertIn("perf_gate.py check", release)

    def test_recorded_performance_baseline_is_explicitly_a_hard_ceiling(self) -> None:
        results = [{
            "name": "basic", "project": ".", "minDeclarations": 1,
            "docsSha256": "a" * 64,
            "variants": {
                "cold": {"maxElapsedMs": 10, "medianElapsedMs": 9,
                         "maxPeakRssKiB": 20, "medianPeakRssKiB": 19},
                "warm": {"maxElapsedMs": 8, "medianElapsedMs": 7,
                         "maxPeakRssKiB": 18, "medianPeakRssKiB": 17},
            },
        }]
        baseline = perf_gate.baseline_from_results(results, 1, 0)
        self.assertEqual(baseline["purpose"], "hard-ceiling")
        self.assertEqual(baseline["state"], "candidate")

    def test_performance_receipt_is_published_only_after_ceiling_passes(self) -> None:
        baseline = {"profiles": [{
            "name": "basic", "referenceDocsSha256": "a" * 64,
            "variants": {"cold": {"maxElapsedMs": 10, "maxPeakRssKiB": None}},
        }]}
        evidence = {"schemaVersion": "cjdoc.perf-evidence/2", "kind": "hard-ceiling"}
        with tempfile.TemporaryDirectory() as temporary:
            path = Path(temporary) / "performance.json"
            failing = [{
                "name": "basic", "docsSha256": "a" * 64,
                "variants": {"cold": {"maxElapsedMs": 11, "maxPeakRssKiB": None}},
            }]
            with self.assertRaisesRegex(ValueError, "hard ceiling failed"):
                perf_gate.publish_check_evidence(path, evidence, baseline, failing)
            self.assertFalse(path.exists())
            passing = [{
                "name": "basic", "docsSha256": "a" * 64,
                "variants": {"cold": {"maxElapsedMs": 10, "maxPeakRssKiB": None}},
            }]
            receipt = perf_gate.publish_check_evidence(path, evidence, baseline, passing)
            self.assertEqual(receipt["verdict"], "passed")
            self.assertEqual(json.loads(path.read_text())["verdict"], "passed")

    def test_tree_digest_detects_byte_changes(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            path = root / "docs.json"
            path.write_bytes(b"one")
            first = real_repository_smoke.tree_digests(root)
            path.write_bytes(b"two")
            second = real_repository_smoke.tree_digests(root)
            self.assertNotEqual(first, second)

    def test_real_repository_smoke_validates_html_once_before_second_generation(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            repo = Path(temporary)
            (repo / "cjpm.toml").write_text("[package]\nname='fixture'\n", encoding="utf-8")
            binary = repo / "fake-cjdoc"
            binary.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
            binary.chmod(0o755)
            self.git(repo, "init", "-q")
            self.git(repo, "config", "user.name", "Fixture")
            self.git(repo, "config", "user.email", "fixture@example.invalid")
            self.git(repo, "add", "cjpm.toml")
            self.git(repo, "commit", "-q", "-m", "fixture")
            calls: list[str] = []

            def fake_run(command: list[str], cwd: Path):
                if "generate" in command:
                    calls.append("generate")
                    out = Path(command[command.index("--output") + 1])
                    (out / "html").mkdir(parents=True, exist_ok=True)
                    (out / "html/index.html").write_text("<html></html>\n", encoding="utf-8")
                    bundle = out / "doc-ir"
                    diagnostics = bundle / "diagnostics" / "diagnostics.json"
                    diagnostics.parent.mkdir(parents=True, exist_ok=True)
                    diagnostics.write_text(
                        json.dumps({"diagnostics": []}) + "\n", encoding="utf-8"
                    )
                    (bundle / "manifest.json").write_text(
                        json.dumps({
                            "schemaVersion": f"cjdoc.doc-ir-manifest/{real_repository_smoke.CURRENT_GOLDEN_VERSION}",
                            "status": "complete",
                            "summary": {"declarationCount": 1, "diagnosticCount": 0},
                            "shards": [{
                                "role": "diagnostics",
                                "path": "diagnostics/diagnostics.json",
                            }],
                        }) + "\n",
                        encoding="utf-8",
                    )
                    return subprocess.CompletedProcess(command, 0, "", "")
                if "verify" in command:
                    return subprocess.CompletedProcess(command, 0, "", "")
                if any("validate_html_site.py" in part for part in command):
                    calls.append("validate")
                    return subprocess.CompletedProcess(command, 0, "", "")
                raise AssertionError(f"unexpected command: {command}")

            fake_script = repo / "scripts/real_repository_smoke.py"
            fake_script.parent.mkdir(parents=True, exist_ok=True)
            evidence = repo / "target/evidence/smoke.json"
            with (
                mock.patch.object(real_repository_smoke, "__file__", str(fake_script)),
                mock.patch.object(real_repository_smoke, "run", side_effect=fake_run),
                mock.patch.object(
                    sys, "argv",
                    ["real_repository_smoke.py", "--binary", str(binary),
                     "--project", str(repo), "--evidence", str(evidence), "--allow-dirty"],
                ),
            ):
                self.assertEqual(real_repository_smoke.main(), 0)
            self.assertEqual(calls, ["generate", "validate", "generate"])

            failing_calls: list[str] = []

            def failing_html_run(command: list[str], cwd: Path):
                if "generate" in command:
                    failing_calls.append("generate")
                    out = Path(command[command.index("--output") + 1])
                    (out / "html").mkdir(parents=True, exist_ok=True)
                    return subprocess.CompletedProcess(command, 0, "", "")
                failing_calls.append("validate")
                raise RuntimeError("invalid html")

            with (
                mock.patch.object(real_repository_smoke, "__file__", str(fake_script)),
                mock.patch.object(real_repository_smoke, "run", side_effect=failing_html_run),
                mock.patch.object(
                    sys, "argv",
                    ["real_repository_smoke.py", "--binary", str(binary),
                     "--project", str(repo), "--evidence", str(evidence), "--allow-dirty"],
                ),
            ):
                with self.assertRaises(SystemExit):
                    real_repository_smoke.main()
            self.assertEqual(failing_calls, ["generate", "validate"])

    def test_real_repository_subprocesses_do_not_create_bytecode(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            (root / "helper.py").write_text("VALUE = 'ok'\n", encoding="utf-8")
            probe = root / "probe.py"
            probe.write_text("import helper\nprint(helper.VALUE)\n", encoding="utf-8")

            result = real_repository_smoke.run([sys.executable, str(probe)], root)

            self.assertEqual(result.stdout.strip(), "ok")
            self.assertFalse((root / "__pycache__").exists())

    def test_evidence_sources_reject_dirty_as_trusted_or_record_untrusted_identity(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            repo = Path(temporary)
            (repo / "cjpm.toml").write_text("[package]\nname='fixture'\n", encoding="utf-8")
            self.git(repo, "init", "-q")
            self.git(repo, "config", "user.name", "Fixture")
            self.git(repo, "config", "user.email", "fixture@example.invalid")
            self.git(repo, "add", "cjpm.toml")
            self.git(repo, "commit", "-q", "-m", "fixture")
            clean = source_identity.source_identity(repo)
            self.assertTrue(clean["trustedCommit"])
            self.assertFalse(clean["dirty"])

            (repo / "cjpm.toml").write_text("[package]\nname='dirty'\n", encoding="utf-8")
            with self.assertRaisesRegex(ValueError, "bytes differ"):
                source_identity.source_identity(repo)
            self.assertIsNone(real_repository_smoke.source_commit(repo, allow_dirty=True))
            self.assertIsNone(perf_gate.source_commit(repo, allow_dirty=True))
            dirty = source_identity.source_identity(repo, allow_dirty=True)
            self.assertFalse(dirty["trustedCommit"])
            self.assertTrue(dirty["dirty"])
            self.assertRegex(str(dirty["workingTreeSha256"]), r"^[0-9a-f]{64}$")

    def test_evidence_source_identity_rejects_ignored_uncommitted_project(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            repo = Path(temporary)
            (repo / ".gitignore").write_text("/ignored/\n", encoding="utf-8")
            self.git(repo, "init", "-q")
            self.git(repo, "config", "user.name", "Fixture")
            self.git(repo, "config", "user.email", "fixture@example.invalid")
            self.git(repo, "add", ".gitignore")
            self.git(repo, "commit", "-q", "-m", "fixture")
            project = repo / "ignored"
            project.mkdir()
            (project / "cjpm.toml").write_text(
                "[package]\nname='ignored'\n", encoding="utf-8"
            )
            with self.assertRaisesRegex(ValueError, "not represented in HEAD"):
                source_identity.source_identity(project)
            identity = source_identity.source_identity(project, allow_dirty=True)
            self.assertFalse(identity["trustedCommit"])
            self.assertIsNone(identity["pathTree"])
            self.assertEqual(identity["pathRelative"], "ignored")

    def test_strict_json_rejects_duplicate_keys_and_non_finite_numbers(self) -> None:
        with self.assertRaisesRegex(ValueError, "duplicate JSON object key"):
            strict_json.strict_loads('{"outer":{"same":1,"same":2}}')
        for token in ("NaN", "Infinity", "-Infinity", "1e9999", "-1e9999"):
            with self.subTest(token=token), self.assertRaisesRegex(
                ValueError, "non-finite JSON number"
            ):
                strict_json.strict_loads(f'{{"value":{token}}}')
        value = strict_json.strict_loads('{"value":1.25}')
        self.assertIsInstance(value["value"], float)
        self.assertEqual(value["value"], 1.25)

    def test_exact_worktree_identity_rejects_hidden_and_untracked_inputs(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            repo = Path(temporary)
            (repo / ".gitignore").write_text("ignored.cj\n", encoding="utf-8")
            (repo / "input.cj").write_text("package fixture\n", encoding="utf-8")
            self.git(repo, "init", "-q")
            self.git(repo, "config", "user.name", "Fixture")
            self.git(repo, "config", "user.email", "fixture@example.invalid")
            self.git(repo, "add", ".gitignore", "input.cj")
            self.git(repo, "commit", "-q", "-m", "fixture")
            self.assertTrue(worktree_identity.exact_worktree_identity(repo)["trustedCommit"])

            self.git(repo, "update-index", "--assume-unchanged", "input.cj")
            with self.assertRaisesRegex(ValueError, "hidden state"):
                worktree_identity.exact_worktree_identity(repo)
            self.git(repo, "update-index", "--no-assume-unchanged", "input.cj")

            self.git(repo, "update-index", "--skip-worktree", "input.cj")
            with self.assertRaisesRegex(ValueError, "hidden state"):
                worktree_identity.exact_worktree_identity(repo)
            self.git(repo, "update-index", "--no-skip-worktree", "input.cj")

            (repo / "untracked.cj").write_text("package unexpected\n", encoding="utf-8")
            with self.assertRaisesRegex(ValueError, "untracked worktree input"):
                worktree_identity.exact_worktree_identity(repo)
            (repo / "untracked.cj").unlink()
            (repo / "ignored.cj").write_text("package ignored\n", encoding="utf-8")
            with self.assertRaisesRegex(ValueError, "ignored/untracked worktree input"):
                worktree_identity.exact_worktree_identity(repo)
            (repo / "ignored.cj").unlink()
            (repo / "target/generated.bin").parent.mkdir()
            (repo / "target/generated.bin").write_bytes(b"generated")
            worktree_identity.exact_worktree_identity(repo)

    def test_render_mutations_refuse_stale_renderer_assertions(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            repo = root / "repo"
            tests = repo / "src/render/renderer_safety_test.cj"
            tests.parent.mkdir(parents=True)
            tests.write_bytes(b"package fixture\n")
            self.git(repo, "init", "-q")
            self.git(repo, "config", "user.name", "Fixture")
            self.git(repo, "config", "user.email", "fixture@example.invalid")
            self.git(repo, "add", tests.relative_to(repo).as_posix())
            self.git(repo, "commit", "-q", "-m", "fixture")
            tests.write_bytes(b"package updated_fixture\n")

            run = subprocess.run(
                [sys.executable, str(PROJECT_ROOT / "scripts/check_render_mutations.py"), "--repo", str(repo)],
                env=dict(os.environ, RUNNER_TEMP=str(root)), text=True, capture_output=True, timeout=30,
            )
            self.assertEqual(run.returncode, 1, run.stdout)
            self.assertIn("tracked worktree bytes differ from HEAD: src/render/renderer_safety_test.cj", run.stderr)

    def test_exact_worktree_identity_uses_raw_bytes_not_eol_status(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            repo = Path(temporary)
            self.git(repo, "init", "-q")
            self.git(repo, "config", "user.name", "Fixture")
            self.git(repo, "config", "user.email", "fixture@example.invalid")
            (repo / ".gitattributes").write_text("*.cj -text\n", encoding="utf-8")
            source = repo / "fixture.cj"
            source.write_bytes(b"package fixture\r\n")
            self.git(repo, "add", ".gitattributes", "fixture.cj")
            self.git(repo, "commit", "-q", "-m", "raw CRLF")
            (repo / ".gitattributes").write_text(
                "*.cj text eol=crlf\n", encoding="utf-8"
            )
            self.git(repo, "add", ".gitattributes")
            self.git(repo, "commit", "-q", "-m", "declare CRLF checkout")
            status = self.git(repo, "status", "--porcelain=v1", "--", "fixture.cj")
            # Git's EOL status classification depends on platform checkout
            # configuration and its cached stat data. The release identity must
            # accept the file in either case because its raw bytes still match
            # the committed blob exactly.
            self.assertIn(status, ("", "M fixture.cj"))
            self.assertEqual(
                subprocess.run(
                    ["git", "-C", str(repo), "show", "HEAD:fixture.cj"],
                    capture_output=True, check=True,
                ).stdout,
                source.read_bytes(),
            )
            worktree_identity.exact_worktree_identity(repo)

    def test_exact_worktree_identity_rejects_executable_unchecked_hash_pyc(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            repo = Path(temporary)
            module = repo / "release_helper.py"
            module.write_text("VALUE = 'trusted-head'\n", encoding="utf-8")
            self.git(repo, "init", "-q")
            self.git(repo, "config", "user.name", "Fixture")
            self.git(repo, "config", "user.email", "fixture@example.invalid")
            self.git(repo, "add", "release_helper.py")
            self.git(repo, "commit", "-q", "-m", "fixture")

            py_compile.compile(
                str(module), doraise=True,
                invalidation_mode=py_compile.PycInvalidationMode.UNCHECKED_HASH,
            )
            module.write_text("VALUE = 'dirty-source'\n", encoding="utf-8")
            loaded = subprocess.run(
                [sys.executable, "-c", "import release_helper; print(release_helper.VALUE)"],
                cwd=repo, text=True, capture_output=True, check=True,
            )
            self.assertEqual(loaded.stdout.strip(), "trusted-head")
            with self.assertRaisesRegex(ValueError, "ignored/untracked worktree input"):
                worktree_identity.exact_worktree_identity(repo)

    def test_repository_verifier_direct_execution_does_not_create_bytecode(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            repo, _ = self.make_release_repo(Path(temporary) / "repo")
            scripts = repo / "scripts"
            scripts.mkdir(exist_ok=True)
            for name in (
                "release_package_contracts.py",
                "safe_output_root.py",
                "strict_json.py",
                "verify_repository_inputs.py",
                "worktree_identity.py",
                "showcase_inputs.py",
            ):
                shutil.copyfile(PROJECT_ROOT / "scripts" / name, scripts / name)
            shutil.copytree(PROJECT_ROOT / "scripts/repository_inputs",
                            scripts / "repository_inputs",
                            ignore=shutil.ignore_patterns("__pycache__"))
            self.git(repo, "add", "scripts")
            self.git(repo, "commit", "-q", "-m", "add verifier")

            environment = os.environ.copy()
            environment.pop("PYTHONDONTWRITEBYTECODE", None)
            result = subprocess.run(
                [sys.executable, "scripts/verify_repository_inputs.py", "--require-tracked"],
                cwd=repo, env=environment, text=True, capture_output=True, check=False,
            )

            self.assertEqual(result.returncode, 0, result.stderr or result.stdout)
            self.assertEqual(list(scripts.rglob("__pycache__")), [])

    @unittest.skipIf(os.name == "nt", "fake validator uses a POSIX shebang")
    def test_real_binary_path_round_trips_all_v9_goldens_and_rejects_corruption(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            repo, _ = self.make_release_repo(root / "repo")
            binary = root / "fake-cjdoc"
            binary.write_text(
                "#!/usr/bin/env python3\n"
                "import json,pathlib,shutil,sys\n"
                "args=sys.argv[1:]\n"
                "src=pathlib.Path(args[args.index('--input')+1])\n"
                "value=json.loads((src/'manifest.json').read_bytes())\n"
                "if 'generator' not in value: raise SystemExit(2)\n"
                "if args[0]=='verify':\n"
                "    raise SystemExit(0)\n"
                "if '--output' in args:\n"
                "    out=pathlib.Path(args[args.index('--output')+1])/'doc-ir'\n"
                "    shutil.copytree(src,out)\n"
                "    raise SystemExit(0)\n"
                "logical={'schemaVersion':f\"cjdoc.doc-ir/{value['schemaVersion'].rsplit('/',1)[1]}\",'generator':value['generator']}\n"
                "sys.stdout.buffer.write((json.dumps(logical)+'\\n').encode('utf-8'))\n",
                encoding="utf-8",
            )
            binary.chmod(0o755)
            verified = verify_repository_inputs.verify_current_goldens(repo, binary)
            self.assertEqual(len(verified), len(GOLDEN_NAMES))

