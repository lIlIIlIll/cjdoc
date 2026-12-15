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
            "assets": [{"id": id_, "download_count": downloads}]}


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
                         {"metrics.json", "README.md", "clones.svg", "downloads.svg"})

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
