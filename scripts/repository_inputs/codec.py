from __future__ import annotations

import shutil
import subprocess
import tempfile
from pathlib import Path

from .contracts import CURRENT_GOLDEN_VERSION, GOLDEN_NAMES

if __package__ == "repository_inputs":  # Imported by a direct script entry point.
    from safe_output_root import lexical_absolute, safe_regular_file
    from strict_json import strict_dumps, strict_load, strict_loads
else:
    from ..safe_output_root import lexical_absolute, safe_regular_file
    from ..strict_json import strict_dumps, strict_load, strict_loads


def resolve_binary(value: Path) -> Path:
    candidate = lexical_absolute(value)
    for executable in (candidate, Path(f"{candidate}.exe")):
        try:
            executable.lstat()
        except FileNotFoundError:
            continue
        return safe_regular_file(executable, description="Doc IR validation binary")
    raise ValueError(f"Doc IR validation binary does not exist: {candidate}")


def run_doc_ir_render(binary: Path, source: Path) -> bytes:
    try:
        result = subprocess.run(
            [str(binary), "render", "--input", str(source), "--format", "json", "--stdout"],
            capture_output=True, check=False, timeout=30,
        )
    except subprocess.TimeoutExpired as error:
        raise ValueError(f"Doc IR render validation timed out: {source}") from error
    if result.returncode != 0:
        detail = (result.stderr or result.stdout).decode("utf-8", "replace").strip()
        raise ValueError(f"Doc IR render validation failed for {source}: {detail}")
    try:
        value = strict_loads(result.stdout, description=f"Doc IR render output for {source}")
    except ValueError as error:
        raise ValueError(f"Doc IR render emitted invalid JSON for {source}: {error}") from error
    if not isinstance(value, dict) or value.get("schemaVersion") != f"cjdoc.doc-ir/{CURRENT_GOLDEN_VERSION}":
        raise ValueError(f"Doc IR render did not emit current Doc IR: {source}")
    return result.stdout


def _bundle_snapshot(root: Path) -> dict[str, bytes]:
    return {
        path.relative_to(root).as_posix(): path.read_bytes()
        for path in sorted(root.rglob("*"))
        if path.is_file()
    }


def verify_current_goldens(repo: Path, binary_value: Path) -> list[str]:
    """Exercise the repository's real yjson-backed Doc IR decoder on every current golden."""
    binary = resolve_binary(binary_value)
    verified: list[str] = []
    with tempfile.TemporaryDirectory(prefix="cjdoc-current-golden-") as temporary:
        work = Path(temporary).resolve()
        for name in GOLDEN_NAMES:
            relative = f"tests/fixtures/golden-v{CURRENT_GOLDEN_VERSION}/{name}"
            source = repo / relative
            verify_result = subprocess.run(
                [str(binary), "verify", "--input", str(source)],
                capture_output=True, check=False, timeout=30,
            )
            if verify_result.returncode != 0:
                detail = (verify_result.stderr or verify_result.stdout).decode("utf-8", "replace").strip()
                raise ValueError(f"current golden verify failed for {relative}: {detail}")
            run_doc_ir_render(binary, source)
            roundtrip = work / f"rt-{name}"
            render_result = subprocess.run(
                [str(binary), "render", "--input", str(source), "--format", "json", "--output", str(roundtrip)],
                capture_output=True, check=False, timeout=30,
            )
            if render_result.returncode != 0:
                detail = (render_result.stderr or render_result.stdout).decode("utf-8", "replace").strip()
                raise ValueError(f"current golden render failed for {relative}: {detail}")
            if _bundle_snapshot(roundtrip / "doc-ir") != _bundle_snapshot(source):
                raise ValueError(f"current golden is not an exact strict round-trip: {relative}")
            verified.append(f"{relative}/manifest.json")

        corrupt_dir = work / "missing-generator"
        shutil.copytree(repo / f"tests/fixtures/golden-v{CURRENT_GOLDEN_VERSION}/basic", corrupt_dir)
        manifest_path = corrupt_dir / "manifest.json"
        corrupted = strict_load(manifest_path, description="current corruption regression source")
        if not isinstance(corrupted, dict) or "generator" not in corrupted:
            raise ValueError("current corruption regression source is malformed")
        del corrupted["generator"]
        manifest_path.write_text(
            strict_dumps(corrupted, ensure_ascii=False, sort_keys=True) + "\n",
            encoding="utf-8", newline="\n",
        )
        try:
            result = subprocess.run(
                [str(binary), "render", "--input", str(corrupt_dir),
                 "--format", "json", "--stdout"],
                capture_output=True, check=False, timeout=30,
            )
        except subprocess.TimeoutExpired as error:
            raise ValueError("corrupt current Doc IR rejection timed out") from error
        if result.returncode == 0:
            raise ValueError("yjson-backed Doc IR validation accepted a missing required field")
    return verified
