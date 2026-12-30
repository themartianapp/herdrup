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

    def test_none_and_everything_run_nothing(self):
        for result in ("none", "everything"):
            self.assertEqual(q.picked_run(answer(result=result, classes=[]), HEAD, TESTS), [])

    def test_a_file_that_cannot_be_trusted_is_refused(self):
        for raw in (answer(head_sha="b" * 40), answer(classes=[]), answer(classes=["x; rm"]), answer(classes=["GoneTests"]),
                    answer(result="maybe"), b"[]", b"not json"):
            with self.subTest(raw=raw), self.assertRaises(ValueError):
                q.picked_run(raw, HEAD, TESTS)


class Verdict(unittest.TestCase):
    def test_all_passed(self):
        self.assertEqual(q.verdict(ROWS, "T000-r1\tPASS\nT001-r1\tSKIP\nT002-r1\tPASS\n"), ("success", "2 passed, 1 skipped"))

    def test_a_pass_on_the_retry_counts(self):
        self.assertEqual(q.verdict(ROWS[:1], "T000-r1\tFAIL\nT000-r2\tPASS\n")[0], "success")

    def test_failures_are_named(self):
        self.assertEqual(q.verdict(ROWS, "T000-r1\tPASS\nT001-r1\tCRASH\nT001-r2\tFAIL\nT002-r1\tTIMEOUT\n"),
                         ("failure", "2 of 3 failed: testSend, testScroll"))

    def test_a_missing_result_is_never_a_success(self):
        self.assertEqual(q.verdict(ROWS, "T000-r1\tPASS\n"), ("error", "2 of 3 tests have no result, 0 failed"))

    def test_many_failures_fit_a_status(self):
        for count in range(1, 60):
            rows = [(f"ChatTests/testNumber{n}WithAName", "iphone") for n in range(count)]
            state, text = q.verdict(rows, "".join(f"T{n:03}-r1\tFAIL\n" for n in range(count)))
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
        return {"number": number, "headRefOid": head, "headRefName": branch, "isCrossRepository": fork, "baseRefName": base}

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
        (template / "go.sh").write_text("echo ran > out/result\n")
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

    def test_shared_queue_and_actual_start_obey_the_train_window(self):
        from datetime import datetime, timezone

        calls = []

        def accept(args, job):
            calls.append(args)
            return job["id"]

        runner = self.submitting_runner(accept)
        (runner.job / "image").write_text("candidate\n")
        (runner.job / "netcup").write_text("alternate candidate sha256:" + "a" * 64 + "\n")
        for train, hour, minute, shared in [(True, 4, 59, False), (True, 5, 0, True),
                                             (True, 15, 54, True), (True, 15, 55, False),
                                             (False, 23, 30, True)]:
            with self.subTest(train=train, hour=hour, minute=minute), unittest.mock.patch.object(
                    q, "datetime", create=True) as clock:
                clock.now.return_value = datetime(2026, 12, 30, hour, minute, tzinfo=timezone.utc)
                runner.start(HEAD, train, None)
                args = calls[-1]
                self.assertEqual("--arch" in args, shared)
                if not shared:
                    self.assertEqual(args[args.index("--host") + 1], "hetzner2")
                    continue
                self.assertNotIn("--host", args)
                self.assertEqual(args[args.index("--disk") + 1], "40")
                if train and hour == 15:
                    self.assertEqual(args[args.index("--wait-max") + 1], "30s")
                work = Path(args[args.index("--dir") + 1])
                for host, start, allowed in [("alternate", "0500", True), ("alternate", "0459", not train),
                                             ("alternate", "1555", not train), ("alien", "1200", False),
                                             ("hetzner2", "1555", True)]:
                    result = work / "out/result"
                    result.unlink(missing_ok=True)
                    cmd = """
                        hostname() { echo "$host"; }
                        date() { echo "$start"; }
                        docker() { echo "sha256:$actual"; }
                        export -f hostname date docker
                        export host=$1 start=$2 actual=$3
                        bash ./go.sh receipt
                    """
                    done = q.subprocess.run(["bash", "-c", cmd, "_", host, start, "a" * 64], cwd=work)
                    self.assertEqual(done.returncode == 0, allowed)
                    self.assertEqual(result.exists(), allowed)
                result.unlink(missing_ok=True)
                bad = q.subprocess.run(["bash", "-c", cmd, "_", "alternate", "1200", "b" * 64], cwd=work)
                self.assertNotEqual(bad.returncode, 0)
                self.assertFalse(result.exists())

    def test_netcup_red_pins_the_next_head_until_compared(self):
        calls = []

        def accept(args, job):
            calls.append(args)
            self.jobs = [dict(job, state="exited", exit=0)]
            return job["id"]

        runner = self.submitting_runner(accept)
        (runner.job / "image").write_text("candidate\n")
        (runner.job / "netcup").write_text("alternate candidate sha256:" + "a" * 64 + "\n")
        runner.pass_once()
        work = Path(runner.heads[HEAD]["work"])
        out = work / "out"
        out.mkdir()
        (out / "server").write_text("netcup\n")
        (out / "summary.tsv").write_text("T000-r1\tFAIL\nT000-r2\tFAIL\n")
        self.opened.append(self.pull(2, "c" * 40))
        runner.pass_once()
        self.assertIn(("a", "failure"), self.statuses())
        self.assertTrue(any("confirm on Hetzner2" in str(c) for c in self.calls))
        self.assertEqual(calls[-1][calls[-1].index("--host") + 1], "hetzner2")
        self.assertTrue((self.dir / "hetzner2-only").exists())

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

    def test_a_dry_pass_changes_nothing(self):
        self.opened = [self.pull(1, HEAD)]
        self.runner(live=False).pass_once()
        self.assertEqual(self.statuses(), [])
        self.assertFalse((self.dir / "state.json").exists())


if __name__ == "__main__":
    unittest.main()
