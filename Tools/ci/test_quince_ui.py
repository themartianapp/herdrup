#!/usr/bin/env python3
import json
import tempfile
import unittest
import unittest.mock
from pathlib import Path

import quince_ui as q
from test_macserve_shards import ROOT, test_classes as discover_classes

HEAD = "a" * 40
SOURCES = ["""
class BaseCase: XCTestCase {
    func testShared() {}
    func helper() {}
}
final class ChatTests: BaseCase {
    @MainActor func testSend() {}
}
""", """
extension ChatTests {
    func testScroll() async throws {}
}
class ChatTestsHelper: NSObject {
    func testNothing() {}
}
final class ChatTestsWide: XCTestCase {
    func testWide() {}
}
"""]
TESTS = q.all_tests(SOURCES)
SHARDS = {"iphone-terminal": ["HerdrUITests/ChatTests"], "iphone-app": ["HerdrUITests/ChatTestsWide"],
          "iphone-3": ["HerdrUITests/BaseCase"],
          "ipad": ["HerdrUITests/ChatTests/testSend"]}
ROWS = [("ChatTests/testSend", "iphone"), ("ChatTests/testSend", "ipadpro13"), ("ChatTests/testScroll", "iphone")]


def answer(**fields):
    return json.dumps({"head_sha": HEAD, "result": "list", "classes": ["ChatTests"], **fields}).encode()


class Selection(unittest.TestCase):
    def test_inherited_and_extension_tests_count(self):
        self.assertEqual(TESTS, ["BaseCase/testShared", "ChatTests/testScroll", "ChatTests/testSend",
                                 "ChatTests/testShared", "ChatTestsWide/testWide"])

    def test_full_run_gives_each_shard_its_device(self):
        self.assertEqual(q.full_run(SHARDS, TESTS), [
            ("BaseCase/testShared", "iphone"), ("ChatTests/testScroll", "iphone"),
            ("ChatTests/testSend", "ipadpro13"), ("ChatTests/testSend", "iphone"),
            ("ChatTests/testShared", "iphone"), ("ChatTestsWide/testWide", "iphone")])

    def test_train_includes_the_manifest_on_each_device(self):
        shards = json.loads((ROOT / ".macserve.json").read_text())["ui_test"]["shards"]
        tests = q.all_tests(p.read_text() for p in (ROOT / "HerdrUITests").rglob("*.swift"))
        scheduled = set(q.full_run(shards, tests))
        classes = discover_classes("HerdrUITests")
        expected = set()
        for shard, selectors in shards.items():
            if shard != "ipad" and not shard.startswith("iphone-"):
                continue
            device = "ipadpro13" if shard == "ipad" else "iphone"
            for selector in selectors:
                bundle, name, *individual = selector.split("/")
                for method in individual or classes[f"{bundle}/{name}"]:
                    expected.add((f"{name}/{method.removesuffix('()')}", device))
        self.assertEqual(scheduled, expected)

    def test_missing_one_of_two_picked_classes_is_an_error(self):
        with self.assertRaises(ValueError):
            q.picked_run(answer(classes=["ChatTests", "GoneTests"]), HEAD, TESTS)

    def test_a_shard_entry_without_a_test_is_an_error(self):
        with self.assertRaises(ValueError):
            q.full_run({**SHARDS, "ipad": ["HerdrUITests/GoneTests"]}, TESTS)

    def test_a_picked_class_does_not_pick_longer_names(self):
        self.assertEqual({t for t, _ in q.picked_run(answer(), HEAD, TESTS)},
                         {"ChatTests/testScroll", "ChatTests/testSend", "ChatTests/testShared"})

    def test_full_selection_is_not_a_completed_empty_run(self):
        self.assertEqual(q.picked_run(answer(result="none", classes=[]), HEAD, TESTS), [])
        self.assertIsNone(q.picked_run(answer(result="everything", classes=[]), HEAD, TESTS))
        with self.assertRaises(ValueError):
            q.picked_run(answer(result="everything"), HEAD, TESTS)

    def test_a_file_that_cannot_be_trusted_is_refused(self):
        for raw in (answer(head_sha="b" * 40), answer(classes=[]), answer(classes=["x; rm"]), answer(classes=["GoneTests"]),
                    answer(result="maybe"), b"[]", b"not json"):
            with self.subTest(raw=raw), self.assertRaises(ValueError):
                q.picked_run(raw, HEAD, TESTS)


