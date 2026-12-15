#!/usr/bin/env python3
"""Archive GitHub repository metrics and publish a static, GitHub-native dashboard."""

from __future__ import annotations

import argparse
import base64
from datetime import date, datetime, timedelta
from html import escape
import json
import os
from pathlib import Path
import re
from urllib.error import HTTPError
from urllib.request import Request, urlopen

SCHEMA = 2
BRANCH = "metrics"
REPOSITORY = "lIlIIlIll/cjdoc"
PLATFORMS = {"linux-x64": ".tar.gz", "macos-arm64": ".tar.gz", "windows-x64": ".zip"}
CHANNELS = ("stable", "nightly", "other_prerelease")
KINDS = ("archive", "executable", "other")


def number(value: object) -> int:
    if type(value) is not int or value < 0:
        raise ValueError("expected a nonnegative integer counter")
    return value


def counters(row: dict) -> dict:
    count, uniques = number(row["count"]), number(row["uniques"])
    if uniques > count:
        raise ValueError("unique cloners exceed clones")
    return {"count": count, "uniques": uniques}


def new_history() -> dict:
    return {
        "schema": SCHEMA, "repository": REPOSITORY,
        "clones": {}, "release_history": {}, "releases": [],
        "archive_history": {}, "download_intervals": {},
    }


def classify_asset(name: str) -> tuple[str, str | None]:
    # Match the published cjdoc naming contract, not arbitrary zip/SBOM files.
    for platform, extension in PLATFORMS.items():
        stem = rf"cjdoc-[0-9][A-Za-z0-9.+-]*-{platform}"
        if re.fullmatch(stem + re.escape(extension), name):
            return "archive", platform
        executable = ".exe" if platform == "windows-x64" else ""
        if re.fullmatch(stem + re.escape(executable), name):
            return "executable", platform
    return "other", None


def channel(release: dict) -> str:
    if not release["prerelease"]:
        return "stable"
    return "nightly" if release["tag"].startswith("nightly-") else "other_prerelease"


def release_snapshot(pages: list) -> list[dict]:
    releases = {}
    for page in pages:
        for release in page:
            if release["draft"]:
                continue
            # Release assets are counted once by their stable ID.
            assets = {}
            for asset in release["assets"]:
                kind, platform = classify_asset(asset["name"])
                assets[str(asset["id"])] = {
                    "name": asset["name"], "kind": kind, "platform": platform,
                    "downloads": number(asset["download_count"]),
                    "created_at": asset["created_at"],
                }
            totals = {kind: sum(a["downloads"] for a in assets.values() if a["kind"] == kind)
                      for kind in KINDS}
            releases[release["id"]] = {
                "id": release["id"],
                "tag": release["tag_name"],
                "prerelease": release["prerelease"],
                "published_at": release["published_at"],
                "assets": len(assets),
                "downloads": sum(totals.values()), "download_kinds": totals,
                "asset_details": assets,
            }
    return sorted(releases.values(),
                  key=lambda row: (row["published_at"], row["id"]), reverse=True)


def archive_observation(releases: list[dict], observed_at: str) -> dict:
    return {"observed_at": observed_at, "assets": {
        asset_id: {"downloads": asset["downloads"], "created_at": asset["created_at"],
                   "platform": asset["platform"], "channel": channel(release)}
        for release in releases for asset_id, asset in release["asset_details"].items()
        if asset["kind"] == "archive"
    }}


def download_interval(previous: dict, current: dict) -> dict:
    """A conservative observed increase, not an exact UTC-day download total."""
    before, after = previous["assets"], current["assets"]
    start = datetime.fromisoformat(previous["observed_at"])
    end = datetime.fromisoformat(current["observed_at"])
    interval = {"from": previous["observed_at"], "to": current["observed_at"],
                **dict.fromkeys(CHANNELS, 0), "new_assets": 0,
                "unmatched_assets": 0, "removed_assets": len(before.keys() - after.keys())}
    for asset_id, asset in after.items():
        old = before.get(asset_id)
        count = asset["downloads"]
        if old is None:
            interval["new_assets"] += 1
            if not start < datetime.fromisoformat(asset["created_at"]) <= end:
                interval["unmatched_assets"] += 1
                continue
        else:
            if (old["channel"], old["platform"]) != (asset["channel"], asset["platform"]) \
                    or count < old["downloads"]:
                interval["unmatched_assets"] += 1
                continue
            count -= old["downloads"]
        interval[asset["channel"]] += count
    return interval


