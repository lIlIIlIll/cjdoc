#!/usr/bin/env python3
"""Prove the native runner's degradation reporting, then run it outside the checkout.

* The installed `cjpm test` with no worker and no wrapper must print the
  test process's own count, attributed to every selected fallback case.
* The strict wrapper must reject a real degradation. The same selected case
  is allowed to finish in reporting mode so both paths can be compared.
* The provisioned unit suite must run from an unrelated directory without a
  project-root environment variable or any degradation.

Usage: check_native_environment.py --repo REPO [--unit-target DIR]
"""
from __future__ import annotations

import argparse
from dataclasses import dataclass
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile

DEGRADED = "CJDOC_TEST_DEGRADED "
VERIFIED = "CJDOC_TEST_VERIFIED "
# Merged SDK status output can precede a native marker on the same line.
# The record still has to match the expected case and reason in full.
DEGRADED_TOTAL = re.compile(r"CJDOC_TEST_DEGRADED_TOTAL ([0-9]+)$", re.MULTILINE)
VERIFIED_TOTAL = re.compile(r"CJDOC_TEST_VERIFIED_TOTAL ([0-9]+)$", re.MULTILINE)
REFUSAL = "CJDOC_TEST_PLATFORM_REFUSAL "
SUMMARY = re.compile(r"PASSED: (\d+), SKIPPED: (\d+), ERROR: (\d+)")
TALLY = re.compile(r"Native test requirements — verified: (\d+) / degraded: (\d+)")
WORKER_CASE = "extensionTargetsKeepPackageIdentityWhenNamesCollide"
EXAMPLE_LINK_CASE = "ExampleCompilerTest.runExamplePinsItsStandardOutput"
EXAMPLE_LINK_CONTROL = "CJDOC_TEST_PROVE_EXAMPLE_LINK_FAILURE"
FIXTURE_REPLAY_CASE = "RendererSafetyTest.frozenSourceOnlyOldParseRendersItsAnnotationReason"
BINARY_REPLAY_CASE = "CodeHighlightExternalTest.realBinaryHighlightsPinnedAdapterWhenProvisioned"
RAW_DEGRADED_CASES = {
    WORKER_CASE: "missing CJDOC_CHIR_WORKER",
    "explicitChirCompilesStructuredSourceAndKeepsCurrentDocIr": "missing CJDOC_CHIR_WORKER",
    "chirSemanticFixtureUsesStructuredPackageRecords": "missing CJDOC_CHIR_WORKER",
    "chirDoesNotMixSameLogicalPathsAcrossModules": "missing CJDOC_CHIR_WORKER",
    "builtinCfgValidationKeepsUserConditionalChirAndRejectsMismatches": "missing CJDOC_CHIR_WORKER",
    "failedChirCompilationPreservesSourceDeclarations": "missing CJDOC_CHIR_WORKER",
    "quotedCompilerOptionKeysPreserveManifestGuardSemantics": "missing CJDOC_CHIR_WORKER",
    "realBinaryHighlightsPinnedAdapterWhenProvisioned": "pinned Highlight.js adapter or Node is unavailable",
}
# Set by the wrapper for the run that consumes an already-built unit target.
REUSE_TARGET = "CJDOC_TEST_WRAPPER_UNIT_TARGET"


def native_records(output: str, marker: str) -> list[str]:
    return [line[offset:] for line in output.splitlines()
            if (offset := line.find(marker)) >= 0]


@dataclass(frozen=True)
class RequirementTally:
    verified: int
    degraded: int
    reporters: int


