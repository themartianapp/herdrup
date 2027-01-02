#!/usr/bin/env python3
"""Runs a push's iOS UI tests on Quince (iOS apps on Linux) and posts them as the status `quince/ui`.

    python3 Tools/ci/quince_ui.py --state DIR --job DIR [--live]

One pass over the open pull requests; a timer repeats it. Without --live it only prints what it
would do. A pull request runs the classes CI picked for its head (the artifact `ui-tests-for-push`),
a merge train every test of the full shards. A newer push cancels the older run. --job holds what
runs on the build server: go.sh, which reads head.tar and order.tsv and writes out/summary.tsv.
It exits zero for a complete run (even with failing tests), nonzero for an incomplete one.

--compare-since UTC enables private comparisons for new heads. When the push selector says
"everything", wait for a full Mac UI shard to actually start, then run the train roster without
posting a GitHub status. Never launch Mac jobs. Trains and class lists have priority at admission,
but wait for an already running private job to finish. A train sharing that job's commit gets a
local unavailable receipt, not a GitHub status that would also appear on the private PR.

`quince/ui` is not required to merge. A run that did not happen is never shown as passed.
"""
import argparse
import io
import json
import re
import shutil
import subprocess
import tempfile
import zipfile
from pathlib import Path

from changed_tests import IPHONE_SHARDS
from quince_compare import Comparisons, attempts, utc
from train import PREFIX

REPO = "themartianapp/herdrup"
CONTEXT = "quince/ui"
JOB_NAME = "quince-ui"
ARTIFACT = "ui-tests-for-push"
OPEN_PULLS = """
query($owner: String!, $name: String!, $endCursor: String) {
  repository(owner: $owner, name: $name) {
    pullRequests(states: OPEN, first: 100, after: $endCursor, orderBy: {field: CREATED_AT, direction: DESC}) {
      nodes { number isDraft headRefOid headRefName baseRefName isCrossRepository }
      pageInfo { hasNextPage endCursor }
    }
  }
}
"""
# The shards of a full run and the device each uses.
FULL = {**dict.fromkeys(IPHONE_SHARDS, "iphone"), "ipad": "ipadpro13"}
BUNDLE = "HerdrUITests/"
CLASS = re.compile(r"[A-Z][A-Za-z0-9_]{0,79}\Z")
MAX_FILE = 65536
CLASS_LINE = re.compile(r"\s*(?:@MainActor\s+)?(?:final\s+|public\s+|open\s+)*class\s+(\w+)\s*:\s*(\w+)")
EXTENSION_LINE = re.compile(r"\s*(?:@MainActor\s+)?extension\s+(\w+)")
TEST_LINE = re.compile(r"\s*(?:@MainActor\s+)?(?:override\s+)?func\s+(test\w+)\s*\(\s*\)")


def all_tests(sources):
    """Every Class/testMethod in the given Swift sources, inherited ones included."""
    parent, own = {}, {}
    for text in sources:
        current = None
        for line in text.splitlines():
            if found := CLASS_LINE.match(line):
                current = found[1]
                parent[current] = found[2]
            elif found := EXTENSION_LINE.match(line):
                current = found[1]
            elif current and (found := TEST_LINE.match(line)):
                own.setdefault(current, set()).add(found[1])
    tests = []
    for name in sorted(parent):
        up, methods = name, set()
        visited = set()
        while up in parent:
            if up in visited:
                raise ValueError(f"cyclic test inheritance at {up}")
            visited.add(up)
            methods |= own.get(up, set())
            up = parent[up]
        if up == "XCTestCase":
            tests += [f"{name}/{method}" for method in sorted(methods)]
    return tests


def full_run(shards, tests):
    """[(test, device)] of the full shards. An entry that names no test is an error, not a shorter run."""
    rows = []
    for shard, device in FULL.items():
        if not shards[shard]:
            raise ValueError(f"empty UI shard: {shard}")
        for entry in shards[shard]:
            name = entry.removeprefix(BUNDLE).removesuffix("()")
            hits = [t for t in tests if t == name or t.startswith(name + "/")]
            if not entry.startswith(BUNDLE) or not hits:
                raise ValueError(f"{shard}: {entry} names no UI test")
            rows += [(t, device) for t in hits]
    return sorted(set(rows))


