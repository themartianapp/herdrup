import json
from pathlib import Path
import random
import tempfile
import unittest
from unittest.mock import patch

import quince_compare as c


HEAD = "a" * 40
ROW = ("ChatTests/testScroll", "iphone")
LINE = "T000-r1\tPASS\t1s\trc=0\tiphone\tHerdrUITests/ChatTests/testScroll\tprivate text\n"


def result(*outcomes):
    return {"parse_status": "parsed", "tests": len(outcomes), "cases": [
        {"id": ROW[0] + "()", "suite": "Herdr/HerdrUITests/ChatTests", "attempt": i, "outcome": status}
        for i, status in enumerate(outcomes, 1)]}


class Comparisons(unittest.TestCase):
    def setUp(self):
        root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        (root / "image").write_text("sha256:" + "b" * 64)
        self.item = {"pr": 7, "job": "test", "work": str(root), "rows": [ROW], "train": False}
        self.pr = {"state": "closed", "merged_at": "2027-01-03T00:00:00Z", "head": {"sha": HEAD}, "base": {"ref": "main"}}
        self.checks = [{"name": c.FULL + shard, "app": {"id": c.MAC_APP}, "head_sha": HEAD,
                        "external_id": f"j_{i:048x}", "started_at": "2027-01-02T00:00:00Z",
                        "status": "completed", "conclusion": "success"}
                       for i, shard in enumerate(["iphone-app", "ipad", "font", "settings-stack", "in-app"])]
        def read(*args):
            if "/pulls/7" in args[2]:
                return json.dumps(self.pr)
            self.assertIn(HEAD + "/check-runs?", args[2])
            return json.dumps([{"check_runs": self.checks}])
        self.store = c.Comparisons(root, c.utc("2027-01-01T00:00:00Z"), "owner/repo",
                                   {"iphone-app": "iphone", "ipad": "ipadpro13"}, read)
        self.file = self.store.dir / (HEAD + ".json")
        self.mac = self.enterContext(patch.object(c, "mac_results", return_value=result("passed")))
        self.manifest = lambda _: [ROW, (ROW[0], "ipadpro13")]

    def test_once_on_final_head_with_complete_mac_and_only_the_selected_overlap(self):
        self.store.record(HEAD, self.item, c.attempts(LINE))
        self.pr["state"] = "open"
        self.store.collect(self.manifest)
        self.assertFalse(self.file.exists())
        self.pr["state"] = "closed"
        shard = self.checks.pop()
        self.store.collect(self.manifest)
        self.assertFalse(self.file.exists())
        self.checks.append(shard)
        self.store.collect(self.manifest)
        self.store.collect(self.manifest)
        data = json.loads(self.file.read_text())
        self.assertEqual((data["result"], data["mac_total"]), ("match", 2))
        self.assertEqual(data["compared"], [[*ROW, ["PASS"], ["PASS"]]])
        self.assertEqual(self.mac.call_count, 2)
        self.assertNotIn("private text", self.file.read_text())

    def test_superseded_head_never_counts(self):
        self.store.record(HEAD, self.item, c.attempts(LINE))
        self.pr["head"]["sha"] = "b" * 40
        self.store.collect(self.manifest)
        self.assertEqual(json.loads(self.file.read_text())["result"], "superseded")
        self.mac.assert_not_called()

    def test_partial_or_misdirected_full_run_never_counts(self):
        self.store.record(HEAD, dict(self.item, train=True), c.attempts(LINE))
        self.store.collect(self.manifest)
        self.assertEqual(json.loads(self.file.read_text())["result"], "incomplete")
        with self.assertRaises(ValueError):
            c.quince_rows([ROW], c.attempts(LINE.replace("iphone", "ipadpro13")))

    def test_unfinished_mac_checks_are_not_missing_and_permanent_gaps_retire(self):
        self.store.record(HEAD, self.item, c.attempts(LINE))
        self.checks.pop()
        self.checks[0].update(status="queued", conclusion=None)
        for _ in range(3):
            self.store.collect(lambda _: self.fail("no manifest before all checks complete"))
        self.assertFalse(self.file.exists())
        self.checks[0].update(status="completed", conclusion="success")
        self.store.collect(self.manifest)
        self.assertFalse(self.file.exists())
        self.store.collect(self.manifest)
        self.assertEqual(json.loads(self.file.read_text())["reason"], "missing full Mac checks")
        self.assertFalse(self.file.with_suffix(".pending").exists())

    def test_mac_results_transport_failure_can_recover(self):
        self.store.record(HEAD, self.item, c.attempts(LINE))
        self.mac.side_effect = OSError("temporarily unavailable")
        self.store.collect(self.manifest)
        self.assertFalse(self.file.exists())
        self.mac.side_effect = None
        self.store.collect(self.manifest)
        self.assertEqual(json.loads(self.file.read_text())["result"], "match")

    def test_completed_wrong_roster_is_terminal(self):
        self.store.record(HEAD, self.item, c.attempts(LINE))
        self.store.collect(lambda _: [ROW])
        self.assertEqual(json.loads(self.file.read_text())["reason"], "Mac roster differs from exact-head manifest")
        self.assertFalse(self.file.with_suffix(".pending").exists())

    def test_retries_after_pass_or_skip_are_invalid(self):
        for state in ("PASS", "SKIP"):
            with self.assertRaises(ValueError):
                c.attempts(LINE.replace("PASS", state) + LINE.replace("-r1", "-r2"))

    def test_a_passing_retry_does_not_hide_an_initial_difference(self):
        text = LINE.replace("PASS", "FAIL") + LINE.replace("-r1", "-r2")
        self.store.record(HEAD, self.item, c.attempts(text))
        self.store.collect(self.manifest)
        data = json.loads(self.file.read_text())
        self.assertEqual(data["result"], "mismatch")
        self.assertEqual(data["compared"][0][-1], ["FAIL", "PASS"])

    def test_incomplete_or_duplicate_mac_evidence_fails_closed(self):
        for bad in (dict(result("passed"), tests=2), dict(result("passed"), parse_status="partial"),
                    dict(result("passed"), tests=2, cases=result("passed")["cases"] * 2)):
            with self.assertRaises(ValueError):
                c.mac_rows(bad, "iphone")

    def test_permuted_parallel_rows_still_bind_to_the_expected_device_and_method(self):
        rng = random.Random(1825)
        for _ in range(200):
            rows = [(f"ChatTests/test{i}", rng.choice(["iphone", "ipadpro13"])) for i in range(rng.randint(2, 20))]
            lines = [f"T{i:03}-r1\tPASS\t1s\trc=0\t{d}\tHerdrUITests/{m}\n" for i, (m, d) in enumerate(rows)]
            rng.shuffle(lines)
            self.assertEqual({(r[0], r[1]) for r in c.quince_rows(rows, c.attempts("".join(lines)))}, set(rows))
            lines[0] = lines[1]
            with self.assertRaises(ValueError):
                c.quince_rows(rows, c.attempts("".join(lines)))
