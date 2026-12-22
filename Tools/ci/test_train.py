#!/usr/bin/env python3
import json
import os
import tempfile
import unittest
from pathlib import Path

import train as t

LABELED = {"event": "labeled", "label": {"name": t.LABEL}, "created_at": "2026-12-22T10:05:00Z"}
PUSH = {"event": "committed"}
GREEN = [{"name": n, "conclusion": "SUCCESS", "startedAt": "2026-12-22T10:0%d:00Z" % i} for i, n in enumerate(t.FAST, 1)]
FULL = t.FULL + "ipad"


def pr(**changes):
    return {"baseRefName": "main", "statusCheckRollup": GREEN, **changes}


class TrainPlan(unittest.TestCase):
    def test_a_labelled_green_pull_request_may_join(self):
        self.assertIsNone(t.refusal(pr()))
        self.assertTrue(t.labelled_head([PUSH, LABELED], GREEN))

    def test_a_push_or_force_push_after_the_label_refuses(self):
        for later in (PUSH, {"event": "head_ref_force_pushed"}):
            self.assertFalse(t.labelled_head([PUSH, LABELED, later], GREEN))
        self.assertTrue(t.labelled_head([LABELED, PUSH, LABELED], GREEN), "labelled again at the new head")
        self.assertFalse(t.labelled_head([PUSH, {**LABELED, "label": {"name": "bug"}}], GREEN))

    def test_a_commit_older_than_the_label_but_pushed_after_it_refuses(self):
        late = [{**c, "startedAt": "2026-12-22T10:10:00Z"} for c in GREEN]
        self.assertFalse(t.labelled_head([PUSH, LABELED], late))
        self.assertFalse(t.labelled_head([PUSH, LABELED], []), "no check says when the head arrived")

    def test_missing_failed_or_pending_fast_checks_refuse(self):
        for checks in (GREEN[1:], [{"name": t.FAST[0], "conclusion": "FAILURE"}] + GREEN[1:],
                       [{"name": t.FAST[0], "conclusion": "", "state": "PENDING"}] + GREEN[1:]):
            self.assertIn(t.FAST[0], t.refusal(pr(statusCheckRollup=checks)))

    def test_another_base_refuses(self):
        self.assertIn("targets", t.refusal(pr(baseRefName="release")))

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
        required = [t.FULL + "a", "b"]
        a = required[0]
        self.assertEqual(t.verdict({a: "SUCCESS", "b": "SUCCESS", "x": "FAILURE"}, required), ("green", []))
        for other in ("", "PENDING", "SKIPPED", "CANCELLED", None):
            self.assertEqual(t.verdict({a: "SUCCESS", "b": other}, required), ("waiting", ["b"]), other)
        self.assertEqual(t.verdict({a: "SUCCESS"}, required), ("waiting", ["b"]))
        self.assertEqual(t.verdict({a: "FAILURE", "b": ""}, required), ("red", [a]))
        for none in ([], ["b"]):
            with self.assertRaisesRegex(RuntimeError, "requires no"):
                t.verdict({"b": "SUCCESS"}, none)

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
        super().__init__(None)
        self.prs, self.required, self.log, self.launch, self.diff = {}, required, [], False, ""

    def view(self, number):
        return self.prs[number]

    def api(self, path, *args):
        if path == "branches/main":
            return {"protection": {"required_status_checks": {"contexts": self.required}}}
        return [[LABELED]]

    def studio_only(self, head, failed):
        return self.launch

    def land_somewhere_else(self):
        """Hook: what happens on GitHub between the last check of main and the merge."""

    def gh(self, *args):
        self.log.append(args)
        if args[:2] == ("pr", "create"):
            number = max(self.prs) + 1
            name = args[args.index("--head") + 1]
            head = t.run("git", "ls-remote", "origin", f"refs/heads/{name}").stdout.split()[0]
            self.prs[number] = {"number": number, "title": args[-1], "state": "OPEN", "mergeable": "MERGEABLE",
                                "headRefOid": head, "headRefName": name, "baseRefName": "main", "statusCheckRollup": [], "labels": []}
            return f"https://x/pull/{number}\n"
        if args[:2] == ("pr", "close"):
            self.prs[int(args[2])]["state"] = "CLOSED"
        if args[:2] == ("pr", "edit"):
            self.prs[int(args[2])]["labels"] = [{"name": args[args.index("--add-label") + 1]}]
        if args[:2] == ("pr", "merge"):
            self.land_somewhere_else()
            number = int(args[2])
            t.run("git", "fetch", "-q", "origin")
            t.run("git", "switch", "-q", "--detach", "origin/main")
            t.run("git", "merge", "-q", "--no-ff", "-m", "land", self.prs[number]["headRefOid"])
            t.run("git", "push", "-q", "origin", "HEAD:refs/heads/main")
            self.prs[number]["mergeCommit"] = {"oid": t.run("git", "rev-parse", "HEAD").stdout.strip()}
        if args[:2] == ("pr", "view"):
            return json.dumps(self.prs[int(args[2])])
        if args[:2] == ("pr", "diff"):
            return self.diff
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
        self.train = FakeGitHub([FULL])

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
                                  "baseRefName": "main", "statusCheckRollup": GREEN, "labels": [{"name": t.LABEL}]}
        return {"number": number, "title": f"title {number}", "head": head}

    def check(self, number, conclusion):
        self.train.prs[number]["statusCheckRollup"] = [{"name": FULL, "conclusion": conclusion}]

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
        (merge,) = merges()
        self.assertEqual(merge[:6], ("pr", "merge", "3", "--merge", "--match-head-commit", opened["head"]))
        self.assertIn("main_ahead: 0, overlap: none", merge[-1])

    def test_a_withdrawn_member_or_a_conflict_with_main_never_lands(self):
        red = [{**GREEN[0], "conclusion": "FAILURE"}] + GREEN[1:]
        for change, why in (({"headRefOid": "0" * 40}, "head changed"), ({"state": "CLOSED"}, "closed"),
                            ({"labels": []}, "was removed"), ({"statusCheckRollup": red}, "checks red")):
            self.train = FakeGitHub([FULL])
            self.train.open([self.pull(1, "a", "1"), self.pull(2, "b", "2")], t.fresh_name())
            self.check(3, "SUCCESS")
            self.train.prs[2].update(change)
            result = self.train.step(3, True, True)
            self.assertEqual((result["state"], list(result["withdrawn"])), ("stale", [2]))
            self.assertIn(why, result["withdrawn"][2])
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

    def test_a_merge_with_content_of_its_own_is_refused(self):
        self.train.open([self.pull(1, "a", "1"), self.pull(2, "b", "2")], "train/x")
        self.git("switch", "-q", "--detach", self.train.prs[3]["headRefOid"])
        Path("extra").write_text("1")
        self.git("add", "extra")
        self.git("commit", "-q", "--amend", "--no-edit")
        self.git("push", "-q", "--force", "origin", "HEAD:refs/heads/train/x")
        self.train.prs[3]["headRefOid"] = self.git("rev-parse", "HEAD")
        self.check(3, "SUCCESS")
        with self.assertRaisesRegex(RuntimeError, "not a plain merge"):
            self.train.step(3, False, True)

    def test_step_says_how_far_main_moved(self):
        self.train.open([self.pull(1, "a", "1")], "train/x")
        self.assertEqual(self.train.step(2, False, False)["main_ahead"], 0)
        self.git("switch", "-q", "main")
        self.commit("later", "1")
        self.git("push", "-q", "origin", "main")
        self.assertEqual(self.train.step(2, False, False)["main_ahead"], 1)

    def main_gains(self, name, text):
        self.git("fetch", "-q", "origin")
        self.git("switch", "-q", "--detach", "origin/main")
        Path(name).parent.mkdir(parents=True, exist_ok=True)
        self.commit(name, text)
        self.git("push", "-q", "origin", "HEAD:refs/heads/main")

    def landing(self, *members):
        """step --land of a new green batch holding pull requests that change these files."""
        self.train = FakeGitHub([FULL])
        self.train.open([self.pull(n, f, t.fresh_name()) for n, f in enumerate(members, 1)], t.fresh_name())
        number = len(members) + 1
        self.check(number, "SUCCESS")
        return lambda: self.train.step(number, False, True)

    def test_a_batch_lands_on_a_moved_main_only_when_nothing_overlaps(self):
        step = self.landing("a", "b")
        self.main_gains("other", "1")
        result = step()
        self.assertEqual((result["state"], result["main_ahead"], result["overlap"]), ("landed", 1, []))
        for number, name in enumerate(("a", "project.yml", ".macserve.json", "Tools/ci/x", "Vendor/V/Package.swift")):
            self.root = self.git("rev-parse", "origin/main")
            step = self.landing("a", "b")
            self.main_gains(name, f"main{number}")
            result = step()
            self.assertEqual(result["state"], "stale", name)
            self.assertIn(name, result["overlap"])
            self.assertFalse([a for a in self.train.log if a[:2] == ("pr", "merge")])

    def test_a_shared_file_in_the_batch_overlaps_with_any_new_main(self):
        step = self.landing("project.yml")
        self.main_gains("other", "1")
        self.assertEqual(step()["overlap"], ["project.yml"])

    def test_main_moving_during_the_landing_stops_it_or_is_reported(self):
        step = self.landing("a")
        real = t.overlap
        t.overlap = lambda *a: self.main_gains("late", "1") or []
        try:
            self.assertEqual(step()["state"], "waiting")
        finally:
            t.overlap = real
        self.assertFalse([a for a in self.train.log if a[:2] == ("pr", "merge")])
        self.train.land_somewhere_else = lambda: self.main_gains("project.yml", "1")
        result = step()
        self.assertEqual((result["state"], result["overlap"]), ("landed", ["project.yml"]))
        self.assertNotEqual(result["landed_on"], result["main"])

    def test_a_split_that_failed_halfway_can_run_again(self):
        self.train.open([self.pull(1, "a", "1"), self.pull(2, "b", "2")], "train/x")
        self.check(3, "FAILURE")
        real, calls = self.train.open, []
        def flaky(members, name):
            calls.append(name)
            if len(calls) == 2:
                raise RuntimeError("GitHub is down")
            return real(members, name)
        self.train.open = flaky
        with self.assertRaisesRegex(RuntimeError, "down"):
            self.train.step(3, True, False)
        self.assertEqual((self.train.prs[3]["state"], self.train.prs[4]["state"]), ("OPEN", "CLOSED"))
        self.assertEqual([h["merged"] for h in self.train.step(3, True, False)["halves"]], [[1], [2]])

    def test_a_member_inside_an_earlier_one_is_left_out(self):
        first = self.pull(1, "a", "1")
        opened = self.train.open([first, {**first, "number": 2}], "train/x")
        self.assertEqual((opened["merged"], [o["number"] for o in opened["left_out"]]), ([1], [2]))

    def leveled(self, call):
        real, t.run = t.run, lambda *a, **k: (type("R", (), {"stdout": "level: level2_background\n"})
                                             if a[0] == "gitmoot" else real(*a, **k))
        try:
            return call()
        finally:
            t.run = real

    def test_named_pull_requests_need_no_label_and_start_adds_it(self):
        for number, name in ((1, "a"), (2, "b")):
            self.pull(number, name, "1")
            self.train.prs[number]["labels"] = []
        self.train.prs[2]["statusCheckRollup"] = []
        plan = self.leveled(lambda: self.train.plan(4, [1, 2]))
        self.assertEqual([m["number"] for m in plan["members"]], [1])
        self.assertEqual([r["number"] for r in plan["refused"]], [2])
        self.assertEqual(self.train.prs[1]["labels"], [], "plan changes nothing")
        self.assertEqual(self.leveled(lambda: self.train.start(4, [1, 2]))["merged"], [1])
        self.assertEqual(self.train.step(3, False, False)["state"], "waiting")

    def test_a_file_moved_out_of_a_ci_path_rides_alone(self):
        self.pull(1, "a", "1")
        self.train.diff = "diff --git a/Tools/ci/x.py b/docs/x.py\nrename from Tools/ci/x.py\n"
        plan = self.leveled(lambda: self.train.plan(4, [1]))
        self.assertIn("Tools/ci/x.py", plan["members"][0]["solo"])


if __name__ == "__main__":
    unittest.main()