def update_archive_history(history: dict, releases: list[dict], observed_at: str) -> dict:
    day = datetime.fromisoformat(observed_at).date().isoformat()
    current = archive_observation(releases, observed_at)
    previous = history.get("archive_observation")
    baseline = history.get("archive_baseline")
    # Repeated observations on one UTC date replace the interval, still using
    # the last observation from an earlier date as the baseline.
    if previous and datetime.fromisoformat(previous["observed_at"]).date().isoformat() != day:
        baseline = previous
    intervals = dict(history.get("download_intervals", {}))
    if baseline:
        intervals[day] = download_interval(baseline, current)
    snapshots = dict(history.get("archive_history", {}))
    snapshots[day] = {name: sum(a["downloads"] for a in current["assets"].values()
                               if a["channel"] == name) for name in CHANNELS}
    return {"archive_baseline": baseline, "archive_observation": current,
            "download_intervals": intervals, "archive_history": snapshots}


def update_history(history: dict, traffic: dict, release_pages: list,
                   observed_at: str) -> dict:
    if history["schema"] not in (1, SCHEMA) or history["repository"] != REPOSITORY:
        raise ValueError("unexpected metrics history")
    observed = datetime.fromisoformat(observed_at)
    if observed.utcoffset() != timedelta(0):
        raise ValueError("observation must use UTC")
    latest = history.get("latest")
    if latest and observed < datetime.fromisoformat(latest["observed_at"]):
        raise ValueError("refusing an older observation")
    today = observed.date()
    days = dict(history["clones"])
    for row in traffic["clones"]:
        timestamp = datetime.fromisoformat(row["timestamp"])
        if timestamp.utcoffset() != timedelta(0) or timestamp.time() != datetime.min.time():
            raise ValueError("clone bucket is not aligned to UTC midnight")
        day = timestamp.date()
        if day < today:
            # Overlapping API windows revise existing days rather than add to them.
            days[day.isoformat()] = counters(row)
    releases = release_snapshot(release_pages)
    release_history = dict(history["release_history"])
    release_history[today.isoformat()] = {
        "stable": sum(row["downloads"] for row in releases if not row["prerelease"]),
        "prerelease": sum(row["downloads"] for row in releases if row["prerelease"]),
    }
    return {
        **history, "schema": SCHEMA, "clones": days, "release_history": release_history,
        "releases": releases,
        "latest": {"observed_at": observed_at, **counters(traffic)},
        **update_archive_history(history, releases, observed_at),
    }