def validated_requirement_tally(output: str, *, require_total: bool) -> RequirementTally:
    degraded = DEGRADED_TOTAL.findall(output)
    verified = VERIFIED_TOTAL.findall(output)
    if require_total and not degraded:
        raise ValueError("no native suite reported its own degradation count")
    if len(verified) != len(degraded):
        raise ValueError("native suites did not report both verified and degraded counts")
    verified_count, degraded_count = sum(map(int, verified)), sum(map(int, degraded))
    for total, marker, label in ((verified_count, VERIFIED, "verification"),
                                 (degraded_count, DEGRADED, "degradation")):
        records = len(native_records(output, marker))
        if total != records:
            raise ValueError(f"the suites reported {total} {label}(s) but printed {records} record(s)")
    return RequirementTally(verified_count, degraded_count, len(degraded))


def executable(directory: Path, name: str) -> Path:
    path = directory / (name + (".exe" if os.name == "nt" else ""))
    if not path.is_file():
        raise ValueError(f"missing built executable: {name}")
    return path


def test_binaries(target: Path) -> list[Path]:
    """The main package and every `cjdoc.*` package executable the unit target holds.

    `std.testrunner` also lives in that directory and is a runner, not a suite, so the
    selection names the module's own binaries exactly as the module is named.
    """
    for directory in (target / "mock" / "release" / "unittest_bin",
                      target / "release" / "unittest_bin"):
        if not directory.is_dir():
            continue
        selected = [executable(directory, "cjdoc")]
        suffix = ".exe" if os.name == "nt" else ""
        selected += [path for path in sorted(directory.glob("cjdoc.*" + suffix))
                     if path.is_file() and os.access(path, os.X_OK)]
        return selected
    raise ValueError(f"no unittest_bin under {target}")


def run_tests(binary: Path, cwd: Path, env: dict[str, str], *, case: str | None = None):
    args = [str(binary), "--parallel=1", "--no-progress", "--no-color", "--no-capture-output"]
    if case is not None:
        args.append(f"--filter={case}")
    result = subprocess.run(args, cwd=cwd, env=env, stdout=subprocess.PIPE,
                            stderr=subprocess.STDOUT, text=True, timeout=30 if case is not None else None)
    matches = SUMMARY.findall(result.stdout)
    if result.returncode != 0 or not matches or any(int(row[2]) for row in matches):
        print(result.stdout, end="", file=sys.stderr)
        raise ValueError(f"standalone native tests failed: {binary.name}")
    degradations = native_records(result.stdout, DEGRADED)
    refusals = native_records(result.stdout, REFUSAL)
    # The package that owns the recorder always emits both totals, even zero.
    # Other packages need not emit either; each observed total must match its records.
    tally = validated_requirement_tally(result.stdout, require_total=False)
    passed, skipped, _ = map(int, matches[-1])
    return (passed, skipped), degradations, refusals, tally


def degrade_free_environment() -> dict[str, str]:
    """The host environment minus the project root the old wrapper injected.

    Removing it is the point: a fixture that still needed `CJDOC_TEST_ROOT` would
    fail here rather than look green because this script supplied it.
    """
    environment = dict(os.environ)
    environment.pop("CJDOC_TEST_ROOT", None)
    environment.pop("GITHUB_WORKSPACE", None)
    environment.pop("CJDOC_TEST_PROVE_MISSING_WORKER", None)
    environment.pop(EXAMPLE_LINK_CONTROL, None)
    return environment


