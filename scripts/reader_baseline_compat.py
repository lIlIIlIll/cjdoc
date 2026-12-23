#!/usr/bin/env python3
"""Defer reader-scale comparison until the pinned baseline can match this corpus."""
from __future__ import annotations

import argparse
import hashlib
import json
from pathlib import Path
import subprocess
import sys
import tempfile

sys.dont_write_bytecode = True
try:
    from .reader_corpus import generate_corpus
except ImportError:
    from reader_corpus import generate_corpus

REPO = Path(__file__).resolve().parent.parent
CANONICAL_TAGS = {"requires", "guarantees"}
TRANSITION_PROFILES = (
    "docs/maintainer/reader-scale-docs-173-177.json",
    "docs/maintainer/reader-scale-presentation-readable-api.json",
    "docs/maintainer/reader-scale-readable-api.json",
)
PROBE_MANIFEST = """[package]
name = "reader_tag_probe"
version = "0.1.0"
"""
PROBE_SOURCE = """package reader_tag_probe

/**
 * Probe canonical behavior contract tags.
 * @requires value >= 0
 * @guarantees returns value
 */
public func probe(value: Int64): Int64 { value }
"""


def supports_canonical_tags(binary: Path, workdir: Path) -> tuple[bool, str]:
    with tempfile.TemporaryDirectory(prefix="tag-probe-", dir=workdir) as directory:
        project = Path(directory)
        (project / "src").mkdir()
        (project / "cjpm.toml").write_text(PROBE_MANIFEST, encoding="utf-8")
        (project / "src/main.cj").write_text(PROBE_SOURCE, encoding="utf-8")
        result = subprocess.run(
            [str(binary), "generate", "--project", str(project), "--format", "json",
             "--stdout", "--no-cache"],
            capture_output=True, text=True, timeout=120,
        )
        if result.returncode != 0:
            raise RuntimeError("baseline tag probe failed with exit code " + str(result.returncode))
        try:
            document = json.loads(result.stdout)
        except json.JSONDecodeError as error:
            raise RuntimeError("baseline tag probe did not return JSON: " + str(error)) from error
        for declaration in document.get("declarations", []):
            if declaration.get("name") != "probe":
                continue
            names = {tag.get("name") for tag in (declaration.get("documentation") or {}).get("tags", [])}
            if CANONICAL_TAGS <= names:
                return True, ""
            return False, "baseline parser does not recognize @requires/@guarantees as contract tags"
        raise RuntimeError("baseline tag probe did not produce the probe declaration")


def profiles_compatible(repo: Path, manifest_file: Path) -> tuple[bool, str]:
    manifest = json.loads(manifest_file.read_text(encoding="utf-8"))
    manifest_sha = hashlib.sha256(manifest_file.read_bytes()).hexdigest()
    for relative in TRANSITION_PROFILES:
        profile = json.loads((repo / relative).read_text(encoding="utf-8"))
        for key, expected in (("recipe", manifest["recipe"]),
                              ("sourceSha256", manifest["sourceSha256"]),
                              ("taskManifestSha256", manifest_sha)):
            if profile.get(key) != expected:
                return False, relative + ": " + key + " differs from the generated corpus"
    return True, ""


def write_not_comparable(output: Path, reasons: list[str]) -> None:
    result = {"schemaVersion": "cjdoc.reader-comparison/1", "status": "not-comparable", "pass": False,
              "reasons": reasons,
              "semantics": "baseline refresh required after canonical contract tag migration; comparison was not run"}
    output.write_text(json.dumps(result, ensure_ascii=False, indent=2, sort_keys=True) + "\n", encoding="utf-8")


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--repo", type=Path, default=REPO)
    parser.add_argument("--baseline-binary", required=True, type=Path)
    parser.add_argument("--corpus", choices=("1000", "10000", "50000", "external"), default="1000")
    parser.add_argument("--workdir", required=True, type=Path)
    parser.add_argument("--comparison-output", type=Path)
    args = parser.parse_args()
    args.workdir.mkdir(parents=True, exist_ok=True)
    reasons = []
    compatible, reason = supports_canonical_tags(args.baseline_binary, args.workdir)
    if not compatible:
        reasons.append(reason)
    if args.corpus == "1000":
        with tempfile.TemporaryDirectory(prefix="corpus-profiles-", dir=args.workdir) as directory:
            destination = Path(directory) / "corpus"
            generate_corpus(destination, 1000)
            compatible, reason = profiles_compatible(args.repo, destination / "reader-corpus.json")
            if not compatible:
                reasons.append(reason)
    if reasons and args.comparison_output is not None:
        write_not_comparable(args.comparison_output, reasons)
    print(json.dumps({"compatible": not reasons, "reasons": reasons}, ensure_ascii=False))
    return 0 if not reasons else 3


if __name__ == "__main__":
    raise SystemExit(main())
