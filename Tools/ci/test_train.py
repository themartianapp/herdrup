#!/usr/bin/env python3
import os
import tempfile
import unittest
from pathlib import Path

import train as t

LABELED = {"event": "labeled", "label": {"name": t.LABEL}}
PUSH = {"event": "committed"}
GREEN = [{"name": n, "conclusion": "SUCCESS"} for n in t.FAST]


def pr(**changes):
    return {"baseRefName": "main", "statusCheckRollup": GREEN, **changes}


class TrainPlan(unittest.TestCase):
    def test_a_labelled_green_pull_request_may_join(self):
        self.assertIsNone(t.refusal(pr(), [PUSH, LABELED]))

    def test_a_push_or_force_push_after_the_label_refuses(self):
        for later in (PUSH, {"event": "head_ref_force_pushed"}):
            self.assertIn("head changed", t.refusal(pr(), [PUSH, LABELED, later]))
        self.assertIsNone(t.refusal(pr(), [LABELED, PUSH, LABELED]), "labelled again at the new head")
        self.assertIn("head changed", t.refusal(pr(), [PUSH, {"event": "labeled", "label": {"name": "bug"}}]))

    def test_missing_failed_or_pending_fast_checks_refuse(self):
        for checks in (GREEN[1:], [{"name": t.FAST[0], "conclusion": "FAILURE"}] + GREEN[1:],
                       [{"name": t.FAST[0], "conclusion": "", "state": "PENDING"}] + GREEN[1:]):
            self.assertIn(t.FAST[0], t.refusal(pr(statusCheckRollup=checks), [LABELED]))

    def test_another_base_refuses(self):
        self.assertIn("targets", t.refusal(pr(baseRefName="release"), [LABELED]))

    def test_who_rides_alone(self):
        self.assertIsNone(t.solo("level2_background", ["App/ChatView.swift"], "+let x = 1\n"))
        self.assertIn("level3", t.solo("level3_required", ["App/ChatView.swift"], ""))
        self.assertIn("unknown", t.solo(None, ["App/ChatView.swift"], ""))
        for f in (".macserve.json", "Tools/ci/ui-shard.sh", ".github/workflows/ci.yml"):
            self.assertIn(f, t.solo("level1_no_review", ["App/A.swift", f], ""))
        self.assertIn("version", t.solo("level1_no_review", ["project.yml"], "+        MARKETING_VERSION: 1.3.75\n"))
        self.assertIsNone(t.solo("level1_no_review", ["App/A.swift"], " MARKETING_VERSION: 1.3.75\n"), "context line")

    def test_batches_keep_order_and_never_mix_a_solo_pull_request(self):
        c = lambda n, solo=None: {"number": n, "solo": solo}
        numbers = lambda *cs, size=4: [m["number"] for m in t.batch(list(cs), size)]
        self.assertEqual(numbers(c(1), c(2, "x"), c(3), c(4), size=2), [1, 3])
        self.assertEqual(numbers(c(2, "x"), c(3)), [2])
        self.assertEqual(numbers(), [])

    def test_what_the_checks_mean(self):
        required = ["a", "b"]
        self.assertEqual(t.verdict({"a": "SUCCESS", "b": "SUCCESS", "x": "FAILURE"}, required), ("green", []))
        for other in ("", "PENDING", "SKIPPED", "CANCELLED", None):
            self.assertEqual(t.verdict({"a": "SUCCESS", "b": other}, required), ("waiting", ["b"]), other)
        self.assertEqual(t.verdict({"a": "SUCCESS"}, required), ("waiting", ["b"]))
        self.assertEqual(t.verdict({"a": "FAILURE", "b": ""}, required), ("red", ["a"]))

    def test_only_launch_failures(self):
        case = lambda name, outcome: {"id": name, "outcome": outcome}
        launch = case("HerdrUITests-Runner encountered an error", "failed")
        self.assertTrue(t.only_launch_failures([launch, case("A/a", "failed"), case("A/a", "passed")]))
        self.assertFalse(t.only_launch_failures([launch, case("A/a", "failed")]))
        self.assertFalse(t.only_launch_failures([case("A/a", "passed")]))
        self.assertFalse(t.only_launch_failures([]))