def qualify_fixture_checkout(repo: Path, suite_directory: Path, elsewhere: Path) -> None:
    """Neither the executable's checkout nor the CI workspace owns the build inputs."""
    competing = elsewhere / "competing-checkout"
    fixture = competing / "tests/fixtures/golden-v23/basic/manifest.json"
    fixture.parent.mkdir(parents=True)
    fixture.write_text("not the build checkout's Doc IR\n", encoding="utf-8")
    (competing / "src").mkdir()
    shutil.copyfile(repo / "cjpm.toml", competing / "cjpm.toml")
    shutil.copyfile(repo / "src/main.cj", competing / "src/main.cj")
    # A nearby candidate exists and is executable but cannot generate the
    # highlighted document that the selected test checks through the real CLI.
    wrong_binary = competing / "target/release/bin" / executable(repo / "target/release/bin", "main").name
    wrong_binary.parent.mkdir(parents=True)
    wrong_binary.write_bytes(b"not the build checkout's CLI\n")
    wrong_binary.chmod(0o755)
    environment = dict(degrade_free_environment(), GITHUB_WORKSPACE=str(competing))
    for suite, case in (("cjdoc.render", FIXTURE_REPLAY_CASE), ("cjdoc", BINARY_REPLAY_CASE)):
        original = executable(suite_directory, suite)
        relocated = competing / original.name
        shutil.copy2(original, relocated)
        counts, degraded, refused, totals = run_tests(relocated, elsewhere, environment, case=case)
        if counts[0] != 1 or degraded or refused:
            raise ValueError(f"relocated {suite} did not verify {case} from the build checkout")
        if case == BINARY_REPLAY_CASE and totals.verified != 1:
            raise ValueError("relocated CLI test did not verify the highlighted document")
    print("competing checkout: relocated renderer read the build checkout's golden fixture")
    print("competing checkout: relocated root suite ran the build checkout's CLI")


def qualify_direct(repo: Path, target: Path, elsewhere: Path) -> None:
    """Compare each native suite from the checkout and an unrelated working directory."""
    worker = executable(repo / "target/release/bin", "chir-worker-main")
    environment = dict(degrade_free_environment(), CJDOC_CHIR_WORKER=str(worker))
    passed = 0
    skipped = 0
    verified = 0
    degradations = []
    refusals = []
    reported = 0
    recorded_by_suite = 0
    for test in test_binaries(target):
        baseline, baseline_records, baseline_refused, baseline_totals = run_tests(test, repo, environment)
        if baseline_records or baseline_totals.degraded:
            raise ValueError(f"{test.name}: repository-cwd run left required behavior unverified "
                             f"({len(baseline_records)} degradation records, {baseline_totals.degraded} reported)")
        counts, records, refused, totals = run_tests(test, elsewhere, environment)
        if counts != baseline:
            raise ValueError(f"{test.name}: unrelated cwd reported {counts[0]} passed, "
                             f"{counts[1]} skipped; repo cwd reported {baseline[0]} passed, "
                             f"{baseline[1]} skipped")
        if refused != baseline_refused or totals.reporters != baseline_totals.reporters:
            raise ValueError(f"{test.name}: cwd runs reported different platform refusals or suite tally coverage")
        if totals.verified != baseline_totals.verified:
            raise ValueError(f"{test.name}: cwd runs reported different verified counts")
        if refused and environment.get("CJDOC_TEST_PLATFORM_REFUSALS") == "forbidden":
            raise ValueError(f"{test.name}: cwd runs reported platform refusals where execution is required")
        passed += counts[0]
        skipped += counts[1]
        degradations.extend(records)
        refusals.extend(refused)
        verified += totals.verified
        reported += totals.degraded
        if totals.reporters:
            recorded_by_suite += 1
    for record in degradations:
        print(record, file=sys.stderr)
    for record in refusals:
        print(record, file=sys.stderr)
    print(f"unrelated cwd: {passed} passed; degraded: {len(degradations)}; "
          f"suite reported: {reported} from {recorded_by_suite} binary(ies); "
          f"platform refusals: {len(refusals)}; skipped: {skipped} (matches repo cwd)")
    print(f"Native test requirements — verified: {verified} / degraded: {reported}")
    if passed <= 1:
        raise ValueError("the unrelated-cwd run did not exercise the native suite")
    if recorded_by_suite < 1:
        raise ValueError("no native suite reported its own degradation count")
    if verified < 1:
        raise ValueError("the unrelated-cwd run reported no verified requirements")
    if reported != len(degradations):
        raise ValueError(f"the suites reported {reported} degradation(s) "
                         f"but printed {len(degradations)} record(s)")
    if degradations:
        raise ValueError("the unrelated-cwd run left required behavior unverified")


