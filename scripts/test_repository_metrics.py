import base64
from datetime import date
import json
import unittest
from unittest.mock import Mock
from urllib.error import HTTPError
from xml.etree import ElementTree

from scripts import repository_metrics as metrics


def traffic(*rows, count=10, uniques=6):
    return {"count": count, "uniques": uniques, "clones": [
        {"timestamp": day + "T00:00:00Z", "count": total, "uniques": unique}
        for day, total, unique in rows
    ]}


def release(id_, downloads, prerelease=False, draft=False):
    return {"id": id_, "draft": draft, "prerelease": prerelease,
            "tag_name": f"v{id_}", "published_at": "2026-12-01T00:00:00Z",
            "assets": [asset(id_, "cjdoc-0.7.9-linux-x64.tar.gz", downloads)]}


def asset(id_, name, downloads, created_at="2026-12-01T00:00:00Z"):
    return {"id": id_, "name": name, "download_count": downloads,
            "created_at": created_at}


class RepositoryMetricsTest(unittest.TestCase):
    def test_overlapping_windows_and_current_day(self):
        first = metrics.update_history(
            metrics.new_history(), traffic(("2026-12-01", 3, 2),
                                           ("2026-12-02", 4, 3)),
            [[]], "2026-12-02T06:00:00Z")
        self.assertEqual(list(first["clones"]), ["2026-12-01"])
        second = metrics.update_history(
            first, traffic(("2026-12-01", 5, 3), ("2026-12-02", 7, 5),
                           ("2026-12-04", 2, 1)),
            [[]], "2026-12-04T06:00:00Z")
        self.assertEqual(second["clones"], {
            "2026-12-01": {"count": 5, "uniques": 3},
            "2026-12-02": {"count": 7, "uniques": 5},
        })
        self.assertEqual(second["latest"]["uniques"], 6)
        self.assertEqual(second, metrics.update_history(
            second, traffic(("2026-12-01", 5, 3), ("2026-12-02", 7, 5),
                            ("2026-12-04", 2, 1)),
            [[]], "2026-12-04T06:00:00Z"))

    def test_missing_observations_preserve_archived_days(self):
        old = metrics.update_history(
            metrics.new_history(), traffic(("2026-11-01", 9, 8)), [[]],
            "2026-11-02T06:00:00Z")
        new = metrics.update_history(old, traffic(count=0, uniques=0), [[]],
                                     "2026-12-04T06:00:00Z")
        self.assertEqual(new["clones"], old["clones"])
        self.assertIn("9 |", metrics.dashboard(new))

    def test_release_counters_are_snapshots_not_deltas(self):
        pages = [[release(1, 10), release(2, 7, prerelease=True)],
                 [release(2, 7, prerelease=True), release(3, 99, draft=True)]]
        first = metrics.update_history(metrics.new_history(), traffic(), pages,
                                       "2026-12-04T06:00:00Z")
        self.assertEqual(first["release_history"]["2026-12-04"],
                         {"stable": 10, "prerelease": 7})
        second = metrics.update_history(first, traffic(), [[]],
                                        "2026-12-05T06:00:00Z")
        self.assertEqual(second["release_history"]["2026-12-05"],
                         {"stable": 0, "prerelease": 0})
        self.assertEqual(second["release_history"]["2026-12-04"],
                         {"stable": 10, "prerelease": 7})

    def test_chart_has_no_line_across_missing_dates(self):
        svg = metrics.chart({"2026-12-01": {"count": 2},
                             "2026-12-03": {"count": 4}},
                            date(2026, 12, 3), (("count", "Clones", "#123456"),), "Test")
        tree = ElementTree.fromstring(svg)
        ns = {"svg": "http://www.w3.org/2000/svg"}
        self.assertEqual(len(tree.findall("svg:circle", ns)), 3)
        self.assertFalse(any(p.attrib["stroke"] == "#123456"
                             for p in tree.findall("svg:path", ns)))

    def test_rejects_bad_counters_and_older_observation(self):
        with self.assertRaises(ValueError):
            metrics.update_history(metrics.new_history(), traffic(count=1, uniques=2),
                                   [[]], "2026-12-04T06:00:00Z")
        history = metrics.update_history(metrics.new_history(), traffic(), [[]],
                                         "2026-12-04T06:00:00Z")
        with self.assertRaises(ValueError):
            metrics.update_history(history, traffic(), [[]], "2026-12-03T06:00:00Z")

    def test_initial_publication_is_an_orphan_commit(self):
        api = Mock()
        api.request.side_effect = [
            HTTPError("https://api.github.com", 404, "Not found", {}, None),
            {"sha": "tree"}, {"sha": "commit"}, {},
        ]
        metrics.publish(api, traffic(), [[]], "2026-12-04T06:00:00Z")
        calls = api.request.call_args_list
        self.assertEqual(calls[2].args[2]["parents"], [])
        self.assertEqual(calls[3].args, ("POST", "git/refs",
                                         {"ref": "refs/heads/metrics", "sha": "commit"}))
        self.assertEqual({row["path"] for row in calls[1].args[2]["tree"]},
                         {"metrics.json", "README.md", "clones.svg", "downloads.svg",
                          "download-increases.svg", "platforms.svg", "versions.svg"})

    def test_asset_classification_and_channel_totals(self):
        stable = release(1, 0)
        stable["assets"] = [
            asset(1, "cjdoc-0.7.9-linux-x64.tar.gz", 12),
            asset(2, "cjdoc-0.7.9-windows-x64.zip", 7),
            asset(3, "cjdoc-0.7.9-macos-arm64.tar.gz", 3),
            asset(4, "cjdoc-0.7.9-linux-x64", 2),
            asset(5, "cjdoc-0.7.9-windows-x64.exe", 4),
            asset(6, "cjdoc-0.7.9-macos-arm64", 1),
            asset(7, "cjdoc-0.7.9-windows-x64.zip.sha256", 5),
            asset(8, "cjdoc-sbom.zip", 8),
            asset(9, "cjdoc-0.7.9-linux-x64.tar.gz.sig", 1),
        ]
        nightly = release(10, 4, prerelease=True)
        nightly["tag_name"] = "nightly-1.3.0-alpha.20261214001009-abc"
        nightly["assets"] = [asset(10, "cjdoc-0.8.0-nightly.20261214001009-macos-arm64.tar.gz", 4)]
        other = release(11, 8, prerelease=True)
        result = metrics.update_history(metrics.new_history(), traffic(),
                                        [[stable, other, nightly, stable]], "2026-12-15T06:00:00Z")
        self.assertEqual(result["archive_history"]["2026-12-15"],
                         {"stable": 22, "nightly": 4, "other_prerelease": 8})
        row = next(r for r in result["releases"] if r["id"] == 1)
        self.assertEqual(row["download_kinds"], {"archive": 22, "executable": 7, "other": 14})
        self.assertEqual(row["downloads"], 43)
        self.assertEqual(metrics.platform_totals(result["releases"])["macos-arm64"],
                         {"archive": 7, "executable": 1})
        self.assertEqual([r["id"] for r in metrics.stable_ranking(result["releases"])], [1])
        for path, body in metrics.artifacts(result).items():
            if path.endswith(".svg"):
                ElementTree.fromstring(body)

    def test_schema_one_migrates_without_fabricating_asset_history(self):
        legacy = {"schema": 1, "repository": metrics.REPOSITORY,
                  "clones": {"2026-12-01": {"count": 3, "uniques": 2}},
                  "release_history": {"2026-12-02": {"stable": 45, "prerelease": 6}},
                  "releases": [{"id": 1, "downloads": 45}],
                  "latest": {"count": 3, "uniques": 2, "observed_at": "2026-12-02T06:00:00Z"}}
        result = metrics.update_history(legacy, traffic(), [[release(1, 48)]], "2026-12-03T06:00:00Z")
        self.assertEqual(result["schema"], 2)
        self.assertEqual(result["clones"], legacy["clones"])
        self.assertEqual(result["release_history"]["2026-12-02"], legacy["release_history"]["2026-12-02"])
        self.assertEqual(list(result["archive_history"]), ["2026-12-03"])
        self.assertEqual(result["download_intervals"], {})

    def test_interval_handles_new_removed_reset_and_reclassified_assets(self):
        stable = release(1, 0)
        stable["assets"] = [asset(i, "cjdoc-0.7.9-linux-x64.tar.gz", 10) for i in (1, 2, 3, 4)]
        first = metrics.update_history(metrics.new_history(), traffic(), [[stable]], "2026-12-02T06:00:00Z")
        stable["assets"] = [asset(1, "cjdoc-0.7.9-linux-x64.tar.gz", 16),
                            asset(2, "cjdoc-0.7.9-linux-x64.tar.gz", 3),
                            asset(3, "cjdoc-0.7.9-windows-x64.zip", 15),
                            asset(5, "cjdoc-0.7.9-macos-arm64.tar.gz", 2, "2026-12-02T12:00:00Z"),
                            asset(6, "cjdoc-0.7.9-linux-x64.tar.gz", 90)]
        second = metrics.update_history(first, traffic(), [[stable]], "2026-12-03T06:00:00Z")
        row = second["download_intervals"]["2026-12-03"]
        self.assertEqual(row["stable"], 8)
        self.assertEqual((row["new_assets"], row["removed_assets"], row["unmatched_assets"]), (2, 1, 3))
        self.assertEqual(row["from"], "2026-12-02T06:00:00Z")
        stable["assets"][0]["download_count"] = 20
        third = metrics.update_history(second, traffic(), [[stable]], "2026-12-03T18:00:00Z")
        self.assertEqual(third["download_intervals"]["2026-12-03"]["stable"], 12)
        self.assertEqual(third["archive_baseline"], first["archive_observation"])
        self.assertEqual(third, metrics.update_history(json.loads(json.dumps(third)), traffic(),
                                                       [[stable]], "2026-12-03T18:00:00Z"))

    def test_multi_day_interval_is_not_plotted_as_daily(self):
        first = metrics.update_history(metrics.new_history(), traffic(), [[release(1, 10)]], "2026-12-02T06:00:00Z")
        second = metrics.update_history(first, traffic(), [[release(1, 50)]], "2026-12-05T06:00:00Z")
        self.assertEqual(second["download_intervals"]["2026-12-05"]["stable"], 40)
        self.assertIn("No observations", metrics.artifacts(second)["download-increases.svg"])
        third = metrics.update_history(second, traffic(), [[release(1, 53)]], "2026-12-06T06:00:00Z")
        self.assertEqual(third["download_intervals"]["2026-12-06"]["stable"], 3)
        self.assertNotIn("No observations", metrics.artifacts(third)["download-increases.svg"])

    def test_clone_window_coverage_controls_comparison(self):
        from datetime import timedelta
        end = date(2026, 12, 15)
        days = {(end - timedelta(days=i)).isoformat(): {"count": 2 if i < 7 else 1, "uniques": 1}
                for i in range(14)}
        self.assertEqual(metrics.clone_window(days, end, 7), (14, 7))
        self.assertIn("| 7 days | 14 | 7/7 | +100.0% |", metrics.clone_trends(days, end))
        del days["2026-12-15"]
        self.assertIn("| 7 days | 12 | 6/7 | n/a |", metrics.clone_trends(days, end))

    def test_existing_branch_uses_nonforce_update(self):
        api = Mock()
        content = base64.b64encode(json.dumps(metrics.new_history()).encode()).decode()
        api.request.side_effect = [
            {"object": {"sha": "old"}}, {"tree": {"sha": "old-tree"}},
            {"encoding": "base64", "content": content},
            {"sha": "new-tree"}, {"sha": "new"}, {},
        ]
        metrics.publish(api, traffic(), [[]], "2026-12-04T06:00:00Z")
        calls = api.request.call_args_list
        self.assertEqual(calls[3].args[2]["base_tree"], "old-tree")
        self.assertEqual(calls[4].args[2]["parents"], ["old"])
        self.assertEqual(calls[5].args, ("PATCH", "git/refs/heads/metrics",
                                         {"sha": "new", "force": False}))

    def test_failed_history_read_never_publishes(self):
        api = Mock()
        api.request.side_effect = [
            {"object": {"sha": "old"}}, {"tree": {"sha": "old-tree"}},
            HTTPError("https://api.github.com", 404, "Not found", {}, None),
        ]
        with self.assertRaises(HTTPError):
            metrics.publish(api, traffic(), [[]], "2026-12-04T06:00:00Z")
        self.assertEqual(api.request.call_count, 3)


if __name__ == "__main__":
    unittest.main()
