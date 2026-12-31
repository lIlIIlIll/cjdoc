#!/usr/bin/env python3
"""Generate a real Cangjie repository twice and verify deterministic artifacts."""

from __future__ import annotations

import argparse
import hashlib
import json
import os
from pathlib import Path, PurePosixPath
import subprocess
import sys
import tempfile
import time

sys.dont_write_bytecode = True

try:
    from .repository_inputs.contracts import CURRENT_GOLDEN_VERSION
    from .safe_output_root import safe_output_file, safe_regular_file
    from .source_identity import source_identity as capture_source_identity
    from .strict_json import strict_dumps, strict_loads
except ImportError:  # Direct script execution.
    from repository_inputs.contracts import CURRENT_GOLDEN_VERSION
    from safe_output_root import safe_output_file, safe_regular_file
    from source_identity import source_identity as capture_source_identity
    from strict_json import strict_dumps, strict_loads


def file_sha256(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(block)
    return digest.hexdigest()


def tree_digests(root: Path) -> dict[str, str]:
    result: dict[str, str] = {}
    for path in sorted(root.rglob("*")):
        if path.is_symlink():
            raise ValueError(f"generated artifact is a symlink: {path}")
        if path.is_file():
            result[path.relative_to(root).as_posix()] = file_sha256(path)
    return result


def run(command: list[str], cwd: Path) -> subprocess.CompletedProcess[str]:
    result = subprocess.run(
        command, cwd=cwd, text=True, capture_output=True, check=False,
        env={**os.environ, "PYTHONDONTWRITEBYTECODE": "1"},
    )
    if result.returncode != 0:
        rendered = " ".join(command)
        raise RuntimeError(
            f"command failed ({result.returncode}): {rendered}\n"
            f"stdout:\n{result.stdout[-4000:]}\nstderr:\n{result.stderr[-4000:]}"
        )
    return result


def source_commit(repo: Path, *, allow_dirty: bool = False) -> str | None:
    identity = capture_source_identity(repo, allow_dirty=allow_dirty)
    return identity["headCommit"] if identity["trustedCommit"] else None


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


def validate_doc_ir_bundle(binary: Path, bundle: Path, minimum: int, repo: Path) -> dict[str, object]:
    run([str(binary), "verify", "--input", str(bundle)], repo)
    manifest_path = safe_regular_file(
        bundle / "manifest.json", description="real-repository Doc IR manifest"
    )
    manifest = strict_loads(
        manifest_path.read_text(encoding="utf-8"), description="real-repository Doc IR manifest"
    )
    if not isinstance(manifest, dict) or manifest.get("schemaVersion") != (
        f"cjdoc.doc-ir-manifest/{CURRENT_GOLDEN_VERSION}"
    ):
        raise ValueError(f"real repository emitted non-current Doc IR manifest: {bundle}")

    summary = manifest.get("summary")
    declaration_count = summary.get("declarationCount") if isinstance(summary, dict) else None
    diagnostic_count = summary.get("diagnosticCount") if isinstance(summary, dict) else None
    if type(declaration_count) is not int or declaration_count < minimum:
        raise ValueError(f"real repository declaration floor was not met: {repo}")
    if type(diagnostic_count) is not int or diagnostic_count < 0:
        raise ValueError(f"real repository diagnostics are malformed: {repo}")

    shards = manifest.get("shards")
    if not isinstance(shards, list):
        raise ValueError(f"real repository Doc IR manifest has no shard list: {bundle}")
    observed_diagnostics = 0
    errors = 0
    for shard in shards:
        if not isinstance(shard, dict) or shard.get("role") != "diagnostics":
            continue
        shard_path = shard.get("path")
        if not isinstance(shard_path, str):
            raise ValueError(f"real repository diagnostics shard has no path: {bundle}")
        relative = PurePosixPath(shard_path)
        if relative.is_absolute() or not relative.parts or ".." in relative.parts or "\\" in shard_path:
            raise ValueError(f"real repository diagnostics shard path is unsafe: {shard_path}")
        diagnostics_path = safe_regular_file(
            bundle.joinpath(*relative.parts), description="real-repository diagnostics shard"
        )
        data = strict_loads(
            diagnostics_path.read_text(encoding="utf-8"),
            description="real-repository diagnostics shard",
        )
        diagnostics = data.get("diagnostics") if isinstance(data, dict) else None
        if not isinstance(diagnostics, list):
            raise ValueError(f"real repository diagnostics are malformed: {shard_path}")
        observed_diagnostics += len(diagnostics)
        errors += sum(
            item.get("severity") == "error"
            for item in diagnostics
            if isinstance(item, dict)
        )
    if observed_diagnostics != diagnostic_count:
        raise ValueError(f"real repository diagnostics count does not match its manifest: {repo}")
    if errors:
        raise ValueError(f"real repository produced {errors} error diagnostics: {repo}")
    return {
        "status": manifest.get("status"),
        "declarations": declaration_count,
        "diagnostics": diagnostic_count,
    }


def main() -> int:
    repo = Path(__file__).resolve().parent.parent
    parser = argparse.ArgumentParser()
    parser.add_argument("--binary", type=Path, default=repo / "target/release/bin/main")
    parser.add_argument("--project", action="append", type=Path, default=[])
    parser.add_argument("--min-declarations", type=int, default=1)
    parser.add_argument("--evidence", type=Path,
                        default=repo / "target/release-evidence/real-repository.json")
    parser.add_argument("--allow-dirty", action="store_true",
                        help="emit explicitly untrusted dirty/unversioned source identities")
    args = parser.parse_args()
    try:
        binary = resolve_binary(args.binary)
        projects = [
            Path(os.path.abspath(os.fspath(path)))
            for path in (args.project or [repo])
        ]
        if args.min_declarations < 1:
            raise ValueError("--min-declarations must be positive")
        for project in projects:
            if not (project / "cjpm.toml").is_file():
                raise ValueError(f"not a cjpm project/workspace: {project}")

        repository_identity = capture_source_identity(repo, allow_dirty=args.allow_dirty)
        project_identities = [
            capture_source_identity(project, allow_dirty=args.allow_dirty)
            for project in projects
        ]
        binary_sha256 = file_sha256(binary)

        evidence_path = safe_output_file(
            args.evidence, description="real-repository evidence"
        )
        evidence_path.unlink(missing_ok=True)
        evidence_root = evidence_path.parent
        summaries: list[dict[str, object]] = []
        with tempfile.TemporaryDirectory(prefix="real-repository-", dir=evidence_root) as temporary:
            work = Path(temporary)
            for index, project in enumerate(projects):
                outputs = [work / f"project-{index}-first", work / f"project-{index}-second"]
                started = time.perf_counter()
                stderr: list[str] = []
                for run_index, output in enumerate(outputs):
                    result = run([
                        str(binary), "generate", "--project", str(project),
                        "--format", "json", "--format", "html",
                        "--output", str(output), "--no-cache",
                    ], repo)
                    stderr.append(result.stderr)
                    if run_index == 0:
                        # Validate immediately so malformed HTML fails before the
                        # second no-cache run; byte equality below covers outputs[1].
                        run([sys.executable, str(repo / "scripts/validate_html_site.py"),
                             str(output / "html")], repo)
                first = tree_digests(outputs[0])
                second = tree_digests(outputs[1])
                if first != second:
                    missing = sorted(set(first) ^ set(second))
                    changed = sorted(path for path in set(first) & set(second)
                                     if first[path] != second[path])
                    raise ValueError(
                        f"non-deterministic output for {project}: missing={missing}, changed={changed}"
                    )
                bundle = outputs[0] / "doc-ir"
                if not (bundle / "manifest.json").is_file():
                    raise ValueError(f"real repository did not emit Doc IR manifest: {project}")
                if (outputs[0] / "docs.json").exists():
                    raise ValueError(f"real repository unexpectedly emitted legacy docs.json: {project}")
                bundle_summary = validate_doc_ir_bundle(
                    binary, bundle, args.min_declarations, repo
                )
                summaries.append({
                    "project": "." if project == repo else project.name,
                    **bundle_summary,
                    "artifactCount": len(first),
                    "docsSha256": first.get("doc-ir/manifest.json"),
                    "elapsedMs": round((time.perf_counter() - started) * 1000),
                    "sourceIdentity": project_identities[index],
                })
        if capture_source_identity(repo, allow_dirty=args.allow_dirty) != repository_identity:
            raise ValueError("cjdoc repository identity changed during real-repository smoke")
        for project, expected_identity in zip(projects, project_identities):
            if capture_source_identity(project, allow_dirty=args.allow_dirty) != expected_identity:
                raise ValueError(f"project identity changed during real-repository smoke: {project}")
        if file_sha256(binary) != binary_sha256:
            raise ValueError("cjdoc binary changed during real-repository smoke")
        evidence = {
            "schemaVersion": "cjdoc.real-repository-smoke/1",
            "sourceCommit": repository_identity["headCommit"]
                if repository_identity["trustedCommit"] else None,
            "sourceIdentity": repository_identity,
            "binarySha256": binary_sha256,
            "projects": summaries,
        }
        atomic_json(evidence_path, evidence)
        print(json.dumps(evidence, ensure_ascii=False, sort_keys=True))
        return 0
    except (OSError, ValueError, RuntimeError, json.JSONDecodeError) as error:
        parser.error(str(error))


if __name__ == "__main__":
    raise SystemExit(main())