def run_wrapper_control(repo: Path, target: Path, elsewhere: Path,
                        *extra: str) -> subprocess.CompletedProcess[str]:
    """One filtered case through the wrapper with the CHIR worker removed."""
    environment = degrade_free_environment()
    environment.pop("CJDOC_CHIR_WORKER", None)
    environment[REUSE_TARGET] = str(target)
    # Suppress the wrapper's own control so this run reports a tally instead of
    # starting a second control of itself.
    environment["CJDOC_TEST_MISSING_WORKER_CONTROL"] = "1"
    # The control is about the degradation tally, so the platform-refusal policy that
    # the full run applies must not decide this smaller run's outcome.
    environment["CJDOC_TEST_PLATFORM_REFUSALS"] = ""
    environment["RUNNER_TEMP"] = str(elsewhere)
    environment["GITHUB_WORKSPACE"] = str(repo)
    for assignment in extra:
        key, _, value = assignment.partition("=")
        environment[key] = value
    script = repo / "scripts" / "with_sts_cjpm.sh"
    return subprocess.run(
        ["bash", "-c", f'set -euo pipefail; . "$0"; cjpm test --skip-build --jobs 1 '
                       f'--parallel 1 --no-progress --no-capture-output --filter="*.{WORKER_CASE}"',
         str(script)],
        cwd=repo, env=environment, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)


def qualify_raw_cjpm(repo: Path, target: Path, elsewhere: Path, *, missing_path: bool = False) -> None:
    """The SDK itself must expose every selected passing-but-degraded case."""
    environment = degrade_free_environment()
    if missing_path:
        environment["CJDOC_CHIR_WORKER"] = str(elsewhere / "absent-worker")
    else:
        environment.pop("CJDOC_CHIR_WORKER", None)
    environment["CJDOC_TEST_HIGHLIGHT_ADAPTER"] = str(elsewhere / "absent-highlight-adapter.mjs")
    cjpm = environment.get("CJDOC_REAL_CJPM")
    if not cjpm:
        raise ValueError("CJDOC_REAL_CJPM must identify the installed SDK package manager")
    pattern = ",".join(f"*.{case}" for case in RAW_DEGRADED_CASES)
    result = subprocess.run(
        ["bash", "-c", 'exec "$CJDOC_REAL_CJPM" "$@"', "cjpm", "test",
         "--skip-build", "--target-dir", str(target), "--jobs", "1",
         "--parallel", "1", "--no-progress", "--no-color", f"--filter={pattern}"],
        cwd=repo, env=environment, stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT, text=True)
    tally = validated_requirement_tally(result.stdout, require_total=True)
    summary = SUMMARY.findall(result.stdout)
    records = native_records(result.stdout, DEGRADED)
    expected = [f"{DEGRADED}{case}: {reason}" for case, reason in RAW_DEGRADED_CASES.items()]
    if (result.returncode != 0 or not summary or int(summary[-1][0]) != len(expected)
            or tally.verified != 0 or tally.degraded != len(expected) or sorted(records) != sorted(expected)):
        print(result.stdout, end="", file=sys.stderr)
        raise ValueError("unwrapped cjpm test did not report the selected degradations")
    worker = "nonexistent worker path" if missing_path else "missing worker"
    print(f"{worker} and highlight adapter: unwrapped cjpm test — degraded: {tally.degraded}")


