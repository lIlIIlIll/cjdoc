#!/usr/bin/env python3
"""Collect a bounded, identity-labelled diagnostic bundle after a CI failure.

The bundle is evidence only. It never marks an output as an accepted baseline,
never rewrites goldens, and never turns a missing directory into a passing gate:
`if-no-files-found: error` must fail loudly if this script could not write.
"""

from __future__ import annotations

import argparse
import hashlib
import json
from pathlib import Path
import shutil
import sys

sys.dont_write_bytecode = True

DIAGNOSTICS_SCHEMA = "cjdoc.ci-diagnostics/1"
DEFAULT_MAX_BYTES = 33_554_432
DEFAULT_MAX_FILES = 400
ORIGIN = "failed acceptance output"


def sha256_file(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(block)
    return digest.hexdigest()


def _acceptable_source(source: Path, roots: list[Path]) -> bool:
    """A diagnostic candidate must be a regular non-symlink file under a scanned root.

    A symlink would let the bundle copy a file from outside both the stage root
    and the repository while labelling it acceptance output.
    """
    if source.is_symlink() or not source.is_file():
        return False
    resolved = source.resolve()
    for root in roots:
        try:
            if resolved.is_relative_to(root.resolve()):
                return True
        except OSError:
            continue
    return False


def candidate_files(repo: Path, target: Path) -> list[tuple[str, Path]]:
    """Enumerate the labelled failure inputs in a stable order.

    Only files that are physically inside `target` or the repository's golden
    directory are eligible; symlinks are rejected rather than followed.
    """
    allowed = [target, repo / "tests/fixtures/golden-v23"]
    candidates: list[tuple[str, Path]] = []
    for fixture in sorted({path.name for path in target.glob("*") if path.is_dir()}):
        fixture_root = target / fixture
        for label, relative in (("actual-first", "first/doc-ir/manifest.json"),
                                ("actual-second", "second/doc-ir/manifest.json")):
            path = fixture_root / relative
            if _acceptable_source(path, allowed):
                candidates.append((f"{fixture}/{label}", path))
        for stderr in sorted(fixture_root.glob("*.stderr")):
            if _acceptable_source(stderr, allowed):
                candidates.append((f"{fixture}/{stderr.name}", stderr))
        diff = fixture_root / "golden.diff"
        if _acceptable_source(diff, allowed):
            candidates.append((f"{fixture}/golden.diff", diff))
        expected = repo / "tests/fixtures/golden-v23" / fixture / "manifest.json"
        if _acceptable_source(expected, allowed):
            candidates.append((f"{fixture}/expected-golden", expected))
    # Stage records are `.json`; a live process-tree snapshot is plain text. Both
    # live directly in the evidence root and are labelled by their origin so the
    # bundle never presents a snapshot as acceptance output.
    for pattern in ("*.json", "*.txt"):
        for record in sorted(target.glob(pattern)):
            if _acceptable_source(record, [target]):
                candidates.append((f"stage-evidence/{record.name}", record))
    return candidates


def collect(repo: Path, targets: list[Path], out: Path, *,
            max_bytes: int = DEFAULT_MAX_BYTES, max_files: int = DEFAULT_MAX_FILES) -> dict:
    out.mkdir(parents=True, exist_ok=True)
    repository = repo.resolve()
    files: list[dict[str, object]] = []
    omitted: list[dict[str, object]] = []
    collected: set[str] = set()
    total = 0
    available = any(target.is_dir() for target in targets)
    for index, target in enumerate(targets):
        if not target.is_dir():
            continue
        # The golden directory is shared by every root, so the same expected file
        # must never be collected twice; identical sources collapse to one entry.
        prefix = "" if len(targets) == 1 else f"root{index}/"
        for label, source in candidate_files(repo, target):
            key = str(source.resolve())
            if key in collected:
                continue
            collected.add(key)
            size = source.stat().st_size
            if len(files) >= max_files:
                omitted.append({"label": label, "reason": "file budget exhausted"})
                continue
            if total + size > max_bytes:
                omitted.append({"label": label, "reason": "byte budget exhausted", "size": size})
                continue
            try:
                relative = source.resolve().relative_to(repository).as_posix()
            except ValueError:
                # A stage-private root lives outside the repository. Keeping its
                # path relative to that root preserves the fixture layout, so
                # same-named files such as docs.json cannot collide.
                try:
                    relative = "external/" + source.resolve().relative_to(
                        target.resolve()).as_posix()
                except ValueError:
                    relative = f"external/{source.name}"
            relative = f"{prefix}{relative}"
            destination = out / relative
            destination.parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(source, destination)
            files.append({"label": f"{prefix}{label}", "path": relative,
                          "sha256": sha256_file(destination), "size": size})
            total += size
    document = {
        "schemaVersion": DIAGNOSTICS_SCHEMA,
        "kind": "failure",
        "acceptedBaseline": False,
        "origin": ORIGIN,
        "available": available,
        "searchedRoots": [str(target) for target in targets],
        "files": files,
        "omitted": omitted,
        "limits": {"maxBytes": max_bytes, "maxFiles": max_files},
    }
    if not available:
        document["reason"] = "no acceptance output directory was produced by the failing run"
    (out / "diagnostics.json").write_text(
        json.dumps(document, ensure_ascii=False, indent=2, sort_keys=True) + "\n",
        encoding="utf-8", newline="\n")
    return document


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    commands = parser.add_subparsers(dest="command", required=True)
    collect_parser = commands.add_parser("collect")
    collect_parser.add_argument("--repo", type=Path, required=True)
    collect_parser.add_argument("--target", type=Path, action="append", required=True,
                               help="acceptance output root; repeat for stage-private roots")
    collect_parser.add_argument("--out", type=Path, required=True)
    collect_parser.add_argument("--max-bytes", type=int, default=DEFAULT_MAX_BYTES)
    collect_parser.add_argument("--max-files", type=int, default=DEFAULT_MAX_FILES)
    args = parser.parse_args()
    document = collect(args.repo, list(args.target), args.out,
                       max_bytes=args.max_bytes, max_files=args.max_files)
    # A missing acceptance directory is reported, never re-failed: the upload
    # step's `if-no-files-found: error` is what proves the bundle was written.
    print(f"diagnostics written: {len(document['files'])} files, "
          f"{len(document['omitted'])} omitted, acceptedBaseline=false")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