class Verdict(unittest.TestCase):
    def test_all_passed(self):
        self.assertEqual(q.verdict(ROWS, q.attempts("T000-r1\tPASS\nT001-r1\tSKIP\nT002-r1\tPASS\n")), ("success", "2 passed, 1 skipped"))

    def test_a_pass_on_the_retry_counts(self):
        self.assertEqual(q.verdict(ROWS[:1], q.attempts("T000-r1\tFAIL\nT000-r2\tPASS\n"))[0], "success")
        self.assertEqual(q.verdict(ROWS[:1], q.attempts("T000-r1\tFAIL\nT000-r2\tSKIP\n"))[0], "failure")

    def test_failures_are_named(self):
        self.assertEqual(q.verdict(ROWS, q.attempts("T000-r1\tPASS\nT001-r1\tCRASH\nT001-r2\tFAIL\nT002-r1\tTIMEOUT\n")),
                         ("failure", "2 of 3 failed: testSend, testScroll"))

    def test_a_missing_result_is_never_a_success(self):
        self.assertEqual(q.verdict(ROWS, q.attempts("T000-r1\tPASS\n")), ("error", "2 of 3 tests have no result, 0 failed"))

    def test_many_failures_fit_a_status(self):
        for count in range(1, 60):
            rows = [(f"ChatTests/testNumber{n}WithAName", "iphone") for n in range(count)]
            state, text = q.verdict(rows, q.attempts("".join(f"T{n:03}-r1\tFAIL\n" for n in range(count))))
            self.assertEqual(state, "failure")
            self.assertLessEqual(len(text), 140)
            named = text.count("testNumber")
            self.assertEqual(count - named, int(text.rsplit("+", 1)[1]) if "+" in text else 0)


