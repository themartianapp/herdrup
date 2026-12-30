#!/usr/bin/env python3
import json
import os
import tempfile
import unittest
from pathlib import Path

import train as t

GREEN = [{"name": n, "conclusion": "SUCCESS", "startedAt": "2026-12-22T10:00:00Z"} for n in t.FAST]
MARK = {"context": t.READY, "state": "SUCCESS", "startedAt": "2026-12-22T10:05:00Z"}
FULL = t.FULL + "ipad"


def pr(**changes):
    return {"state": "OPEN", "baseRefName": "main", "statusCheckRollup": GREEN + [MARK], **changes}


class TrainPlan(unittest.TestCase):
    def test_only_a_marked_green_head_may_join(self):
        self.assertIsNone(t.refusal(pr()))
        for rollup in (GREEN, GREEN + [{**MARK, "state": "FAILURE"}]):
            self.assertIn(t.READY, t.refusal(pr(statusCheckRollup=rollup)))

    def test_the_newest_run_of_a_check_counts(self):
        run = lambda conclusion, at: {"name": "x", "conclusion": conclusion, "startedAt": at}
        old, new = run("SUCCESS", "2026-12-22T10:00:00Z"), run("FAILURE", "2026-12-22T11:00:00Z")
        queued = run("", "0001-01-01T00:00:00Z")
        for rollup, result in (([old, new], "FAILURE"), ([new, old], "FAILURE"), ([queued, old], ""), ([old, queued], "")):
            self.assertEqual(t.checks_of({"statusCheckRollup": rollup}), {"x": result})

    def test_missing_failed_or_pending_fast_checks_refuse(self):
        for checks in (GREEN[1:], [{"name": t.FAST[0], "conclusion": "FAILURE"}] + GREEN[1:],
                       [{"name": t.FAST[0], "conclusion": "", "state": "PENDING"}] + GREEN[1:]):
            self.assertIn(t.FAST[0], t.refusal(pr(statusCheckRollup=checks + [MARK])))

    def test_another_base_or_a_closed_pull_request_neither_joins_nor_stays(self):
        for change, why in (({"baseRefName": "release"}, "targets release"), ({"state": "CLOSED"}, "closed")):
            now = pr(headRefOid="a", **change)
            self.assertEqual((t.refusal(now), t.withdrawn({"head": "a"}, now)), (why, why))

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
        self.prs, self.required, self.log, self.launch = {}, required, [], False

    def view(self, number):
        return self.prs[number]

    def api(self, path, *args):
        if path == "branches/main":
            return {"protection": {"required_status_checks": {"contexts": self.required}}}
        if path.startswith("statuses/"):
            fields = dict(a.split("=", 1) for a in args if a != "-f")
            for pull in self.prs.values():
                if pull["headRefOid"] == path.split("/")[1]:
                    pull["statusCheckRollup"] = [c for c in pull["statusCheckRollup"] if c.get("context") != fields["context"]] + [
                        {"context": fields["context"], "state": fields["state"].upper(), "startedAt": "2026-12-22T12:00:00Z"}]
            return {}
        raise AssertionError(path)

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
                                "headRefOid": head, "headRefName": name, "baseRefName": "main", "statusCheckRollup": []}
            return f"https://x/pull/{number}\n"
        if args[:2] == ("pr", "close"):
            self.prs[int(args[2])]["state"] = "CLOSED"
        if args[:2] == ("pr", "list"):
            return json.dumps([{"createdAt": str(n), **p} for n, p in self.prs.items()])
        if args[:2] == ("pr", "merge"):
            self.land_somewhere_else()
            number = int(args[2])
            t.run("git", "fetch", "-q", "origin")
            t.run("git", "switch", "-q", "--detach", "origin/main")
            t.run("git", "merge", "-q", "--no-ff", "-m", "land", self.prs[number]["headRefOid"])
            t.run("git", "push", "-q", "origin", "HEAD:refs/heads/main")
            self.prs[number].update(state="MERGED", mergeCommit={"oid": t.run("git", "rev-parse", "HEAD").stdout.strip()})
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
        Path(name).parent.mkdir(parents=True, exist_ok=True)
        if text is None:
            Path(name).unlink()
        elif isinstance(text, Path):
            Path(name).symlink_to(text)
        else:
            Path(name).write_text(text)
        self.git("add", name)
        self.git("commit", "-q", "-m", name + str(text))
        return self.git("rev-parse", "HEAD")

    def pull(self, number, name, text, base=None):
        """A draft pull request changing one file from the batch base."""
        self.git("switch", "-q", "--detach", base or self.root)
        head = self.commit(name, text)
        # Forced: a test may make the same pull request again, one second later.
        self.git("push", "-q", "--force", "origin", f"HEAD:refs/heads/pr{number}")
        self.train.prs[number] = {"number": number, "title": f"title {number}", "state": "OPEN", "isDraft": True,
                                  "mergeable": "MERGEABLE", "headRefOid": head, "headRefName": f"pr{number}",
                                  "baseRefName": "main", "statusCheckRollup": GREEN + [MARK]}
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
                            ({"statusCheckRollup": GREEN}, "no ci/batch mark"), ({"statusCheckRollup": red + [MARK]}, "checks red")):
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
        self.commit(name, text)
        self.git("push", "-q", "origin", "HEAD:refs/heads/main")

    def landing(self, *members, files=None):
        """step --land of a new green batch holding pull requests that change these files."""
        base = self.git("rev-parse", "origin/main")
        self.train = FakeGitHub([FULL])
        changes = {f: t.fresh_name() for f in members}
        changes.update(files or {})
        pulls = [self.pull(n, f, text, base) for n, (f, text) in enumerate(changes.items(), 1)]
        self.train.open(pulls, t.fresh_name())
        number = len(pulls) + 1
        self.check(number, "SUCCESS")
        return lambda: self.train.step(number, False, True)

    def test_a_batch_lands_on_a_moved_main_only_when_nothing_overlaps(self):
        step = self.landing("a", "b")
        self.main_gains("other", "1")
        result = step()
        self.assertEqual((result["state"], result["main_ahead"], result["overlap"]), ("landed", 1, []))
        for number, name in enumerate(("a", "project.yml", ".macserve.json", "Tools/ci/x", "Vendor/V/Package.swift")):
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

    @staticmethod
    def simulator_config(*tests):
        return {"ui_test": {"shards": {"smoke": ["HerdrUITests/SettingsTests", *tests]}}, "scheme": "Herdr"}

    def test_scripts_and_settings_cannot_cross_relay_changes(self):
        self.main_gains(t.SIMULATOR_CONFIG, json.dumps(self.simulator_config()))
        config = self.simulator_config("HerdrUITests/AccountTests")
        for delta in ({"script": {"shards": {"lint": {"run": "GuestRelay/lint.py"}}}},
                      {"scheme": "Other"}, {"ui_test": {"shards": {"smoke": ["GuestRelay/lint.py"]}}}):
            with self.subTest(delta=delta):
                step = self.landing(files={t.SIMULATOR_CONFIG: json.dumps(config | delta)})
                self.main_gains("GuestRelay/lint.py", t.fresh_name())
                self.assertEqual(step()["state"], "stale")

    def test_swift_and_simulator_shards_can_land_over_relay_changes(self):
        self.main_gains(t.SIMULATOR_CONFIG, json.dumps(self.simulator_config()))
        config = self.simulator_config("HerdrUITests/PairingLinkTests/testPastingACodeShowsTheConfirmation()")
        step = self.landing("App/AccountLoginSheet.swift", files={t.SIMULATOR_CONFIG: json.dumps(config)})
        self.main_gains("GuestRelay/src/x", "relay")
        self.main_gains("docs/x.md", "docs")
        result = step()
        self.assertEqual((result["state"], result["overlap"]), ("landed", []))

    def test_a_swift_link_can_make_a_relay_file_a_build_input(self):
        self.main_gains(t.SIMULATOR_CONFIG, json.dumps(self.simulator_config()))
        self.main_gains("GuestRelay/src/Shared.swift", "let value = 1")
        # A caller under App/ must not mistake these regular files for the changed inputs.
        self.main_gains("App/App/Shared.swift", "let shadow = 1")
        self.main_gains("App/.macserve.json", "{}")
        step = self.landing(files={
            t.SIMULATOR_CONFIG: json.dumps(self.simulator_config("HerdrUITests/AccountTests")),
            "App/Shared.swift": Path("../GuestRelay/src/Shared.swift"),
        })
        self.main_gains("GuestRelay/src/Shared.swift", "let changed = 2")
        os.chdir("App")
        self.assertEqual(step()["state"], "stale")

    def test_distinct_swift_names_cannot_hide_a_link(self):
        self.main_gains(t.SIMULATOR_CONFIG, json.dumps(self.simulator_config()))
        self.main_gains("GuestRelay/src/Shared.swift", "let value = 1")
        for link, regular in (("x\n", "x\r"), ("y\udc80", "y\udc81")):
            with self.subTest(link=link):
                step = self.landing(files={
                    t.SIMULATOR_CONFIG: json.dumps(self.simulator_config("HerdrUITests/AccountTests")),
                    f"App/{link}.swift": Path("../GuestRelay/src/Shared.swift"),
                    f"App/{regular}.swift": "let other = 1",
                })
                self.main_gains("GuestRelay/src/Shared.swift", t.fresh_name())
                self.assertEqual(step()["state"], "stale")

    def test_shard_edit_cannot_cross_linux_inputs_or_relay_links(self):
        self.main_gains(t.SIMULATOR_CONFIG, json.dumps(self.simulator_config()))
        for path, content in (("AccountService/test/vectors/approve-v1.json", "{}"),
                              ("docs/DESIGN.md", "layout"), ("Tools/crash/test_payload.py", "test"),
                              ("GuestRelay/scripts/ui-color-lint.py", "lint"),
                              ("GuestRelay/src/example", Path("../../App/Example.swift"))):
            with self.subTest(path=path):
                step = self.landing("Sources/HerdrKit/Example.swift", files={
                    t.SIMULATOR_CONFIG: json.dumps(self.simulator_config("HerdrUITests/AccountTests")),
                })
                self.main_gains(path, content)
                self.assertEqual(step()["state"], "stale")

    def test_removing_regular_swift_sources_can_cross_a_relay_change(self):
        self.main_gains(t.SIMULATOR_CONFIG, json.dumps(self.simulator_config()))
        self.main_gains("App/Old.swift", "let value = 1")
        step = self.landing(files={
            t.SIMULATOR_CONFIG: json.dumps(self.simulator_config("HerdrUITests/AccountTests")),
            "App/Old.swift": None,
        })
        self.main_gains("GuestRelay/fixture.md", "updated")
        self.assertEqual(step()["state"], "landed")

    def test_a_manifest_can_make_a_non_ui_file_an_input(self):
        self.main_gains(t.SIMULATOR_CONFIG, json.dumps(self.simulator_config()))
        config = self.simulator_config("HerdrUITests/AccountTests")
        for name in ("Package.swift", "project.yml", "Vendor/V/Package.swift",
                     ".github/actions/verify/Package.swift", "Tools/ci/Package.swift"):
            with self.subTest(name=name):
                step = self.landing(name, "App/Example.swift", files={t.SIMULATOR_CONFIG: json.dumps(config)})
                self.main_gains("LICENSE", name)
                self.assertEqual(step()["state"], "stale")

    def test_linux_check_inputs_still_invalidate_a_shared_build(self):
        for ours, theirs in (
            (("Tools/ci/check.sh",), "Tools/crash/test_payload.py"),
            (("project.yml", "App/Resources/Mermaid/diagram.xhtml"), "GuestRelay/scripts/ui-color-lint.py"),
            ((".github/workflows/x.yml",), "GuestRelay/src/y"),
            (("GuestRelay/src/z",), "GuestRelay/src/z"),
            (("a",), ".github/workflows/y.yml"),
        ):
            step = self.landing(*ours)
            self.main_gains(theirs, "main")
            self.assertEqual(step()["state"], "stale", (ours, theirs))

    def test_main_moving_during_the_landing_stops_it_or_is_reported(self):
        step = self.landing("a")
        real = t.overlap
        t.overlap = lambda *a: self.main_gains("late", t.fresh_name()) or []
        try:
            self.assertEqual(step()["state"], "waiting")
        finally:
            t.overlap = real
        self.assertFalse([a for a in self.train.log if a[:2] == ("pr", "merge")])
        self.train.land_somewhere_else = lambda: self.main_gains("project.yml", "1")
        result = step()
        self.assertEqual((result["state"], result["overlap"]), ("landed", ["project.yml"]))
        self.assertEqual((result["main"], result["main_ahead"]), (self.git("rev-parse", "origin/main^1"), 2))
        self.assertEqual(self.train.step(2, False, False), result, "asked again, it answers the same")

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

    def test_naming_a_pull_request_only_picks_it(self):
        for number in (1, 2, 3):
            self.pull(number, f"f{number}", "1")
        self.train.prs[2]["statusCheckRollup"] = GREEN
        self.train.prs[3]["statusCheckRollup"] = GREEN + [{**MARK, "state": "FAILURE"}]
        result = self.leveled(lambda: self.train.start(4, [1, 2, 3]))
        self.assertEqual(result["merged"], [1])
        self.assertEqual([r["number"] for r in result["refused"]], [2, 3], "unmarked, and withdrawn")

    def test_a_second_start_takes_the_next_pull_requests(self):
        for number in (1, 2, 3):
            self.pull(number, f"f{number}", "1")
        self.assertEqual(self.leveled(lambda: self.train.start(2, []))["merged"], [1, 2])
        second = self.leveled(lambda: self.train.start(2, []))
        self.assertEqual(second["merged"], [3])
        self.assertEqual({r["why"] for r in second["refused"]}, {"already in #4"})
        self.train.gh("pr", "close", "4")
        self.train.prs.pop(4)   # `pr list` shows open ones only
        self.assertEqual(self.leveled(lambda: self.train.plan(4, []))["members"][0]["number"], 1)

    def test_text_that_is_not_utf8_does_not_stop_the_plan(self):
        self.pull(1, "a", "1")
        Path("latin").write_bytes(b"caf\xe9\n")
        self.git("add", "latin")
        self.git("commit", "-q", "-m", "latin")
        self.git("push", "-q", "origin", "HEAD:refs/heads/pr1")
        self.train.prs[1]["headRefOid"] = self.git("rev-parse", "HEAD")
        self.assertEqual(len(self.leveled(lambda: self.train.plan(4, []))["members"]), 1)

    def test_a_push_after_the_mark_does_not_inherit_it(self):
        head = self.pull(1, "a", "1")["head"]
        self.train.prs[1]["statusCheckRollup"] = GREEN
        self.assertEqual(self.leveled(lambda: self.train.plan(4, []))["members"], [], "not marked yet")
        self.train.ready(1, head, False)
        self.assertEqual([m["head"] for m in self.leveled(lambda: self.train.plan(4, []))["members"]], [head])
        self.pull(1, "a", "2")
        self.train.prs[1]["statusCheckRollup"] = GREEN + [{"name": "slow", "conclusion": "", "startedAt": "0001-01-01T00:00:00Z"}]
        self.assertEqual(self.leveled(lambda: self.train.plan(4, []))["members"], [])
        with self.assertRaisesRegex(RuntimeError, "not at"):
            self.train.ready(1, head, False)

    def test_a_withdrawn_mark_stops_the_batch(self):
        head = self.pull(1, "a", "1")["head"]
        self.train.open([{"number": 1, "title": "t", "head": head}], "train/x")
        self.train.ready(1, head, True)
        self.assertEqual(self.train.step(2, False, True)["withdrawn"], {1: f"no {t.READY} mark on its head"})

    def test_a_file_moved_out_of_a_ci_path_rides_alone(self):
        self.git("switch", "-q", "main")
        Path("Tools/ci").mkdir(parents=True)
        self.root = self.commit("Tools/ci/é.py", "x = 1\n" * 30)
        self.git("push", "-q", "origin", "main")
        self.pull(1, "a", "1")
        self.git("mv", "Tools/ci/é.py", "moved.py")
        self.git("commit", "-q", "-m", "move")
        self.git("push", "-q", "--force", "origin", "HEAD:refs/heads/pr1")
        self.train.prs[1]["headRefOid"] = self.git("rev-parse", "HEAD")
        plan = self.leveled(lambda: self.train.plan(4, [1]))
        self.assertIn("Tools/ci/é.py", plan["members"][0]["solo"])


if __name__ == "__main__":
    unittest.main()