def chart(rows: dict, end: date, series: tuple, title: str) -> str:
    """Draw 90 calendar days; an absent observation is a gap, not a zero."""
    start = end - timedelta(days=89)
    keys = [(start + timedelta(days=i)).isoformat() for i in range(90)]
    maximum = max((rows[key][field] for key in keys if key in rows
                   for field, _, _ in series), default=0)
    ceiling = max(4, ((maximum + 3) // 4) * 4)
    left, top, width, height = 83, 67, 765, 205
    svg = [
        '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 880 320" role="img">',
        f'<title>{escape(title)}</title>',
        '<rect width="880" height="320" rx="12" fill="#101820"/>',
        f'<text x="28" y="33" font-family="sans-serif" font-size="18" fill="#e8edf4">{escape(title)}</text>',
    ]
    for i in range(5):
        y = top + height * (1 - i / 4)
        svg.append(f'<path d="M{left} {y}h{width}" stroke="#344451" fill="none"/>')
        svg.append(f'<text x="{left-8}" y="{y+4}" text-anchor="end" font-size="12" fill="#a9b7c6">{ceiling*i//4:,}</text>')
    for j, (field, label, color) in enumerate(series):
        previous = None
        for i, key in enumerate(keys):
            if key not in rows:
                previous = None
                continue
            x = left + width * i / 89
            y = top + height * (1 - rows[key][field] / ceiling)
            if previous is not None:
                svg.append(f'<path d="M{previous[0]:.2f} {previous[1]:.2f}L{x:.2f} {y:.2f}" fill="none" stroke="{color}" stroke-width="2"/>')
            svg.append(f'<circle cx="{x:.2f}" cy="{y:.2f}" r="2" fill="{color}"/>')
            previous = (x, y)
        x = left + j * 220
        svg.append(f'<circle cx="{x}" cy="51" r="4" fill="{color}"/>')
        svg.append(f'<text x="{x+12}" y="55" font-size="13" fill="#c8d2dd">{escape(label)}</text>')
    for i in (0, 29, 59, 89):
        x = left + width * i / 89
        svg.append(f'<text x="{x:.2f}" y="295" text-anchor="middle" font-size="12" fill="#a9b7c6">{keys[i][5:]}</text>')
    if not any(key in rows for key in keys):
        svg.append('<text x="465" y="170" text-anchor="middle" fill="#c8d2dd">No observations</text>')
    return "\n".join([*svg, "</svg>", ""])


def clone_window(days: dict, end: date, length: int) -> tuple[int, int]:
    keys = [(end - timedelta(days=i)).isoformat() for i in range(length)]
    return sum(days[key]["count"] for key in keys if key in days), sum(key in days for key in keys)


def clone_trends(days: dict, end: date) -> list[str]:
    lines = ["| Completed UTC window | Observed clones | Coverage | Change vs prior window |",
             "| :--- | ---: | ---: | ---: |"]
    for length in (7, 30, 90):
        count, covered = clone_window(days, end, length)
        prior, prior_covered = clone_window(days, end - timedelta(days=length), length)
        change = "n/a"
        if covered == prior_covered == length and prior:
            change = f"{(count - prior) / prior:+.1%}"
        lines.append(f"| {length} days | {count:,} | {covered}/{length} | {change} |")
    return lines


def platform_totals(releases: list[dict]) -> dict:
    totals = {platform: dict.fromkeys(("archive", "executable"), 0) for platform in PLATFORMS}
    for release in releases:
        for asset in release["asset_details"].values():
            if asset["kind"] != "other":
                totals[asset["platform"]][asset["kind"]] += asset["downloads"]
    return totals


def stable_ranking(releases: list[dict]) -> list[dict]:
    return sorted((row for row in releases if not row["prerelease"]),
                  key=lambda row: (row["download_kinds"]["archive"], row["published_at"], row["id"]),
                  reverse=True)[:10]


def bar_chart(rows: list[tuple[str, int]], title: str) -> str:
    height = 72 + 32 * max(1, len(rows))
    maximum = max((value for _, value in rows), default=0) or 1
    svg = [f'<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 880 {height}" role="img">',
           f'<title>{escape(title)}</title>',
           f'<rect width="880" height="{height}" rx="12" fill="#101820"/>',
           f'<text x="28" y="33" font-family="sans-serif" font-size="18" fill="#e8edf4">{escape(title)}</text>']
    for i, (label, count) in enumerate(rows):
        y = 52 + 32 * i
        short = label if len(label) <= 24 else label[:21] + "…"
        svg.extend([f'<text x="28" y="{y+15}" font-family="sans-serif" font-size="13" fill="#c8d2dd"><title>{escape(label)}</title>{escape(short)}</text>',
                    f'<rect x="240" y="{y}" width="{count / maximum * 525:.2f}" height="20" rx="3" fill="#7aa2f7"/>',
                    f'<text x="848" y="{y+15}" text-anchor="end" font-size="13" fill="#e8edf4">{count:,}</text>'])
    if not rows:
        svg.append('<text x="440" y="80" text-anchor="middle" fill="#c8d2dd">No published releases</text>')
    return "\n".join([*svg, "</svg>", ""])


def release_details(history: dict, today: date) -> list[str]:
    releases = history["releases"]
    current = history["archive_history"][today.isoformat()]
    packages = sum(current.values())
    binaries = sum(row["download_kinds"]["executable"] for row in releases)
    other = sum(row["download_kinds"]["other"] for row in releases)
    lines = ["", "### Distribution downloads (current assets)", "",
             "| Metric | Downloads |", "| :--- | ---: |",
             f"| Installable archives — total | {packages:,} |",
             f"| Stable archives | {current['stable']:,} |",
             f"| Nightly archives | {current['nightly']:,} |",
             f"| Other prerelease archives | {current['other_prerelease']:,} |",
             f"| Standalone executables (not included above) | {binaries:,} |",
             f"| Other assets (checksums and unrecognized files) | {other:,} |", "",
             "![Current installable archive downloads by platform](platforms.svg)", "",
             "| Platform | Archives | Standalone executables |", "| :--- | ---: | ---: |"]
    for platform, counts in platform_totals(releases).items():
        lines.append(f"| {platform} | {counts['archive']:,} | {counts['executable']:,} |")
    lines.extend(["", "### Observed archive download increases", "",
                  "![Observed archive download increases between consecutive observation dates](download-increases.svg)", "",
                  "Intervals use observation times, not midnight boundaries. A missing day is not zero; multi-day intervals are retained in JSON but not plotted as daily values. New assets are counted only if created after the previous observation; deleted, reclassified or reset counters can cause undercounting."])
    interval = history["download_intervals"].get(today.isoformat())
    if interval:
        lines.extend(["", f"Latest interval: {interval['from']} → {interval['to']} (UTC)", "",
                      f"Stable: {interval['stable']:,} · Nightly: {interval['nightly']:,} · Other prerelease: {interval['other_prerelease']:,}. "
                      f"New assets: {interval['new_assets']:,}; unmatched/reset: {interval['unmatched_assets']:,}; removed: {interval['removed_assets']:,}."])
    else:
        lines.extend(["", "Waiting for a second observation on a later UTC date; pre-upgrade totals cannot reconstruct per-asset increases."])
    lines.extend(["", "### Stable releases ranked by current archive downloads", "",
                  "![Top stable releases by installable archive downloads](versions.svg)", "",
                  "| Version | Archives | Standalone executables |", "| :--- | ---: | ---: |"])
    for row in stable_ranking(releases):
        tag = escape(row["tag"]).replace("|", "&#124;")
        totals = row["download_kinds"]
        lines.append(f"| <code>{tag}</code> | {totals['archive']:,} | {totals['executable']:,} |")
    return lines


def dashboard(history: dict) -> str:
    latest = history["latest"]
    today = datetime.fromisoformat(latest["observed_at"]).date()
    days = history["clones"]
    current = history["release_history"][today.isoformat()]
    observed_total = sum(row["count"] for row in days.values())
    first = min(days, default="n/a")
    last = max(days, default="n/a")
    lines = [
        "# cjdoc · Repository metrics", "",
        f"Last successful observation: {latest['observed_at']} (UTC)", "",
        "| Metric | Value |", "| :--- | ---: |",
        f"| Clones — GitHub rolling 14 days | {latest['count']:,} |",
        f"| Unique cloners — GitHub rolling 14 days | {latest['uniques']:,} |",
        f"| Clones — sum of archived daily observations | {observed_total:,} |",
        f"| Archived dates | {len(days):,} |",
        f"| Downloads — current stable release assets | {current['stable']:,} |",
        f"| Downloads — current prerelease assets | {current['prerelease']:,} |",
        f"| Downloads — all current public release assets | {sum(current.values()):,} |",
        "", "## Clone activity", "",
        "![Daily clone count and daily unique cloners over the last 90 days](clones.svg)",
        "", f"Archived dates: {first} through {last}. The current UTC day is excluded from the daily archive.",
        "Missing dates are not inferred. Unique cloners are deduplicated by GitHub within each reporting period, not across days. CI and other automation may be included.",
        "", *clone_trends(days, today - timedelta(days=1)), "",
        "Window totals cover observed dates only; comparison requires both windows to be complete and a nonzero prior total.",
        "", "## Release downloads", "",
        "![Observed current asset download counters over the last 90 days](downloads.svg)",
        "", "Counts include only published releases and their current assets, not source archives or unique users. Deleting assets or releases can reduce the snapshot total.",
        *release_details(history, today),
        "", "### Most recent published releases", "",
        "| Release | Channel | Assets | All downloads | Archive downloads |", "| :--- | :--- | ---: | ---: | ---: |",
    ]
    for row in history["releases"][:15]:
        tag = escape(row["tag"]).replace("|", "&#124;")
        label = channel(row).replace("_", " ").title()
        lines.append(f"| <code>{tag}</code> | {label} | {row['assets']:,} | {row['downloads']:,} | {row['download_kinds']['archive']:,} |")
    lines.extend(["", "[Machine-readable archive and all release totals](metrics.json)", ""])
    return "\n".join(lines)


def artifacts(history: dict) -> dict[str, str]:
    today = datetime.fromisoformat(history["latest"]["observed_at"]).date()
    releases = history["releases"]
    daily_intervals = {day: row for day, row in history["download_intervals"].items()
                       if (date.fromisoformat(day) - datetime.fromisoformat(row["from"]).date()).days == 1}
    return {
        "metrics.json": json.dumps(history, indent=2, sort_keys=True, ensure_ascii=False) + "\n",
        "README.md": dashboard(history),
        "clones.svg": chart(
            history["clones"], today - timedelta(days=1),
            (("count", "Clones", "#7aa2f7"), ("uniques", "Daily unique cloners", "#4fd1b5")),
            "Clone activity · last 90 completed UTC days"),
        "downloads.svg": chart(
            history["release_history"], today,
            (("stable", "Stable assets", "#7aa2f7"), ("prerelease", "Prerelease assets", "#4fd1b5")),
            "Current release asset counters · last 90 UTC days"),
        "download-increases.svg": chart(
            daily_intervals, today,
            (("stable", "Stable", "#7aa2f7"), ("nightly", "Nightly", "#4fd1b5"),
             ("other_prerelease", "Other prerelease", "#e0af68")),
            "Observed archive increases · last 90 UTC dates"),
        "platforms.svg": bar_chart([(platform, counts["archive"])
                                    for platform, counts in platform_totals(releases).items()],
                                   "Installable archive downloads by platform"),
        "versions.svg": bar_chart([(row["tag"], row["download_kinds"]["archive"])
                                   for row in stable_ranking(releases)],
                                  "Top stable releases · current archive downloads"),
    }


class GitHub:
    def __init__(self, token: str):
        self.token = token

    def request(self, method: str, path: str, payload: dict | None = None) -> dict:
        req = Request(
            f"https://api.github.com/repos/{REPOSITORY}/{path}",
            data=json.dumps(payload).encode() if payload is not None else None,
            headers={
                "Authorization": f"Bearer {self.token}",
                "Accept": "application/vnd.github+json",
                "X-GitHub-Api-Version": "2026-03-10",
                "Content-Type": "application/json",
                "User-Agent": "cjdoc-repository-metrics",
            },
            method=method,
        )
        with urlopen(req, timeout=30) as response:
            return json.load(response)


def read_history(api: GitHub) -> tuple[str | None, str | None, dict]:
    try:
        head = api.request("GET", f"git/ref/heads/{BRANCH}")["object"]["sha"]
    except HTTPError as error:
        if error.code != 404:
            raise
        return None, None, new_history()
    tree = api.request("GET", f"git/commits/{head}")["tree"]["sha"]
    content = api.request("GET", f"contents/metrics.json?ref={head}")
    if content["encoding"] != "base64":
        raise ValueError("unexpected metrics content encoding")
    history = json.loads(base64.b64decode(content["content"]))
    return head, tree, history


def publish(api: GitHub, traffic: dict, releases: list, observed_at: str) -> None:
    head, base_tree, old = read_history(api)
    history = update_history(old, traffic, releases, observed_at)
    entries = [
        {"path": path, "mode": "100644", "type": "blob", "content": content}
        for path, content in artifacts(history).items()
    ]
    tree_request = {"tree": entries}
    if base_tree:
        tree_request["base_tree"] = base_tree
    tree = api.request("POST", "git/trees", tree_request)["sha"]
    if tree == base_tree:
        return
    commit = api.request("POST", "git/commits", {
        "message": "Update repository metrics",
        "tree": tree, "parents": [head] if head else [],
    })["sha"]
    if head:
        # A concurrent update must fail instead of discarding archived observations.
        api.request("PATCH", f"git/refs/heads/{BRANCH}", {"sha": commit, "force": False})
    else:
        api.request("POST", "git/refs", {"ref": f"refs/heads/{BRANCH}", "sha": commit})


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--traffic", type=Path, required=True)
    parser.add_argument("--releases", type=Path, required=True)
    parser.add_argument("--observed-at", required=True)
    args = parser.parse_args()
    if os.environ.get("GITHUB_REPOSITORY") != REPOSITORY:
        raise SystemExit("refusing to publish outside cjdoc")
    publish(
        GitHub(os.environ["GH_TOKEN"]),
        json.loads(args.traffic.read_text(encoding="utf-8")),
        json.loads(args.releases.read_text(encoding="utf-8")),
        args.observed_at,
    )


if __name__ == "__main__":
    main()