class Pass(unittest.TestCase):
    def setUp(self):
        self.dir = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.calls, self.jobs, self.opened = [], [], []
        self.enterContext(unittest.mock.patch.object(q, "run", self.run_command))
        self.artifacts = [HEAD, "c" * 40]
        self.enterContext(unittest.mock.patch("builtins.print"))

    def run_command(self, *args, **_):
        self.calls.append(args)
        if args[:2] == ("gh", "api") and "/statuses/" not in args[2]:
            if args[2] == "graphql":
                pages = [{"data": {"repository": {"pullRequests": {"nodes": self.opened[i:i + 100]}}}}
                         for i in range(0, len(self.opened) or 1, 100)]
            else:
                items = [{"workflow_run": {"head_sha": h}, "id": n, "expired": False, "size_in_bytes": 100}
                         for n, h in enumerate(self.artifacts, 1)]
                pages = [{"artifacts": items[i:i + 100]} for i in range(0, len(items), 100)]
            return json.dumps(pages if "--paginate" in args else pages[0])
        if args[:2] == ("fleet-job", "status"):
            if "--name" in args:
                return json.dumps([j for j in self.jobs if j.get("name") == args[args.index("--name") + 1]])
            if len(args) == 3:
                return json.dumps(self.jobs)
            for job in self.jobs:
                if job["id"] == args[3]:
                    return json.dumps(job)
            raise q.subprocess.CalledProcessError(1, args)
        return ""

    def runner(self, live=True):
        r = q.Runner(self.dir, self.dir, live)
        r.rows_for = lambda *_: ROWS[:1]
        r.submit = lambda head, _: ("job-" + head[:1], str(self.dir))
        return r

    def pull(self, number, head, branch="fix", fork=False, base="main"):
        return {"number": number, "headRefOid": head, "headRefName": branch, "isCrossRepository": fork,
                "baseRefName": base, "isDraft": False}

    def statuses(self):
        return [(a[2].rsplit("/", 1)[1][:1], a[4].removeprefix("state=")) for a in self.calls if "/statuses/" in str(a[2:3])]

    def test_a_head_on_later_pages_starts_and_stays_running(self):
        older = self.pull(101, HEAD)
        self.opened = [self.pull(n, f"{n:040x}", fork=True) for n in range(100)] + [older]
        self.artifacts = [pr["headRefOid"] for pr in self.opened]
        self.runner().pass_once()
        self.assertEqual(self.statuses(), [("a", "pending")])
        self.jobs = [{"id": "job-a", "state": "running"}]
        self.runner().pass_once()
        self.assertNotIn(("fleet-job", "cancel", "job-a"), self.calls)
        self.assertEqual(self.statuses(), [("a", "pending")])

    def test_open_job_moving_past_first_page_is_not_cancelled(self):
        self.opened = [self.pull(1, HEAD)]
        self.runner().pass_once()
        self.jobs = [{"id": "job-a", "state": "running"}]
        self.opened[:0] = [self.pull(n, f"{n:040x}") for n in range(2, 102)]
        self.runner().pass_once()
        self.assertEqual(self.statuses(), [("a", "pending")])
        self.assertNotIn(("fleet-job", "cancel", "job-a"), self.calls)

    def submitting_runner(self, submit):
        template = self.dir / "template"
        template.mkdir()
        self.opened = [self.pull(1, HEAD)]

        def command(*args, **kwargs):
            if args[:2] == ("git", "archive"):
                Path(args[4]).write_bytes(b"source")
            if args[:2] == ("fleet-job", "submit"):
                name = args[args.index("--name") + 1]
                return submit(args, {"name": name, "role": "isim", "id": f"isim-{name}-20261229t120000-abcdef",
                                     "cmd": list(args[args.index("--") + 1:])})
            return self.run_command(*args, **kwargs)

        self.enterContext(unittest.mock.patch.object(q, "run", command))
        runner = q.Runner(self.dir, template, True)
        runner.rows_for = lambda *_: ROWS[:1]
        return runner

    def test_refused_submission_leaves_no_work_directory(self):
        def refuse(args, job):
            raise q.subprocess.CalledProcessError(2, args)

        runner = self.submitting_runner(refuse)
        with self.assertRaises(q.subprocess.CalledProcessError):
            runner.pass_once()
        self.assertFalse(list(self.dir.glob("*/head.tar")))
        self.assertNotIn(HEAD, self.runner().heads)

    def test_timeout_after_acceptance_recovers_without_resubmitting(self):
        def timeout(args, job):
            self.jobs = [dict(job, id="older", cmd=["bash", "./go.sh", "older"], state="exited", exit=0),
                         dict(job, state="running")]
            raise q.subprocess.TimeoutExpired(args, 300)

        runner = self.submitting_runner(timeout)
        with self.assertRaises(q.subprocess.TimeoutExpired):
            runner.pass_once()
        self.runner().pass_once()
        self.assertEqual(self.statuses(), [("a", "pending")])
        self.assertEqual(self.runner().heads[HEAD]["job"], self.jobs[1]["id"])
        archive, = self.dir.glob("*/head.tar")
        self.assertEqual(archive.read_bytes(), b"source")
        self.jobs[1].update(state="exited", exit=1)
        self.runner().pass_once()
        self.assertFalse(archive.exists())
        self.assertEqual(self.statuses()[-1], ("a", "error"))

    def test_ambiguous_receipt_keeps_archive_until_worker_is_identified(self):
        def timeout(args, job):
            self.jobs = [dict(job, state="running"), dict(job, id="duplicate", state="running")]
            raise q.subprocess.TimeoutExpired(args, 300)

        runner = self.submitting_runner(timeout)
        with self.assertRaises(ValueError):
            runner.pass_once()
        with self.assertRaises(ValueError):
            self.runner().pass_once()
        self.assertEqual(self.statuses(), [])
        archive, = self.dir.glob("*/head.tar")
        self.assertEqual(archive.read_bytes(), b"source")
        self.jobs[1]["cmd"] = ["bash", "./go.sh", "unrelated"]
        self.runner().pass_once()
        self.assertEqual(self.runner().heads[HEAD]["job"], self.jobs[0]["id"])
        self.assertEqual(self.statuses(), [("a", "pending")])

    def test_missing_receipt_recovers_completed_worker(self):
        def no_receipt(args, job):
            self.jobs = [dict(job, state="exited", exit=0),
                         dict(job, id="other", cmd=["bash", "./go.sh", "other"], state="running")]
            out = Path(args[args.index("--dir") + 1]) / "out"
            out.mkdir()
            (out / "summary.tsv").write_text("T000-r1\tPASS\n")
            return ""

        runner = self.submitting_runner(no_receipt)
        with self.assertRaises(q.subprocess.SubprocessError):
            runner.pass_once()
        self.runner().pass_once()
        self.assertEqual(self.statuses(), [("a", "success")])
        self.assertFalse(list(self.dir.glob("*/head.tar")))

    def test_failed_name_lookup_blocks_retry_until_absence_confirmed(self):
        def timeout(args, job):
            raise q.subprocess.TimeoutExpired(args, 300)

        runner = self.submitting_runner(timeout)
        command = q.run

        def unavailable(*args, **kwargs):
            if args[:2] == ("fleet-job", "status"):
                raise q.subprocess.CalledProcessError(1, args)
            return command(*args, **kwargs)

        with unittest.mock.patch.object(q, "run", unavailable):
            with self.assertRaises(q.subprocess.CalledProcessError):
                runner.pass_once()
            with self.assertRaises(q.subprocess.CalledProcessError):
                self.runner().pass_once()
        archive, = self.dir.glob("*/head.tar")
        self.assertEqual(self.statuses(), [])
        self.runner().pass_once()
        self.assertFalse(archive.exists())
        self.assertEqual(self.statuses(), [("a", "pending")])

    def test_starting_worker_blocks_replacement_until_cancellable(self):
        def interrupted(args, job):
            self.jobs = [dict(job, state="starting")]
            raise q.subprocess.CalledProcessError(125, args)

        runner = self.submitting_runner(interrupted)
        with self.assertRaises(q.subprocess.CalledProcessError):
            runner.pass_once()
        self.opened = [self.pull(2, "c" * 40)]
        self.runner().pass_once()
        self.assertEqual(self.statuses(), [])
        archive, = self.dir.glob("*/head.tar")
        self.jobs[0].update(state="running")
        self.runner().pass_once()
        self.assertIn(("fleet-job", "cancel", self.jobs[0]["id"]), self.calls)
        self.assertFalse(archive.exists())
        self.assertEqual(self.statuses(), [("a", "error"), ("c", "pending")])

    def test_starting_is_not_a_completed_run(self):
        self.opened = [self.pull(1, HEAD)]
        self.runner().pass_once()
        archive = self.dir / "head.tar"
        archive.write_bytes(b"source")
        self.jobs = [{"id": "job-a", "state": "starting"}]
        self.runner().pass_once()
        self.assertEqual(self.statuses(), [("a", "pending")])
        self.assertEqual(archive.read_bytes(), b"source")
        self.jobs[0].update(state="exited", exit=125)
        self.runner().pass_once()
        self.assertEqual(self.statuses()[-1], ("a", "error"))
        self.assertFalse(archive.exists())

    def test_unknown_worker_state_keeps_archive_and_blocks_superseding_push(self):
        self.opened = [self.pull(1, HEAD)]
        self.runner().pass_once()
        archive = self.dir / "head.tar"
        archive.write_bytes(b"source")
        self.jobs = [{"id": "job-a", "state": "restoring"}]
        self.runner().pass_once()
        self.opened = [self.pull(2, "c" * 40)]
        self.runner().pass_once()
        self.assertEqual(self.statuses(), [("a", "pending")])
        self.assertEqual(archive.read_bytes(), b"source")
        self.jobs[0].update(state="exited", exit=0)
        self.runner().pass_once()
        self.assertFalse(archive.exists())
        self.assertEqual(self.statuses(), [("a", "pending"), ("a", "error"), ("c", "pending")])

    def test_completed_run_releases_source_but_keeps_results(self):
        self.opened = [self.pull(1, HEAD)]
        self.runner().pass_once()
        archive = self.dir / "head.tar"
        archive.write_bytes(b"source")
        self.jobs = [{"id": "job-a", "state": "running"}]
        self.runner().pass_once()
        self.assertTrue(archive.exists())
        summary = self.dir / "out" / "summary.tsv"
        summary.parent.mkdir()
        summary.write_text("T000-r1\tPASS\n")
        self.jobs = [{"id": "job-a", "state": "exited", "exit": 0}]
        self.runner(live=False).pass_once()
        self.assertTrue(archive.exists())
        self.runner().pass_once()
        self.assertFalse(archive.exists())
        self.assertEqual(summary.read_text(), "T000-r1\tPASS\n")
        self.assertEqual(self.statuses()[-1], ("a", "success"))

    def test_closing_pr_releases_archive_only_after_cancellation(self):
        self.opened = [self.pull(1, HEAD)]
        self.runner().pass_once()
        archive = self.dir / "head.tar"
        archive.write_bytes(b"source")
        self.jobs = [{"id": "job-a", "state": "running"}]
        self.opened = []

        def timeout(*args, **kwargs):
            if args[:2] == ("fleet-job", "cancel"):
                raise q.subprocess.TimeoutExpired(args, 300)
            return self.run_command(*args, **kwargs)

        with unittest.mock.patch.object(q, "run", timeout):
            with self.assertRaises(q.subprocess.TimeoutExpired):
                self.runner().pass_once()
        self.assertTrue(archive.exists())
        self.runner().pass_once()
        self.assertFalse(archive.exists())
        self.assertEqual(self.statuses()[-1], ("a", "error"))

    def test_a_run_from_start_to_verdict(self):
        self.opened = [self.pull(1, HEAD)]
        self.runner().pass_once()
        self.assertEqual(self.statuses(), [("a", "pending")])
        self.jobs = [{"id": "job-a", "state": "running"}]
        self.runner().pass_once()
        self.assertEqual(self.statuses(), [("a", "pending")])
        (self.dir / "out").mkdir()
        (self.dir / "out" / "summary.tsv").write_text("T000-r1\tPASS\n")
        self.jobs = [{"id": "job-a", "state": "exited", "exit": 0}]
        self.runner().pass_once()
        self.runner().pass_once()
        self.assertEqual(self.statuses(), [("a", "pending"), ("a", "success")])

    def test_failed_selection_does_not_block_another_head_or_lose_the_first(self):
        self.opened = [self.pull(1, HEAD), self.pull(2, "c" * 40)]
        runner = self.runner()
        runner.rows_for = unittest.mock.Mock(side_effect=[q.subprocess.CalledProcessError(1, ["gh", "api"]), ROWS[:1]])
        runner.pass_once()
        self.assertEqual(self.statuses(), [("c", "pending")])
        self.jobs = [{"id": "job-c", "state": "exited", "exit": 1}]
        self.runner().pass_once()
        self.assertEqual(self.statuses()[-1], ("a", "pending"))

    def test_failed_job_cannot_publish_success_from_partial_output(self):
        self.opened = [self.pull(1, HEAD)]
        self.runner().pass_once()
        (self.dir / "out").mkdir()
        (self.dir / "out" / "summary.tsv").write_text("T000-r1\tPASS\n")
        self.jobs = [{"id": "job-a", "state": "exited", "exit": 1}]
        self.runner().pass_once()
        self.assertEqual(self.statuses()[-1], ("a", "error"))

    def test_a_run_without_results_is_an_error(self):
        self.opened = [self.pull(1, HEAD)]
        self.runner().pass_once()
        self.jobs = [{"id": "job-a", "state": "exited", "exit": 1}]
        self.runner().pass_once()
        self.assertEqual(self.statuses()[-1], ("a", "error"))

    def test_a_lost_run_is_an_error_but_keeps_its_archive(self):
        self.opened = [self.pull(1, HEAD)]
        self.runner().pass_once()
        archive = self.dir / "head.tar"
        archive.write_bytes(b"source")
        self.jobs = [{"id": "job-a", "state": "lost"}]
        self.runner().pass_once()
        self.assertEqual(archive.read_bytes(), b"source")
        self.assertEqual(self.statuses(), [("a", "pending"), ("a", "error")])

    def test_unreadable_status_does_not_release_or_replace_worker(self):
        self.opened = [self.pull(1, HEAD)]
        self.runner().pass_once()
        archive = self.dir / "head.tar"
        archive.write_bytes(b"source")
        self.opened = [self.pull(2, "c" * 40)]
        with self.assertRaises(q.subprocess.CalledProcessError):
            self.runner().pass_once()
        self.assertEqual(archive.read_bytes(), b"source")
        self.assertEqual(self.statuses(), [("a", "pending")])

    def test_shared_head_survives_one_pr_closing(self):
        self.opened = [self.pull(1, HEAD), self.pull(2, HEAD)]
        self.runner().pass_once()
        self.jobs = [{"id": "job-a", "state": "running"}]
        self.opened.pop(0)
        self.runner().pass_once()
        self.assertEqual(self.statuses(), [("a", "pending")])
        self.assertNotIn(("fleet-job", "cancel", "job-a"), self.calls)

    def test_only_a_train_to_main_gets_the_full_run(self):
        self.opened = [self.pull(1, "b" * 40, "train/x", base="stack")]
        self.runner().pass_once()
        self.assertFalse(self.statuses())
        self.opened += [self.pull(2, HEAD), self.pull(3, HEAD, "train/y")]
        runner = self.runner()
        runner.rows_for = lambda _, train, artifact: ROWS if train and artifact is None else ROWS[:1]
        runner.pass_once()
        self.assertEqual(self.statuses(), [("a", "pending")])
        self.assertIn("description=3 tests", self.calls[-1])

    def test_malformed_summary_does_not_block_next_head(self):
        self.opened = [self.pull(1, HEAD)]
        self.runner().pass_once()
        (self.dir / "out").mkdir()
        (self.dir / "out" / "summary.tsv").write_text("T000-r1\tPASS\npartial\n")
        self.jobs = [{"id": "job-a", "state": "exited", "exit": 0}]
        self.opened.append(self.pull(2, "c" * 40))
        self.runner().pass_once()
        self.assertEqual(self.statuses(), [("a", "pending"), ("a", "error"), ("c", "pending")])

    def test_cancel_returns_the_cancelled_jobs_exit_code(self):
        self.opened = [self.pull(1, HEAD)]
        self.runner().pass_once()
        self.jobs = [{"id": "job-a", "state": "running"}]
        self.opened = [self.pull(1, "c" * 40)]

        def cancel_exits_nonzero(*args, **kwargs):
            if args[:2] == ("fleet-job", "cancel"):
                raise q.subprocess.CalledProcessError(130, args)
            if args == ("fleet-job", "status", "--json", "job-a"):
                return json.dumps({"state": "exited", "exit": 130})
            return self.run_command(*args, **kwargs)

        with unittest.mock.patch.object(q, "run", cancel_exits_nonzero):
            self.runner().pass_once()
        self.assertEqual(self.statuses(), [("a", "pending"), ("a", "error"), ("c", "pending")])

    def test_a_newer_push_cancels_the_older_run(self):
        self.opened = [self.pull(1, HEAD)]
        self.runner().pass_once()
        self.jobs = [{"id": "job-a", "state": "running"}]
        self.opened = [self.pull(1, "c" * 40)]
        self.runner().pass_once()
        self.assertIn(("fleet-job", "cancel", "job-a"), self.calls)
        self.assertEqual(self.statuses(), [("a", "pending"), ("a", "error"), ("c", "pending")])

    def test_one_run_at_a_time_and_a_train_first(self):
        self.opened = [self.pull(1, HEAD), self.pull(2, "b" * 40, "train/x")]
        self.runner().pass_once()
        self.assertEqual(self.statuses(), [("b", "pending")])

    def test_forks_and_heads_without_picked_tests_do_not_run(self):
        self.opened = [self.pull(1, HEAD, fork=True), self.pull(2, "d" * 40)]
        self.runner().pass_once()
        self.assertEqual(self.statuses(), [])

    def comparison_runner(self, result="everything"):
        runner = q.Runner(self.dir, self.dir, True, q.utc("2027-01-01T00:00:00Z"))
        runner.rows_for = lambda head, full, _: ROWS if full else q.picked_run(
            answer(result=result, classes=["ChatTests"] if result == "list" else []), head, TESTS)
        runner.submit = lambda head, rows: ("job-a", str(self.dir))
        return runner

    def test_full_selection_waits_across_restarts_then_runs_once_without_status(self):
        self.opened = [self.pull(1, HEAD)]
        real = {"head_sha": HEAD, "name": "mac-evidence/full/iphone-app", "app": {"id": 5325850},
                "status": "in_progress", "external_id": "j_" + "a" * 48, "started_at": "2027-01-02T00:00:00Z"}
        checks = []

        def command(*args, **kwargs):
            if "check-runs?" in str(args[2:3]):
                return json.dumps([{"check_runs": checks}])
            return self.run_command(*args, **kwargs)

        with unittest.mock.patch.object(q, "run", command):
            for change in ({"status": "queued"}, {"name": "mac-evidence/fast/smoke"},
                           {"name": "mac-evidence/full/font"}, {"head_sha": "b" * 40}, {"app": {"id": 123}},
                           {"started_at": "2026-12-01T00:00:00Z"}, {"status": "completed", "conclusion": "neutral"}):
                checks[:] = [dict(real, **change)]
                runner = self.comparison_runner()
                runner.pass_once()
                self.assertIsNone(runner.heads[HEAD]["job"])
            checks[:] = [real]
            runner = self.comparison_runner()
            runner.pass_once()
            self.assertEqual(runner.heads[HEAD]["rows"], ROWS)
            self.assertEqual(runner.heads[HEAD]["job"], "job-a")
            self.jobs = [{"id": "job-a", "state": "exited", "exit": 1}]
            self.comparison_runner().pass_once()
            self.comparison_runner().pass_once()
            self.assertIsNone(self.comparison_runner().heads[HEAD]["job"])
            self.assertEqual(self.statuses(), [])

    def test_failed_private_build_survives_merge_and_restart_as_incomplete(self):
        self.opened = [self.pull(1, HEAD)]
        runner = self.comparison_runner()
        runner.compare.ready = lambda _: True
        runner.pass_once()
        self.jobs = [{"id": "job-a", "state": "exited", "exit": 1}]
        self.comparison_runner().pass_once()
        self.opened = []
        self.comparison_runner().pass_once()
        receipt = json.loads((runner.compare.dir / (HEAD + ".json")).read_text())
        self.assertEqual(receipt["result"], "incomplete")
        self.assertIn("exit 1", receipt["reason"])
        self.assertEqual((receipt["pr"], receipt["selected"]), (1, len(ROWS)))
        self.opened = [self.pull(1, HEAD)]
        self.comparison_runner().pass_once()
        self.assertIsNone(self.comparison_runner().heads[HEAD]["job"])
        self.assertEqual(self.statuses(), [])

    def test_train_arriving_during_and_after_private_work_gets_no_public_result(self):
        self.opened = [self.pull(1, HEAD)]
        runner = self.comparison_runner()
        runner.compare.ready = lambda _: True
        runner.pass_once()
        self.jobs = [{"id": "job-a", "state": "running"}]
        self.opened.append(self.pull(2, HEAD, "train/shared"))
        self.comparison_runner().pass_once()
        self.assertNotIn(("fleet-job", "cancel", "job-a"), self.calls)
        self.jobs[0].update(state="exited", exit=1)
        self.comparison_runner().pass_once()
        self.opened = []
        self.comparison_runner().pass_once()
        self.opened = [self.pull(3, HEAD, "train/later")]
        self.comparison_runner().pass_once()
        for number in (2, 3):
            receipt = json.loads((runner.compare.dir / "trains" / f"{number}-{HEAD}.json").read_text())
            self.assertEqual(receipt["result"], "unavailable")
            self.assertNotIn("exit", str(receipt))
        self.assertEqual(self.statuses(), [])
        self.assertNotIn(HEAD, self.comparison_runner().heads)

    def test_unfetchable_private_head_yields_to_next_eligible_head(self):
        other = "c" * 40
        self.opened = [self.pull(1, HEAD), self.pull(2, other)]
        runner = self.comparison_runner()
        runner.compare.ready = lambda _: True
        def select(head, full, _):
            if full and head == HEAD:
                raise q.subprocess.CalledProcessError(1, ["git", "fetch"])
            return ROWS if full else None
        runner.rows_for = select
        runner.pass_once()
        self.assertTrue(runner.heads[HEAD]["waiting"])
        self.assertEqual(runner.heads[other]["job"], "job-a")
        self.assertEqual(self.statuses(), [])

    def test_head_moved_while_preparing_shadow_never_submits(self):
        self.opened = [self.pull(1, HEAD)]
        runner = self.comparison_runner()
        def started(_):
            self.opened = [self.pull(1, "b" * 40)]
            return True
        runner.compare.ready = started
        runner.pass_once()
        self.assertIsNone(runner.heads[HEAD]["job"])
        self.assertEqual(self.statuses(), [])

    def test_cancelled_shadow_is_private_and_never_replayed(self):
        self.opened = [self.pull(1, HEAD)]
        runner = self.comparison_runner()
        runner.compare.ready = lambda _: True
        runner.pass_once()
        self.jobs = [{"id": "job-a", "state": "running"}]
        self.opened = []
        runner = self.comparison_runner()
        runner.compare.disposition = lambda _: "superseded"
        runner.pass_once()
        self.assertIn(("fleet-job", "cancel", "job-a"), self.calls)
        self.opened = [self.pull(1, HEAD)]
        self.comparison_runner().pass_once()
        self.assertIsNone(self.comparison_runner().heads[HEAD]["job"])
        self.assertEqual(self.statuses(), [])

    def test_shadow_absent_for_none_and_list(self):
        self.opened = [self.pull(1, HEAD)]
        runner = self.comparison_runner("none")
        runner.compare.ready = lambda _: self.fail("unexpected full selection")
        runner.pass_once()
        self.assertIsNone(runner.heads[HEAD]["job"])
        self.opened = []
        runner.pass_once()
        self.opened = [self.pull(1, HEAD)]
        runner = self.comparison_runner("list")
        runner.pass_once()
        self.assertEqual(self.statuses(), [("a", "pending")])
        self.assertEqual(runner.heads[HEAD]["rows"], q.picked_run(answer(), HEAD, TESTS))

    def test_train_owns_a_shared_head_before_full_selection(self):
        self.opened = [self.pull(1, HEAD), self.pull(2, HEAD, "train/shared")]
        runner = self.comparison_runner()
        runner.compare.ready = lambda _: self.fail("train was already selected")
        runner.pass_once()
        self.assertTrue(runner.heads[HEAD]["train"])
        self.assertEqual(self.statuses(), [("a", "pending")])

    def test_shadow_selection_error_is_private(self):
        self.opened = [self.pull(1, HEAD)]
        runner = self.comparison_runner()
        runner.compare.ready = lambda _: True
        runner.rows_for = unittest.mock.Mock(side_effect=[None, ValueError("bad shard")])
        runner.pass_once()
        self.assertEqual(self.statuses(), [])
        self.assertIsNone(runner.heads[HEAD]["job"])

    def test_private_run_finishes_after_merge_without_posting(self):
        self.opened = [self.pull(1, HEAD)]
        runner = self.comparison_runner()
        runner.compare.ready = lambda _: True
        runner.pass_once()
        self.opened = []
        self.jobs = [{"id": "job-a", "state": "exited", "exit": 0}]
        (self.dir / "out").mkdir()
        (self.dir / "image").write_text("sha256:" + "1" * 64)
        (self.dir / "out/summary.tsv").write_text("".join(
            f"T{i:03}-r1\tPASS\t1s\trc=0\t{device}\tHerdrUITests/{test}\n"
            for i, (test, device) in enumerate(ROWS)))
        runner = self.comparison_runner()
        runner.compare.disposition = lambda _: "merged"
        runner.pass_once()
        receipt = json.loads((runner.compare.dir / (HEAD + ".pending")).read_text())
        self.assertEqual(len(receipt["quince"]), len(ROWS))
        self.assertEqual(self.statuses(), [])

    def test_existing_completed_empty_head_is_not_backfilled(self):
        self.opened = [self.pull(1, HEAD)]
        (self.dir / "state.json").write_text(json.dumps({HEAD: {"train": False, "job": None, "rows": []}}))
        runner = self.comparison_runner()
        runner.compare.ready = lambda _: self.fail("attempted backfill")
        runner.pass_once()
        self.assertIsNone(runner.heads[HEAD]["job"])

    def test_a_dry_pass_changes_nothing(self):
        self.opened = [self.pull(1, HEAD)]
        self.runner(live=False).pass_once()
        self.assertEqual(self.statuses(), [])
        self.assertFalse((self.dir / "state.json").exists())


if __name__ == "__main__":
    unittest.main()
