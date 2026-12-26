#!/usr/bin/env python3
"""Measure per-stage generation wall-clock time and RSS via CJDOC_STAGE_PROFILE."""

from __future__ import annotations

import argparse
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile

sys.dont_write_bytecode = True


def run_variant(
    binary: Path,
    project: Path,
    formats: list[str],
    jobs: int,
    semantic: str,
    cache_dir: Path | None,
    work_dir: Path,
    label: str,
) -> dict:
    output_dir = work_dir / f"out-{label}"
    profile_path = work_dir / f"profile-{label}.json"
    cmd = [
        str(binary),
        "generate",
        "--project",
        str(project),
        "--semantic",
        semantic,
        "--jobs",
        str(jobs),
        "--lint-profile",
        "off",
        "--output",
        str(output_dir),
    ]
    for fmt in formats:
        cmd.extend(["--format", fmt])
    if cache_dir is None:
        cmd.append("--no-cache")
    else:
        cmd.extend(["--cache-dir", str(cache_dir)])
    env = {**os.environ, "CJDOC_STAGE_PROFILE": str(profile_path)}
    result = subprocess.run(cmd, env=env, text=True, capture_output=True, check=False)
    if result.returncode != 0:
        raise RuntimeError(
            f"{label} failed ({result.returncode}):\n"
            f"stdout:\n{result.stdout[-2000:]}\nstderr:\n{result.stderr[-2000:]}"
        )
    data = json.loads(profile_path.read_text(encoding="utf-8"))
    accounted = sum(int(stage["elapsedMs"]) for stage in data["stages"])
    commit_and_overhead = max(0, int(data["totalMs"]) - accounted)
    data["stages"].append(
        {
            "name": "output.commit_and_overhead",
            "elapsedMs": commit_and_overhead,
            "rssKiB": data.get("finalRssKiB"),
            "peakRssKiB": data.get("peakRssKiB"),
        }
    )
    return data


def format_markdown(project: Path, formats: list[str], jobs: int, cold: dict, warm: dict) -> str:
    lines = [
        f"### Profile: `{project}` (`formats={','.join(formats)}`, `jobs={jobs}`)",
        "",
        "| Stage | Cold ms | Cold % | Cold RSS MiB | Warm ms | Warm % | Warm RSS MiB |",
        "|---|---:|---:|---:|---:|---:|---:|",
    ]
    warm_by_name = {stage["name"]: stage for stage in warm["stages"]}
    cold_total = max(1, int(cold["totalMs"]))
    warm_total = max(1, int(warm["totalMs"]))
    for stage in cold["stages"]:
        name = stage["name"]
        c_ms = int(stage["elapsedMs"])
        w = warm_by_name.get(name, {"elapsedMs": 0, "rssKiB": None})
        w_ms = int(w["elapsedMs"])
        c_rss = f"{stage['rssKiB'] / 1024:.1f}" if stage.get("rssKiB") is not None else "-"
        w_rss = f"{w['rssKiB'] / 1024:.1f}" if w.get("rssKiB") is not None else "-"
        lines.append(
            f"| `{name}` | {c_ms} | {100.0 * c_ms / cold_total:.1f}% | {c_rss} | "
            f"{w_ms} | {100.0 * w_ms / warm_total:.1f}% | {w_rss} |"
        )
    c_peak = f"{cold['peakRssKiB'] / 1024:.1f}" if cold.get("peakRssKiB") is not None else "-"
    w_peak = f"{warm['peakRssKiB'] / 1024:.1f}" if warm.get("peakRssKiB") is not None else "-"
    lines.append(
        f"| **Total (peak RSS)** | **{cold['totalMs']}** | **100.0%** | **{c_peak}** | "
        f"**{warm['totalMs']}** | **100.0%** | **{w_peak}** |"
    )
    return "\n".join(lines) + "\n"


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary", required=True, type=Path)
    parser.add_argument("--project", required=True, type=Path)
    parser.add_argument("--format", dest="formats", action="append", default=[])
    parser.add_argument("--jobs", type=int, default=1)
    parser.add_argument("--semantic", default="source")
    parser.add_argument("--json-out", type=Path, default=None)
    args = parser.parse_args()
    formats = args.formats or ["json", "html"]
    with tempfile.TemporaryDirectory(prefix="cjdoc-stage-profile-") as tmp:
        work = Path(tmp)
        cache_dir = work / "cache"
        cold = run_variant(
            args.binary.resolve(), args.project.resolve(), formats, args.jobs,
            args.semantic, cache_dir, work, "cold",
        )
        warm = run_variant(
            args.binary.resolve(), args.project.resolve(), formats, args.jobs,
            args.semantic, cache_dir, work, "warm",
        )
        print(format_markdown(args.project, formats, args.jobs, cold, warm))
        if args.json_out is not None:
            args.json_out.write_text(
                json.dumps({"cold": cold, "warm": warm}, indent=2) + "\n",
                encoding="utf-8",
            )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