def qualify_wrapper(repo: Path, target: Path, elsewhere: Path) -> None:
    """The negative control, through the wrapper whose tally CI reads.

    Removing the worker makes the selected case take its documented fallback.
    The wrapper must report a non-zero count for the selected fallback case
    and refuse the same run when strict verification is enabled.
    """
    reporting = run_wrapper_control(repo, target, elsewhere, "CJDOC_TEST_REQUIRE_VERIFIED=0")
    tally = TALLY.search(reporting.stdout)
    if reporting.returncode != 0 or tally is None:
        print(reporting.stdout, end="", file=sys.stderr)
        raise ValueError("the wrapper did not report a degradation tally for the missing worker")
    verified, total = map(int, tally.groups())
    attributed = reporting.stdout.count(f"{DEGRADED}{WORKER_CASE}: ")
    suite_tally = validated_requirement_tally(reporting.stdout, require_total=True)
    print(f"missing worker: wrapper tally {total}; selected case records {attributed}")
    if verified != 0 or total != 1 or attributed != 1:
        print(reporting.stdout, end="", file=sys.stderr)
        raise ValueError(f"the missing-worker control reported {total} degradation(s), "
                         f"{attributed} for {WORKER_CASE}")
    if (suite_tally.verified, suite_tally.degraded) != (verified, total):
        raise ValueError("the wrapper's tally disagrees with the native requirement counts")
    strict = run_wrapper_control(repo, target, elsewhere, "CJDOC_TEST_REQUIRE_VERIFIED=1")
    strict_tally = TALLY.search(strict.stdout)
    if (strict.returncode != 1 or strict_tally is None or strict_tally.groups() != tally.groups()
            or f"native suite left required behavior unverified: {total} degradation record(s)"
            not in strict.stdout):
        print(strict.stdout, end="", file=sys.stderr)
        raise ValueError("strict verification did not reject the same reported degradation")
    print("missing worker: strict verification rejected the same run")
    provisioned = run_wrapper_control(repo, target, elsewhere, "CJDOC_TEST_REQUIRE_VERIFIED=1",
                                      f"CJDOC_CHIR_WORKER={executable(repo / 'target/release/bin', 'chir-worker-main')}")
    good_tally = TALLY.search(provisioned.stdout)
    records = native_records(provisioned.stdout, VERIFIED)
    if (provisioned.returncode != 0 or good_tally is None or good_tally.groups() != ("1", "0")
            or records != [VERIFIED + WORKER_CASE]):
        print(provisioned.stdout, end="", file=sys.stderr)
        raise ValueError("the installed worker did not verify the selected requirement exactly once")
    print("installed worker: selected case verified 1 / degraded 0")


def qualify_example_link_failure(suite: Path, elsewhere: Path) -> None:
    environment = degrade_free_environment()
    environment[EXAMPLE_LINK_CONTROL] = "1"
    counts, degradations, refusals, totals = run_tests(suite, elsewhere, environment, case=EXAMPLE_LINK_CASE)
    prefix = f"{DEGRADED}runExamplePinsItsStandardOutput/link-failure: CJDOC3074 outside the address-space refusal:"
    # The runner reports every non-selected case as skipped.
    if counts[0] != 1 or totals.verified or totals.degraded != 1 or refusals or len(degradations) != 1 or not (
            degradations[0].startswith(prefix) and "cjdoc_test_link_failure_sentinel" in degradations[0]):
        raise ValueError("the real example linker failure was not reported as exactly one degradation")
    print("example link failure: actual linker diagnostic reported one degradation, no platform refusal")