class FakeGitHub(t.Train):
    """Train over a real git remote, with GitHub's side held in `prs`."""
    def __init__(self, required):
        super().__init__("o/r", None)
        self.prs, self.required, self.log, self.launch = {}, required, [], False

    def view(self, number):
        return self.prs[number]

    def api(self, path, *args):
        if path == "branches/main":
            return {"protection": {"required_status_checks": {"contexts": self.required}}}
        return [[LABELED]]

    def studio_only(self, head, failed):
        return self.launch

    def gh(self, *args):
        self.log.append(args)
        if args[:2] == ("pr", "create"):
            number = max(self.prs) + 1
            name = args[args.index("--head") + 1]
            head = t.run("git", "ls-remote", "origin", f"refs/heads/{name}").stdout.split()[0]
            self.prs[number] = {"number": number, "title": args[-1], "state": "OPEN", "mergeable": "MERGEABLE",
                                "headRefOid": head, "headRefName": name, "baseRefName": "main", "statusCheckRollup": []}
            return f"https://x/pull/{number}\n"
        if args[:2] == ("pr", "close"):
            self.prs[int(args[2])]["state"] = "CLOSED"
        return ""


class Trains(unittest.TestCase):
    def setUp(self):
        self.cwd, self.tmp = os.getcwd(), tempfile.TemporaryDirectory()
        root = Path(self.tmp.name)
        for key, value in {"GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@t", "GIT_COMMITTER_NAME": "t",
                           "GIT_COMMITTER_EMAIL": "t@t"}.items():
            os.environ[key] = value
        t.run("git", "init", "-q", "--bare", "-b", "main", str(root / "remote"))
        t.run("git", "clone", "-q", str(root / "remote"), str(root / "work"))
        os.chdir(root / "work")
        self.addCleanup(self.tmp.cleanup)
        self.addCleanup(os.chdir, self.cwd)
        self.git("switch", "-q", "-C", "main")
        self.root = self.commit("base", "0")
        self.git("push", "-q", "origin", "main")
        self.train = FakeGitHub(["full"])

    def git(self, *args):
        return t.run("git", *args).stdout.strip()

    def commit(self, name, text):
        Path(name).write_text(text)
        self.git("add", name)
        self.git("commit", "-q", "-m", name + text)
        return self.git("rev-parse", "HEAD")

    def pull(self, number, name, text):
        """A draft pull request changing one file from the first main."""
        self.git("switch", "-q", "--detach", self.root)
        head = self.commit(name, text)
        # Forced: a test may make the same pull request again, one second later.
        self.git("push", "-q", "--force", "origin", f"HEAD:refs/heads/pr{number}")
        self.train.prs[number] = {"number": number, "title": f"title {number}", "state": "OPEN", "isDraft": True,
                                  "mergeable": "MERGEABLE", "headRefOid": head, "headRefName": f"pr{number}",
                                  "baseRefName": "main", "statusCheckRollup": GREEN}
        return {"number": number, "title": f"title {number}", "head": head}

    def check(self, number, conclusion):
        self.train.prs[number]["statusCheckRollup"] = [{"name": "full", "conclusion": conclusion}]

    def test_a_conflicting_member_is_left_out_and_the_batch_records_the_rest(self):
        members = [self.pull(1, "a", "1"), self.pull(2, "a", "2"), self.pull(3, "b", "3")]
        opened = self.train.open(members, "train/x")
        self.assertEqual((opened["merged"], [o["number"] for o in opened["left_out"]]), ([1, 3], [2]))
        self.assertEqual(self.git("show", f"{opened['head']}:a") + self.git("show", f"{opened['head']}:b"), "13")
        self.assertEqual(self.train.step(4, False, False)["members"], [1, 3])
        self.assertEqual(len(self.git("worktree", "list").splitlines()), 1, "the scratch checkout is gone")

    def test_a_green_batch_lands_only_when_told_and_only_at_the_tested_head(self):
        opened = self.train.open([self.pull(1, "a", "1"), self.pull(2, "b", "2")], "train/x")
        self.assertEqual(self.train.step(3, False, True)["state"], "waiting")
        self.check(3, "SUCCESS")
        self.assertEqual(self.train.step(3, False, False)["state"], "green")
        merges = lambda: [a for a in self.train.log if a[:2] == ("pr", "merge")]
        self.assertEqual(merges(), [])
        self.assertEqual(self.train.step(3, False, True)["state"], "landed")
        self.assertEqual(merges(), [("pr", "merge", "3", "--merge", "--match-head-commit", opened["head"])])

    def test_a_moved_or_closed_member_or_a_conflict_with_main_never_lands(self):
        for change in ({"headRefOid": "0" * 40}, {"state": "CLOSED"}):
            self.train = FakeGitHub(["full"])
            self.train.open([self.pull(1, "a", "1"), self.pull(2, "b", "2")], "train/y" + str(len(change)) + change.get("state", ""))
            self.check(3, "SUCCESS")
            self.train.prs[2].update(change)
            result = self.train.step(3, True, True)
            self.assertEqual((result["state"], result["moved"]), ("stale", [2]))
            self.assertFalse([a for a in self.train.log if a[:2] in (("pr", "merge"), ("pr", "close"))])
            self.train.prs[2] = {**self.train.prs[1], "number": 2, "headRefOid": self.git("rev-parse", "origin/pr2")}
            for mergeable, state in (("CONFLICTING", "stale"), ("UNKNOWN", "waiting")):
                self.train.prs[3]["mergeable"] = mergeable
                self.assertEqual(self.train.step(3, True, True)["state"], state)

    def test_a_red_batch_splits_into_halves_and_one_member_is_the_culprit(self):
        members = [self.pull(n, f"f{n}", str(n)) for n in (1, 2, 3)]
        self.train.open(members, "train/x")
        self.check(4, "FAILURE")
        self.train.launch = True
        self.assertEqual(self.train.step(4, True, True)["state"], "studio", "a rerun, not a split")
        self.train.launch = False
        self.assertNotIn("halves", self.train.step(4, False, False))
        halves = self.train.step(4, True, True)["halves"]
        self.assertEqual([h["merged"] for h in halves], [[1, 2], [3]])
        self.assertEqual(self.train.prs[4]["state"], "CLOSED")
        self.check(6, "FAILURE")
        self.assertEqual(self.train.step(6, True, True)["culprit"], 3)

    def test_a_commit_that_is_no_member_merge_is_refused(self):
        self.train.open([self.pull(1, "a", "1"), self.pull(2, "b", "2")], "train/x")
        self.git("switch", "-q", "--detach", self.train.prs[3]["headRefOid"])
        self.train.prs[3]["headRefOid"] = self.commit("extra", "1")
        self.git("push", "-q", "origin", "HEAD:refs/heads/train/x")
        self.check(3, "SUCCESS")
        with self.assertRaisesRegex(RuntimeError, "not one of its merges"):
            self.train.step(3, False, True)

    def test_plan_takes_named_pull_requests_without_the_label(self):
        self.pull(1, "a", "1")
        self.pull(2, "b", "2")
        self.train.prs[2]["statusCheckRollup"] = []
        real, t.run = t.run, lambda *a, **k: (type("R", (), {"stdout": "level: level2_background\n"})
                                             if a[0] == "gitmoot" else real(*a, **k))
        try:
            plan = self.train.plan(4, [1, 2])
        finally:
            t.run = real
        self.assertEqual([m["number"] for m in plan["members"]], [1])
        self.assertEqual([r["number"] for r in plan["refused"]], [2])


if __name__ == "__main__":
    unittest.main()