def picked_run(raw, head, tests):
    """Picked rows, [] for no UI impact, or None when only the full run can answer."""
    data = json.loads(raw)
    if not isinstance(data, dict) or data.get("head_sha") != head:
        raise ValueError("the picked tests are not for this head")
    if data.get("result") == "none":
        return []
    if data.get("result") == "everything":
        if data.get("classes") != []:
            raise ValueError("unexpected classes in full selection")
        return None
    classes = data.get("classes")
    if data.get("result") != "list" or not isinstance(classes, list) or not classes:
        raise ValueError("the picked tests are not a list")
    if not all(isinstance(c, str) and CLASS.match(c) for c in classes):
        raise ValueError("bad class name")
    rows = []
    for name in dict.fromkeys(classes):
        hits = [(t, "iphone") for t in tests if t.startswith(name + "/")]
        if not hits:
            raise ValueError(f"no UI tests for {name}")
        rows.extend(hits)
    return rows


def verdict(rows, parsed):
    """A pass on retry counts; a skip on retry does not erase the first failure."""
    done = {key: values[0][0] if values[-1][0] == "SKIP" else values[-1][0]
            for key, values in parsed.items()}
    if not rows or len(done) > len(rows):
        return "error", "unexpected test count"
    result = {row: done.get(f"T{n:03}") for n, row in enumerate(rows)}
    missing = sum(v is None for v in result.values())
    failed = [t.split("/")[1] for (t, _), v in result.items() if v not in ("PASS", "SKIP", None)]
    skipped = sum(v == "SKIP" for v in result.values())
    if missing:
        return "error", f"{missing} of {len(rows)} tests have no result, {len(failed)} failed"
    if not failed:
        return "success", f"{len(rows) - skipped} passed" + (f", {skipped} skipped" if skipped else "")
    text = f"{len(failed)} of {len(rows)} failed: "
    names = []
    for name in failed:
        rest = len(failed) - len(names) - 1
        if len(text + ", ".join(names + [name])) + (len(f" +{rest}") if rest else 0) > 140:
            break
        names.append(name)
    left = len(failed) - len(names)
    return "failure", text + ", ".join(names) + (f" +{left}" if left else "")


def order(rows):
    return "".join(f"T{n:03}-r1\t{BUNDLE}{test}\t{device}\n" for n, (test, device) in enumerate(rows))


def run(*args, **kwargs):
    return subprocess.run(args, capture_output=True, check=True, timeout=300, **kwargs).stdout


def open_pulls():
    owner, name = REPO.split("/")
    pages = json.loads(run("gh", "api", "graphql", "--paginate", "--slurp", "-F", f"owner={owner}",
                           "-F", f"name={name}", "-f", f"query={OPEN_PULLS}"))
    for page in pages:
        yield from page["data"]["repository"]["pullRequests"]["nodes"]


def published():
    """{head: artifact id} of the picked-tests files, the newest per head."""
    found = {}
    path = f"repos/{REPO}/actions/artifacts?name={ARTIFACT}&per_page=100"
    for page in json.loads(run("gh", "api", path, "--paginate", "--slurp")):
        for item in page["artifacts"]:
            if not item["expired"] and item["size_in_bytes"] <= MAX_FILE:
                found.setdefault(item["workflow_run"]["head_sha"], item["id"])
    return found


def picked_file(artifact):
    with zipfile.ZipFile(io.BytesIO(run("gh", "api", f"repos/{REPO}/actions/artifacts/{artifact}/zip"))) as z:
        with z.open(ARTIFACT + ".json") as f:
            return f.read(MAX_FILE)