def qualify_highlight_dependencies(repo: Path, suite: Path, elsewhere: Path) -> None:
    environment = degrade_free_environment()
    adapter = Path(environment.get("CJDOC_TEST_HIGHLIGHT_ADAPTER", repo / "tools/highlight/adapter.mjs"))
    # Keep the real sibling installation present so an existence-only check cannot pass.
    modules = adapter.parent / "node_modules"
    if not (modules / "highlight.js").is_dir():
        raise ValueError("the highlight directory control requires the installed dependency")
    case = BINARY_REPLAY_CASE.split(".")[-1]
    expected = f"{DEGRADED}{case}: {RAW_DEGRADED_CASES[case]}"

    def require_degradation(label: str, env: dict[str, str]) -> None:
        counts, degraded, refused, totals = run_tests(suite, elsewhere, env, case=BINARY_REPLAY_CASE)
        if counts[0] != 1 or degraded != [expected] or refused or totals.verified or totals.degraded != 1:
            raise ValueError(f"{label} was not reported as one named degradation")

    for key in ("CJDOC_TEST_HIGHLIGHT_ADAPTER", "CJDOC_HIGHLIGHT_NODE"):
        require_degradation(f"{key} directory", {**environment, key: str(modules)})

    if os.name != "posix":
        return
    node = environment.pop("CJDOC_HIGHLIGHT_NODE", None)
    if node is None:
        node = shutil.which("node")
    if not node:
        raise ValueError("the highlight PATH control requires an installed Node executable")
    blocked = elsewhere / "blocked-node"
    available = elsewhere / "available-node"
    blocked.mkdir()
    available.mkdir()
    invalid = blocked / "node"
    invalid.write_bytes(b"not executable\n")
    invalid.chmod(0o600)
    (available / "node").symlink_to(Path(node).resolve(strict=True))
    search = os.pathsep.join((str(blocked), str(available)))
    counts, degraded, refused, totals = run_tests(
        suite, elsewhere, dict(environment, PATH=search), case=BINARY_REPLAY_CASE)
    if counts[0] != 1 or degraded or refused or totals.verified != 1 or totals.degraded:
        raise ValueError("a non-executable PATH entry prevented verification through the Node symlink")
    require_degradation("non-executable Node alone on PATH", dict(environment, PATH=str(blocked)))
    require_degradation("non-executable Node override",
                        dict(environment, PATH=str(available), CJDOC_HIGHLIGHT_NODE=str(invalid)))


def qualify_tests(repo: Path, target: Path) -> None:
    environment = os.environ
    if "RUNNER_TEMP" not in environment:
        raise ValueError("RUNNER_TEMP is required for the out-of-checkout run")
    with tempfile.TemporaryDirectory(prefix="cjdoc-test-cwd-", dir=environment["RUNNER_TEMP"]) as temporary:
        elsewhere = Path(temporary).resolve()
        qualify_raw_cjpm(repo, target, elsewhere)
        qualify_raw_cjpm(repo, target, elsewhere, missing_path=True)
        qualify_wrapper(repo, target, elsewhere)
        suite_directory = test_binaries(target)[0].parent
        root_suite = executable(suite_directory, "cjdoc")
        qualify_example_link_failure(root_suite, elsewhere)
        qualify_highlight_dependencies(repo, root_suite, elsewhere)
        qualify_fixture_checkout(repo, suite_directory, elsewhere)
        qualify_direct(repo, target, elsewhere)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--repo", type=Path, default=Path(__file__).resolve().parents[1])
    parser.add_argument("--unit-target", type=Path, help=argparse.SUPPRESS)
    parser.add_argument("--requirement-log", type=Path, help=argparse.SUPPRESS)
    parser.add_argument("--require-total", action="store_true", help=argparse.SUPPRESS)
    args = parser.parse_args()
    if args.requirement_log is not None:
        text = args.requirement_log.read_text(encoding="utf-8", errors="replace")
        tally = validated_requirement_tally(text, require_total=args.require_total)
        print(tally.verified, tally.degraded)
        return 0
    repo = args.repo.resolve(strict=True)
    if args.unit_target is not None:
        qualify_tests(repo, args.unit_target.resolve(strict=True))
        return 0
    if "GITHUB_WORKSPACE" not in os.environ or "RUNNER_TEMP" not in os.environ:
        raise ValueError("the wrapper proof needs GITHUB_WORKSPACE and RUNNER_TEMP")
    return subprocess.run(
        ["bash", "-c", "exec cjpm test --jobs 1 --no-run"],
        cwd=repo,
        env=dict(os.environ, CJDOC_TEST_PROVE_ENVIRONMENT="1",
                 CJDOC_TEST_PROVE_MISSING_WORKER="1")).returncode


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except (OSError, ValueError) as error:
        raise SystemExit(f"native environment: {error}") from error
