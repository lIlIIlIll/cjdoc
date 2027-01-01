#!/usr/bin/env python3
"""Fixed-CPU measurements and a conservative hard-ceiling gate for cjdoc."""

from __future__ import annotations

import argparse
import hashlib
import json
import math
import os
from pathlib import Path
import platform
import re
import statistics
import subprocess
import sys
import tempfile
from typing import Any

sys.dont_write_bytecode = True

try:
    from .repository_inputs.contracts import CURRENT_GOLDEN_VERSION
    from .safe_output_root import safe_output_file, safe_regular_file
    from .source_identity import source_identity as capture_source_identity
    from .strict_json import strict_dumps, strict_load, strict_loads
except ImportError:  # Direct script execution.
    from repository_inputs.contracts import CURRENT_GOLDEN_VERSION
    from safe_output_root import safe_output_file, safe_regular_file
    from source_identity import source_identity as capture_source_identity
    from strict_json import strict_dumps, strict_load, strict_loads

PROFILE_NAME = re.compile(r"^[a-z0-9][a-z0-9-]*$")


def sha256(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(block)
    return digest.hexdigest()


def atomic_json(path: Path, value: object) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile("w", encoding="utf-8", dir=path.parent,
                                     prefix=f".{path.name}.", delete=False) as stream:
        stream.write(strict_dumps(value, ensure_ascii=False, indent=2, sort_keys=True))
        stream.write("\n")
        temporary = Path(stream.name)
    os.replace(temporary, path)


def resolve_binary(value: Path) -> Path:
    candidate = Path(os.path.abspath(os.fspath(value)))
    for executable in (candidate, Path(f"{candidate}.exe")):
        try:
            executable.lstat()
        except FileNotFoundError:
            continue
        return safe_regular_file(executable, description="cjdoc binary")
    raise ValueError(f"cjdoc binary does not exist: {candidate}")


def command_version(command: str) -> str | None:
    try:
        result = subprocess.run([command, "-v"], text=True, capture_output=True,
                                check=False, timeout=10)
    except (OSError, subprocess.TimeoutExpired):
        return None
    text = (result.stdout or result.stderr).strip().splitlines()
    return text[0] if result.returncode == 0 and text else None


def source_commit(repo: Path, *, allow_dirty: bool = False) -> str | None:
    identity = capture_source_identity(repo, allow_dirty=allow_dirty)
    return identity["headCommit"] if identity["trustedCommit"] else None


def measurement_environment(cpu: int | None) -> dict[str, Any]:
    return {
        "platform": platform.platform(),
        "python": platform.python_version(),
        "cjc": command_version("cjc"),
        "cjpm": command_version("cjpm"),
        "fixedCpu": cpu,
    }


def fixed_cpu() -> int | None:
    if not hasattr(os, "sched_getaffinity"):
        return None
    allowed = os.sched_getaffinity(0)
    return min(allowed) if allowed else None


def affinity_preexec(cpu: int | None):
    if cpu is None or not hasattr(os, "sched_setaffinity"):
        return None

    def pin() -> None:
        os.sched_setaffinity(0, {cpu})

    return pin


def run_checked(command: list[str], cwd: Path, cpu: int | None) -> subprocess.CompletedProcess[str]:
    result = subprocess.run(command, cwd=cwd, text=True, capture_output=True, check=False,
                            env={**os.environ, "PYTHONHASHSEED": "0"},
                            preexec_fn=affinity_preexec(cpu))
    if result.returncode != 0:
        raise RuntimeError(
            f"command failed ({result.returncode}): {' '.join(command)}\n"
            f"stdout:\n{result.stdout[-4000:]}\nstderr:\n{result.stderr[-4000:]}"
        )
    return result


def parse_profile(value: str, repo: Path) -> dict[str, Any]:
    if "=" not in value:
        raise ValueError("--profile must be NAME=PROJECT")
    name, raw_path = value.split("=", 1)
    if not PROFILE_NAME.fullmatch(name):
        raise ValueError(f"invalid profile name: {name!r}")
    project = Path(raw_path)
    if not project.is_absolute():
        project = repo / project
    project = Path(os.path.abspath(os.fspath(project)))
    if not (project / "cjpm.toml").is_file():
        raise ValueError(f"profile is not a cjpm project/workspace: {project}")
    stored = "." if project == repo else os.path.relpath(project, repo).replace(os.sep, "/")
    return {"name": name, "project": stored, "minDeclarations": 1,
            "resolvedProject": project}


def load_profiles(baseline: dict[str, Any], repo: Path) -> list[dict[str, Any]]:
    raw_profiles = baseline.get("profiles")
    if not isinstance(raw_profiles, list) or len(raw_profiles) < 2:
        raise ValueError("performance baseline must contain at least two profiles")
    result: list[dict[str, Any]] = []
    names: set[str] = set()
    for raw in raw_profiles:
        if not isinstance(raw, dict):
            raise ValueError("performance profile must be an object")
        name = raw.get("name")
        project_value = raw.get("project")
        minimum = raw.get("minDeclarations")
        if not isinstance(name, str) or not PROFILE_NAME.fullmatch(name) or name in names:
            raise ValueError("performance profile names must be unique safe identifiers")
        if not isinstance(project_value, str) or not isinstance(minimum, int) or minimum < 1:
            raise ValueError(f"invalid performance profile: {name}")
        project = Path(os.path.abspath(os.fspath(repo / project_value)))
        if not (project / "cjpm.toml").is_file():
            raise ValueError(f"performance project is missing: {project_value}")
        names.add(name)
        result.append({**raw, "resolvedProject": project})
    return result


def read_measurement(stdout: str) -> dict[str, int | None]:
    lines = [line for line in stdout.splitlines() if line.strip()]
    if not lines:
        raise ValueError("measure_command.py produced no result")
    value = strict_loads(lines[-1], description="measurement result")
    elapsed = value.get("elapsedMs")
    rss = value.get("peakRssKiB")
    if not isinstance(elapsed, int) or elapsed < 0:
        raise ValueError("invalid elapsedMs measurement")
    if rss is not None and (not isinstance(rss, int) or rss < 0):
        raise ValueError("invalid peakRssKiB measurement")
    return {"elapsedMs": elapsed, "peakRssKiB": rss}


def validate_document(binary: Path, bundle: Path, minimum: int, repo: Path,
                      cpu: int | None) -> str:
    manifest_path = bundle / "manifest.json"
    if not manifest_path.is_file():
        raise ValueError(f"performance run did not emit Doc IR manifest: {manifest_path}")
    if (bundle.parent / "docs.json").exists():
        raise ValueError("performance run unexpectedly emitted legacy docs.json")
    run_checked([
        str(binary), "verify", "--input", str(bundle),
    ], repo, cpu)
    manifest_path = safe_regular_file(manifest_path, description="performance Doc IR manifest")
    manifest = strict_load(manifest_path, description="performance Doc IR manifest")
    if not isinstance(manifest, dict) or manifest.get("schemaVersion") != (
        f"cjdoc.doc-ir-manifest/{CURRENT_GOLDEN_VERSION}"
    ):
        raise ValueError("performance run emitted a non-current Doc IR manifest")
    summary = manifest.get("summary")
    declarations = summary.get("declarationCount") if isinstance(summary, dict) else None
    if type(declarations) is not int or declarations < minimum:
        raise ValueError("performance run did not meet its declaration floor")
    shards = manifest.get("shards")
    if not isinstance(shards, list):
        raise ValueError("performance Doc IR manifest has no shard list")
    for shard in shards:
        if not isinstance(shard, dict):
            raise ValueError("performance Doc IR manifest has a malformed shard")
        if shard.get("role") != "diagnostics":
            continue
        shard_path = shard.get("path")
        if not isinstance(shard_path, str):
            raise ValueError("performance diagnostics shard has no path")
        diagnostics_path = safe_regular_file(
            bundle / shard_path, description="performance diagnostics shard"
        )
        diagnostics_shard = strict_load(diagnostics_path, description="performance diagnostics shard")
        diagnostics = diagnostics_shard.get("diagnostics") if isinstance(diagnostics_shard, dict) else None
        if not isinstance(diagnostics, list) or any(
            isinstance(item, dict) and item.get("severity") == "error" for item in diagnostics
        ):
            raise ValueError("performance run emitted error diagnostics")
    return sha256(manifest_path)


def measure_profiles(binary: Path, profiles: list[dict[str, Any]], cycles: int,
                     repo: Path, work: Path, cpu: int | None) -> list[dict[str, Any]]:
    if cycles < 1 or cycles > 10:
        raise ValueError("cycles must be between 1 and 10")
    results: list[dict[str, Any]] = []
    measure = repo / "scripts/measure_command.py"
    for profile in profiles:
        name = profile["name"]
        project = profile["resolvedProject"]
        minimum = profile["minDeclarations"]
        profile_root = work / name
        cache = profile_root / "warm-cache"
        prewarm = profile_root / "prewarm"
        run_checked([
            str(binary), "generate", "--project", str(project), "--format", "json",
            "--output", str(prewarm), "--cache-dir", str(cache), "--jobs", "1",
        ], repo, cpu)
        reference_checksum = validate_document(binary, prewarm / "doc-ir", minimum, repo, cpu)
        variants: dict[str, list[dict[str, int | None]]] = {"cold": [], "warm": []}
        order = ["cold", "warm", "warm", "cold"] * cycles
        for run_index, variant in enumerate(order):
            output = profile_root / f"run-{run_index:02d}-{variant}"
            command = [
                sys.executable, str(measure), str(binary), "generate",
                "--project", str(project), "--format", "json", "--output", str(output),
                "--jobs", "1",
            ]
            if variant == "cold":
                command.append("--no-cache")
            else:
                command.extend(["--cache-dir", str(cache)])
            measured = read_measurement(run_checked(command, repo, cpu).stdout)
            checksum = validate_document(binary, output / "doc-ir", minimum, repo, cpu)
            if checksum != reference_checksum:
                raise ValueError(f"{name}/{variant} output checksum changed across ABBA runs")
            variants[variant].append(measured)

        summary: dict[str, Any] = {
            "name": name,
            "project": profile["project"],
            "minDeclarations": minimum,
            "docsSha256": reference_checksum,
            "variants": {},
        }
        for variant, samples in variants.items():
            elapsed = [sample["elapsedMs"] for sample in samples]
            rss = [sample["peakRssKiB"] for sample in samples
                   if sample["peakRssKiB"] is not None]
            summary["variants"][variant] = {
                "samples": samples,
                "medianElapsedMs": round(statistics.median(elapsed)),
                "maxElapsedMs": max(elapsed),
                "medianPeakRssKiB": round(statistics.median(rss)) if rss else None,
                "maxPeakRssKiB": max(rss) if rss else None,
            }
        results.append(summary)
    return results


def baseline_from_results(results: list[dict[str, Any]], cycles: int,
                          cpu: int | None) -> dict[str, Any]:
    profiles: list[dict[str, Any]] = []
    for result in results:
        variants: dict[str, Any] = {}
        for name, measured in result["variants"].items():
            elapsed_limit = max(1000, math.ceil(measured["maxElapsedMs"] * 3.0))
            rss_value = measured["maxPeakRssKiB"]
            variants[name] = {
                "baselineMedianElapsedMs": measured["medianElapsedMs"],
                "baselineMedianPeakRssKiB": measured["medianPeakRssKiB"],
                "maxElapsedMs": elapsed_limit,
                "maxPeakRssKiB": None if rss_value is None else math.ceil(rss_value * 2.0),
            }
        profiles.append({
            "name": result["name"],
            "project": result["project"],
            "minDeclarations": result["minDeclarations"],
            "referenceDocsSha256": result["docsSha256"],
            "variants": variants,
        })
    return {
        "schemaVersion": "cjdoc.perf-baseline/1",
        "state": "candidate",
        "purpose": "hard-ceiling",
        "method": "fixed-cpu mirrored cold/warm order; fresh output per sample; SHA-256 identity",
        "cycles": cycles,
        "referenceEnvironment": measurement_environment(cpu),
        "profiles": profiles,
    }


def verify_hard_ceiling(baseline: dict[str, Any], results: list[dict[str, Any]]) -> None:
    expected = {profile["name"]: profile for profile in baseline["profiles"]}
    failures: list[str] = []
    for result in results:
        profile = expected[result["name"]]
        reference_checksum = profile.get("referenceDocsSha256")
        if not isinstance(reference_checksum, str) or not re.fullmatch(r"[0-9a-f]{64}", reference_checksum):
            failures.append(f"{result['name']}: invalid reference Doc IR checksum")
        elif result.get("docsSha256") != reference_checksum:
            failures.append(
                f"{result['name']}: Doc IR checksum {result.get('docsSha256')} != {reference_checksum}"
            )
        for variant, measured in result["variants"].items():
            limits = profile.get("variants", {}).get(variant)
            if not isinstance(limits, dict):
                failures.append(f"{result['name']}/{variant}: missing limits")
                continue
            elapsed_limit = limits.get("maxElapsedMs")
            rss_limit = limits.get("maxPeakRssKiB")
            if not isinstance(elapsed_limit, int) or elapsed_limit < 1:
                failures.append(f"{result['name']}/{variant}: invalid elapsed limit")
            elif measured["maxElapsedMs"] > elapsed_limit:
                failures.append(
                    f"{result['name']}/{variant}: elapsed {measured['maxElapsedMs']} > {elapsed_limit} ms"
                )
            measured_rss = measured["maxPeakRssKiB"]
            if rss_limit is not None:
                if not isinstance(rss_limit, int) or rss_limit < 1:
                    failures.append(f"{result['name']}/{variant}: invalid RSS limit")
                elif measured_rss is None:
                    failures.append(f"{result['name']}/{variant}: RSS is unavailable")
                elif measured_rss > rss_limit:
                    failures.append(
                        f"{result['name']}/{variant}: RSS {measured_rss} > {rss_limit} KiB"
                    )
    if failures:
        raise ValueError("performance hard ceiling failed:\n" + "\n".join(failures))


def verify_document_identities(baseline: dict[str, Any], results: list[dict[str, Any]]) -> None:
    """Check only that each profile emits the baseline's Doc IR.

    Separate from `verify_hard_ceiling` on purpose: the checksum is a property of
    the generator's output and is identical on any machine, while the elapsed/RSS
    ceilings are calibrated against a fixed-CPU reference environment. Running the
    identity half in ordinary CI catches a stale baseline or changed output at the
    point the change lands, instead of only at release time under a tag.
    """
    expected = {profile["name"]: profile for profile in baseline["profiles"]}
    failures: list[str] = []
    for result in results:
        profile = expected[result["name"]]
        reference_checksum = profile.get("referenceDocsSha256")
        if not isinstance(reference_checksum, str) or not re.fullmatch(r"[0-9a-f]{64}", reference_checksum):
            failures.append(f"{result['name']}: invalid reference Doc IR checksum")
        elif result.get("docsSha256") != reference_checksum:
            failures.append(
                f"{result['name']}: Doc IR checksum {result.get('docsSha256')} != {reference_checksum}"
            )
    if failures:
        raise ValueError("performance Doc IR identity failed:\n" + "\n".join(failures))


def measure_identities(binary: Path, profiles: list[dict[str, Any]], repo: Path,
                       work: Path, cpu: int | None) -> list[dict[str, Any]]:
    """Generate each profile once and report its Doc IR checksum.

    Deliberately no timing: this is the CI-facing half of the gate.
    Disable source caching so this read does not dirty a guarded profile tree.
    """
    results: list[dict[str, Any]] = []
    for profile in profiles:
        name = profile["name"]
        output = work / name
        run_checked([
            str(binary), "generate", "--project", str(profile["resolvedProject"]),
            "--format", "json", "--output", str(output), "--jobs", "1", "--no-cache",
        ], repo, cpu)
        results.append({
            "name": name,
            "project": profile["project"],
            "minDeclarations": profile["minDeclarations"],
            "docsSha256": validate_document(binary, output / "doc-ir", profile["minDeclarations"], repo, cpu),
            "variants": {},
        })
    return results


# Compatibility for existing callers; this remains an absolute ceiling check,
# never a comparable A/B regression verdict.
def verify_limits(baseline: dict[str, Any], results: list[dict[str, Any]]) -> None:
    verify_hard_ceiling(baseline, results)


def publish_check_evidence(path: Path, evidence: dict[str, Any],
                           baseline: dict[str, Any],
                           results: list[dict[str, Any]]) -> dict[str, Any]:
    """Publish a passed receipt only after every hard-ceiling check succeeds."""
    verify_hard_ceiling(baseline, results)
    passed = {**evidence, "verdict": "passed"}
    atomic_json(path, passed)
    return passed


def main() -> int:
    repo = Path(__file__).resolve().parent.parent
    parser = argparse.ArgumentParser()
    subparsers = parser.add_subparsers(dest="command", required=True)

    record = subparsers.add_parser("record")
    record.add_argument("--binary", type=Path, default=repo / "target/release/bin/main")
    record.add_argument("--profile", action="append", required=True)
    record.add_argument("--cycles", type=int, default=1)
    record.add_argument("--output", type=Path, required=True)
    record.add_argument("--evidence", type=Path)
    record.add_argument("--allow-dirty", action="store_true",
                        help="record explicitly untrusted dirty/unversioned identities")

    identities = subparsers.add_parser("identities")
    identities.add_argument("--binary", type=Path, default=repo / "target/release/bin/main")
    identities.add_argument("--baseline", type=Path, default=repo / "tests/perf/baseline.json")
    identities.add_argument("--evidence", type=Path,
                            default=repo / "target/release-evidence/perf-identities.json")
    identities.add_argument("--allow-candidate", action="store_true")

    check = subparsers.add_parser("check")
    check.add_argument("--binary", type=Path, default=repo / "target/release/bin/main")
    check.add_argument("--baseline", type=Path, default=repo / "tests/perf/baseline.json")
    check.add_argument("--evidence", type=Path,
                       default=repo / "target/release-evidence/performance.json")
    check.add_argument("--allow-candidate", action="store_true")
    check.add_argument("--allow-dirty", action="store_true",
                       help="emit explicitly untrusted dirty/unversioned identities")

    args = parser.parse_args()
    try:
        binary = resolve_binary(args.binary)
        cpu = fixed_cpu()
        if platform.system() == "Linux" and cpu is None:
            raise ValueError("Linux performance gate could not select a fixed CPU")
        if args.command == "identities":
            baseline_path = safe_regular_file(args.baseline, description="performance baseline")
            baseline = strict_load(baseline_path, description="performance baseline")
            if baseline.get("schemaVersion") != "cjdoc.perf-baseline/1":
                raise ValueError("unknown performance baseline schema")
            if baseline.get("state") != "frozen" and not args.allow_candidate:
                raise ValueError("performance baseline is not frozen")
            if baseline.get("purpose") != "hard-ceiling":
                raise ValueError("performance baseline must declare purpose hard-ceiling")
            profiles = load_profiles(baseline, repo)
            evidence_path = safe_output_file(args.evidence, description="performance identity evidence")
            evidence_path.unlink(missing_ok=True)
            repository_identity = capture_source_identity(repo, allow_dirty=False)
            with tempfile.TemporaryDirectory(prefix="identities-", dir=evidence_path.parent) as temporary:
                results = measure_identities(binary, profiles, repo, Path(temporary), cpu)
            verify_document_identities(baseline, results)
            evidence = {
                "schemaVersion": "cjdoc.perf-identities/1",
                "kind": "identity-only",
                "note": "elapsed/RSS ceilings are checked by `perf_gate.py check`, "
                        "which needs the fixed-CPU reference environment",
                "sourceCommit": repository_identity["headCommit"]
                    if repository_identity["trustedCommit"] else None,
                "binarySha256": sha256(binary),
                "profiles": [{"name": result["name"], "docsSha256": result["docsSha256"]}
                             for result in results],
                "verdict": "passed",
            }
            atomic_json(evidence_path, evidence)
            print(json.dumps(evidence, ensure_ascii=False, sort_keys=True))
            return 0
        if args.command == "record":
            profiles = [parse_profile(value, repo) for value in args.profile]
            if len(profiles) < 2:
                raise ValueError("record requires at least two profiles")
            cycles = args.cycles
            evidence_path = safe_output_file(
                args.evidence or args.output.with_suffix(".evidence.json"),
                description="performance evidence",
            )
            baseline_output = safe_output_file(
                args.output, description="performance baseline candidate"
            )
            baseline = None
        else:
            baseline_path = safe_regular_file(
                args.baseline, description="performance baseline"
            )
            baseline = strict_load(baseline_path, description="performance baseline")
            if baseline.get("schemaVersion") != "cjdoc.perf-baseline/1":
                raise ValueError("unknown performance baseline schema")
            if baseline.get("state") != "frozen" and not args.allow_candidate:
                raise ValueError("performance baseline is not frozen")
            if baseline.get("purpose") != "hard-ceiling":
                raise ValueError("performance baseline must declare purpose hard-ceiling")
            cycles = baseline.get("cycles")
            if not isinstance(cycles, int):
                raise ValueError("baseline cycles must be an integer")
            profiles = load_profiles(baseline, repo)
            evidence_path = safe_output_file(
                args.evidence, description="performance evidence"
            )

        evidence_path.unlink(missing_ok=True)
        repository_identity = capture_source_identity(repo, allow_dirty=args.allow_dirty)
        project_identities = [
            capture_source_identity(profile["resolvedProject"], allow_dirty=args.allow_dirty)
            for profile in profiles
        ]
        binary_sha256 = sha256(binary)
        with tempfile.TemporaryDirectory(prefix="performance-", dir=evidence_path.parent) as temporary:
            results = measure_profiles(binary, profiles, cycles, repo, Path(temporary), cpu)
        if capture_source_identity(repo, allow_dirty=args.allow_dirty) != repository_identity:
            raise ValueError("cjdoc repository identity changed during performance measurement")
        for profile, expected_identity in zip(profiles, project_identities):
            if capture_source_identity(
                profile["resolvedProject"], allow_dirty=args.allow_dirty
            ) != expected_identity:
                raise ValueError(
                    f"performance project identity changed during measurement: {profile['name']}"
                )
        if sha256(binary) != binary_sha256:
            raise ValueError("cjdoc binary changed during performance measurement")
        for result, identity in zip(results, project_identities):
            result["sourceIdentity"] = identity
        environment = measurement_environment(cpu)
        evidence = {
            "schemaVersion": "cjdoc.perf-evidence/2",
            "kind": "ceiling-calibration" if args.command == "record" else "hard-ceiling",
            "regressionEvidence": False,
            "sourceCommit": repository_identity["headCommit"]
                if repository_identity["trustedCommit"] else None,
            "sourceIdentity": repository_identity,
            "binarySha256": binary_sha256,
            "environment": environment,
            "referenceEnvironmentComparable": (
                baseline is not None and baseline.get("referenceEnvironment") == environment
            ),
            "cycles": cycles,
            "profiles": results,
        }
        if args.command == "record":
            evidence = {**evidence, "verdict": "candidate"}
            atomic_json(evidence_path, evidence)
            atomic_json(baseline_output, baseline_from_results(results, cycles, cpu))
        else:
            evidence = publish_check_evidence(evidence_path, evidence, baseline, results)
        print(json.dumps(evidence, ensure_ascii=False, sort_keys=True))
        return 0
    except (OSError, ValueError, RuntimeError, json.JSONDecodeError) as error:
        parser.error(str(error))


if __name__ == "__main__":
    raise SystemExit(main())