class Runner:
    def __init__(self, state, job, live, compare_since=None):
        self.dir, self.job, self.live = state, job, live
        self.compare = Comparisons(state, compare_since, REPO, FULL, run) if live and compare_since else None
        self.pulls = {}
        self.file = state / "state.json"
        self.heads = json.loads(self.file.read_text()) if self.file.exists() else {}

    def save(self):
        if self.live:
            part = self.file.with_suffix(".tmp")
            part.write_text(json.dumps(self.heads, indent=1))
            part.replace(self.file)

    def post(self, head, state, text):
        print(f"{head[:8]} {state}: {text}", flush=True)
        if self.live and not self.heads.get(head, {}).get("shadow"):
            run("gh", "api", f"repos/{REPO}/statuses/{head}", "-f", f"state={state}", "-f", f"context={CONTEXT}",
                "-f", f"description={text}")

    @staticmethod
    def tests_for(head):
        names = run("git", "ls-tree", "-r", "--full-tree", "--name-only", head, "HerdrUITests/", text=True).splitlines()
        return all_tests(run("git", "show", f"{head}:{n}", text=True) for n in names if n.endswith(".swift"))

    def manifest(self, head):
        shards = json.loads(run("git", "show", f"{head}:.macserve.json"))["ui_test"]["shards"]
        return full_run(shards, self.tests_for(head))

    def rows_for(self, head, train, artifact):
        run("git", "fetch", "-q", "origin", head)
        if train:
            return self.manifest(head)
        return picked_run(picked_file(artifact), head, self.tests_for(head))

    def submit(self, head, rows):
        work = Path(tempfile.mkdtemp(prefix=head[:12] + "-", dir=self.dir))
        try:
            shutil.copytree(self.job, work, dirs_exist_ok=True)
            run("git", "archive", "--format=tar", "-o", str(work / "head.tar"), head)
            (work / "order.tsv").write_text(order(rows))
            run("git", "init", "-q", str(work))
        except (OSError, subprocess.SubprocessError):
            shutil.rmtree(work)
            raise

        # Fleetup records the job before launching it, but the client can die before
        # returning its id. Persist a unique lookup key before crossing that boundary.
        # Fleetup groups resource measurements by name. Identify this submission
        # by its command instead: status records the caller's cwd, not --dir.
        receipt = work.name
        item = self.heads[head]
        item.update(submitting=receipt, work=str(work))
        self.save()
        try:
            done = run("fleet-job", "submit", "--role", "isim", "--name", JOB_NAME,
                       "--host", "hetzner2", "--cpu", "4", "--mem", "5", "--needs", "docker",
                       "--wait-max", "8h", "--dir", str(work), "--out", "out",
                       "--", "bash", "./go.sh", receipt, text=True)
            if not done.strip():
                raise subprocess.SubprocessError(f"no submission receipt for {receipt}")
        except (OSError, subprocess.SubprocessError) as exc:
            # Only a reaped submit client plus a successful empty lookup proves
            # absence. Preserve that distinction if the lookup itself fails.
            item["reaped"] = True
            self.save()
            if (isinstance(exc, subprocess.CalledProcessError) and exc.returncode == 2) or self.by_receipt(receipt) is None:
                self.discard_unstarted(head)
            raise
        del item["submitting"]
        return done.strip(), str(work)

    def discard_unstarted(self, head):
        work = self.heads.pop(head)["work"]
        self.save()
        shutil.rmtree(work)

    @staticmethod
    def by_receipt(receipt):
        jobs = json.loads(run("fleet-job", "status", "--json", "--name", JOB_NAME))
        if not isinstance(jobs, list) or any(not isinstance(job["cmd"], list) for job in jobs):
            raise ValueError("invalid Fleetup job list")
        matches = [job for job in jobs if job["cmd"] == ["bash", "./go.sh", receipt]]
        if not matches:
            return None
        job, = matches
        if job["role"] != "isim":
            raise RuntimeError(f"unexpected owner for {receipt}")
        return job

    def start(self, head, train, artifact, *, shadow=False):
        try:
            rows = self.rows_for(head, train or shadow, artifact)
        except (subprocess.CalledProcessError, subprocess.TimeoutExpired) as e:
            # A failed fetch must not block other heads or be remembered as a completed run.
            print(f"{head[:8]} selection unavailable ({e.cmd[0]}): {e}; retry next pass", flush=True)
            return
        except (ValueError, KeyError, zipfile.BadZipFile) as e:
            self.heads[head] = {"train": train, "job": None, "shadow": shadow}
            if shadow:
                self.heads[head]["pr"] = self.pulls[head]["number"]
                self.compare.terminal(head, self.heads[head], "incomplete", reason="invalid selection")
            self.post(head, "error", f"not run: {e}"[:140])
            return
        if rows is None:
            self.heads[head] = {"train": False, "job": None, "waiting": bool(self.compare), "rows": []}
            return
        if shadow:
            # Fetching the sources can take long enough for a push or a train to supersede us.
            current = [p for p in open_pulls() if not p["isCrossRepository"] and p["headRefOid"] == head]
            if any(is_train(p) for p in current) or not any(
                    p["number"] == self.pulls[head]["number"] and eligible(p) for p in current):
                return
        self.heads[head] = item = {"train": train, "job": None, "rows": rows}
        if self.compare and head in self.pulls:
            item["pr"] = self.pulls[head]["number"]
        if shadow:
            item["shadow"] = True
        if not rows:
            print(f"{head[:8]} nothing to run", flush=True)
        elif self.live:
            item["job"], item["work"] = self.submit(head, rows)
            self.save()
            self.post(head, "pending", f"{len(rows)} tests")
        else:
            print(f"{head[:8]} would run {len(rows)} tests", flush=True)

    def finish(self, head, item, job):
        summary = Path(item["work"]) / "out" / "summary.tsv"
        if job["state"] == "exited" and job.get("exit") == 0 and summary.is_file():
            rows = [tuple(r) for r in item["rows"]]
            try:
                parsed = attempts(summary.read_text(errors="replace"))
                result = verdict(rows, parsed)
            except ValueError:
                result = ("error", "malformed test results")
        else:
            result = ("error", f"incomplete run, {job['state']}, exit {job.get('exit')}")
        if self.live and self.compare and "pr" in item:
            if result[0] == "error":
                self.compare.terminal(head, item, "incomplete", reason=result[1])
            else:
                self.compare.record(head, item, parsed)
        self.post(head, *result)
        item["job"] = None

    def cancel(self, job):
        # cancel waits for the worker and returns its (usually non-zero) exit code.
        try:
            run("fleet-job", "cancel", job)
        except subprocess.CalledProcessError:
            if json.loads(run("fleet-job", "status", "--json", job))["state"] != "exited":
                raise

    def pass_once(self):
        # Statuses belong to commits, not PRs. A train sharing a head takes precedence.
        active = {}
        self.pulls = {}
        for pr in open_pulls():
            if not pr["isCrossRepository"]:
                head = pr["headRefOid"]
                train = is_train(pr)
                if train and self.compare and (self.heads.get(head, {}).get("shadow") or
                                               self.compare.private_head(head)):
                    self.compare.shared_train(head, pr["number"])
                    continue
                active[head] = active.get(head, False) or train
                if self.compare and pr["baseRefName"] == "main" and (
                        head not in self.pulls or train or (not active[head] and self.pulls[head]["isDraft"])):
                    self.pulls[head] = pr
        for head, item in list(self.heads.items()):
            job = None
            if "submitting" in item:
                job = self.by_receipt(item["submitting"])
                if job is None:
                    if item.get("reaped") and self.live:
                        self.discard_unstarted(head)
                        continue
                    # An interrupted pass may have left its submit client alive.
                    raise RuntimeError(f"unconfirmed submission: {item['submitting']}")
                item["job"] = job["id"]
                del item["submitting"]
                item.pop("reaped", None)
                if job["state"] not in ("exited", "lost"):
                    self.save()
                    if head in active and self.live:
                        self.post(head, "pending", f"{len(item['rows'])} tests")
            elif item["job"]:
                # The fleet-wide list omits old or unreadable records. Lookup errors
                # for our one outstanding id must leave the archive intact.
                job = json.loads(run("fleet-job", "status", "--json", item["job"]))
            superseded = head not in active or (active[head] and not item["train"] and not item.get("shadow"))
            if item.get("shadow") and self.compare and head not in self.pulls and job:
                # A private run does not delay a merge. Let it finish for that exact merged
                # head, but cancel a pushed-away or abandoned head just like an ordinary run.
                superseded = self.compare.disposition({"head": head, "pr": item["pr"]}) != "merged"
            state = job["state"] if job else None
            if job and state not in ("exited", "lost"):
                # Only a running worker can be cancelled. A starting worker or a
                # new Fleetup state still owns its slot and archive.
                if not (superseded and self.live and state == "running"):
                    continue
                self.cancel(item["job"])
                state = "exited"
            if superseded:
                if self.live and self.compare and item.get("shadow"):
                    self.compare.terminal(head, item, "superseded")
                if job and self.live:
                    self.post(head, "error", "cancelled: superseded or closed")
                del self.heads[head]
            elif job:
                self.finish(head, item, job)
            else:
                continue
            if self.live and state == "exited":
                (Path(item.pop("work")) / "head.tar").unlink(missing_ok=True)
            self.save()
        if any(item["job"] for item in self.heads.values()):
            return
        artifacts = None
        for head in sorted(active, key=active.get, reverse=True):
            if head in self.heads:
                continue
            if not active[head]:
                if artifacts is None:
                    artifacts = published()
                if head not in artifacts:
                    continue
            self.start(head, active[head], None if active[head] else artifacts[head])
            self.save()
            if self.heads.get(head, {}).get("job"):
                return

        # Never take the only slot ahead of a train or an ordinary selected job.
        if self.compare:
            for head, pr in self.pulls.items():
                if not self.heads.get(head, {}).get("waiting") or not eligible(pr):
                    continue
                if self.compare.ready(head):
                    self.start(head, False, None, shadow=True)
                    self.save()
                    if self.heads[head]["job"]:
                        return


def is_train(pr):
    return pr["baseRefName"] == "main" and pr["headRefName"].startswith(PREFIX)


def eligible(pr):
    return pr["baseRefName"] == "main" and not pr["isDraft"] and not is_train(pr)


if __name__ == "__main__":
    p = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    p.add_argument("--state", type=Path, required=True)
    p.add_argument("--job", type=Path, required=True)
    p.add_argument("--live", action="store_true")
    p.add_argument("--compare-since", type=utc, help="first eligible Mac start, UTC YYYY-MM-DDTHH:MM:SSZ")
    a = p.parse_args()
    runner = Runner(a.state, a.job, a.live, a.compare_since)
    runner.pass_once()
    if runner.compare:
        runner.compare.collect(runner.manifest)
