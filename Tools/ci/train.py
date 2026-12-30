#!/usr/bin/env python3
"""Merge trains: ready pull requests share one full simulator run, then merge together.

    python3 Tools/ci/train.py ready PR SHA [--withdraw]     mark a reviewed head as ready to share a run
    python3 Tools/ci/train.py plan  [--size 4]              which pull requests could go now
    python3 Tools/ci/train.py start [--members N N ...]     build the batch, push it, open its PR
    python3 Tools/ci/train.py step TRAIN_PR [--split] [--land]

A pull request joins when it targets main and its head has the `ci/batch` status and green fast
checks. The status sits on the commit, so a later push never inherits it. --members only picks
among marked pull requests. One already in an open batch waits for it. It rides alone
when its review level is level3_required (or unknown), it changes a version, or it changes CI
itself (ALONE). Members stay drafts, so only the batch's own pull request buys a full run.

Each member is merged onto the batch with a merge commit, so GitHub marks it merged when the
batch lands; one that does not merge cleanly is left out, never resolved here. The batch's
commits are its only record of who is in it: `step` reads the members back from them.

`step` says what the batch's checks mean: waiting, green, red, studio (every failure is a test
runner the simulator would not launch: ask for a rerun, do not split) or stale (a member moved,
closed, went red or was withdrawn, or main has since changed a file the batch changes or one
that affects everything: close its pull request, then start again). A change to UI test selectors
with Swift sources may cross independent relay or documentation changes. `main_ahead` counts the commits on main that the batch was
not tested with, `overlap` names those files. It changes nothing unless told to: --split replaces a red batch with
its two halves, --land merges a green one at exactly the tested head.
"""
import argparse
import json
import re
import secrets
import subprocess
import sys
import tempfile
import time
import urllib.request

from ci_scope import BUILD_DIRS
from macserve_config import UI_SELECTOR

REPO = "themartianapp/herdrup"
READY = "ci/batch"
PREFIX = "train/"
SIMULATOR_CONFIG = ".macserve.json"
ALONE = (".github/", SIMULATOR_CONFIG, "Tools/ci/")
# With ALONE, what can affect everything: never separate from another change.
SHARED = re.compile(r"^(project\.yml|(.*/)?Package\.(swift|resolved))$")
VERSION = re.compile(r"^[+-]\s*(MARKETING_VERSION|CURRENT_PROJECT_VERSION)\b", re.M)
FAST = ("mac-evidence/fast/smoke", "mac-evidence/org-ios-sim-build-v1", "HerdrKit and SwiftTerm (Linux)")
FULL = "mac-evidence/full/"
FAILED = ("FAILURE", "ERROR", "TIMED_OUT")


def run(*args, check=True):
    done = subprocess.run(args, capture_output=True, text=True, errors="replace")
    if check and done.returncode:
        raise RuntimeError(f"{' '.join(args[:4])}: {done.stderr.strip()}")
    return done


def git(*args, check=True):
    return run("git", *args, check=check)


def changed(base, head):
    """Root-relative paths -> regular file wherever present. A rename counts as both names."""
    fork = git("merge-base", base, head).stdout.strip()
    # Text mode folds CR into LF and replaces undecodable bytes, merging distinct paths.
    diff = subprocess.check_output(["git", "diff", "--raw", "--no-renames", "--no-relative", "-z", fork, head])
    # With renames off, every header has exactly one path. Inspect both modes: even a
    # .swift file can link outside the build directories. 000000 means add or delete.
    fields = iter(diff.split(b"\0"))
    regular = {b"000000", b"100644", b"100755"}
    paths = {}
    for header, path in zip(fields, fields):
        old, new, _ = header[1:].split(b" ", 2)
        paths[path.decode("utf-8", "surrogateescape")] = old in regular and new in regular
    return paths


def checks_of(pr):
    """{name: result}, the newest run of each. gh gives a run that has not started the year 1."""
    def when(check):
        started = check.get("startedAt") or ""
        return "9999" if started.startswith("0001") else started
    return {c.get("name") or c.get("context"): (c.get("conclusion") or c.get("state") or "").upper()
            for c in sorted(pr["statusCheckRollup"], key=when)}


def unfit(pr):
    """Why `pr` may be in no batch, or None: it must be open, target main and have a marked head."""
    if pr["state"] != "OPEN":
        return pr["state"].lower()
    if pr["baseRefName"] != "main":
        return f"targets {pr['baseRefName']}"
    return None if checks_of(pr).get(READY) == "SUCCESS" else f"no {READY} mark on its head"


def refusal(pr):
    """Why `pr` cannot join a batch now, or None."""
    checks = checks_of(pr)
    waiting = [name for name in FAST if checks.get(name) != "SUCCESS"]
    return unfit(pr) or (f"fast checks not green: {', '.join(waiting)}" if waiting else None)


def withdrawn(member, now):
    """Why a batch may no longer carry `member`, whose pull request is `now`, or None."""
    if now["headRefOid"] != member["head"]:
        return "head changed"
    checks = checks_of(now)
    red = [name for name in FAST if checks.get(name) in FAILED]
    return unfit(now) or (f"fast checks red: {', '.join(red)}" if red else None)


def solo(level, files, diff):
    """Why a pull request must ride alone, or None. Unknown review levels ride alone."""
    if level not in ("level1_no_review", "level2_background"):
        return f"review level {level or 'unknown'}"
    own = [f for f in files if f.startswith(ALONE)]
    if own:
        return f"changes CI: {own[0]}"
    return "changes the app version" if VERSION.search(diff) else None


def batch(candidates, size):
    """The next batch: the oldest candidate, alone when it must be, else with up to size-1
    later ones that may share."""
    if not candidates:
        return []
    if candidates[0]["solo"]:
        return candidates[:1]
    return [c for c in candidates if not c["solo"]][:size]


def merge_all(members, git):
    """Merges the members onto the checkout `git` runs in; returns (merged, left out)."""
    merged, out = [], []
    for m in members:
        message = f"Merge pull request #{m['number']}: {m['title']}"
        before = git("rev-parse", "HEAD").stdout
        if git("merge", "-q", "--no-ff", "-m", message, m["head"], check=False).returncode:
            git("merge", "--abort", check=False)
            out.append({"number": m["number"], "why": "does not merge cleanly onto the batch"})
        elif git("rev-parse", "HEAD").stdout == before:
            out.append({"number": m["number"], "why": "already contained in main or an earlier member"})
        else:
            merged.append(m)
    return merged, out


def members_of(base, head):
    """[{number, title, head}] read back from the batch's merge commits, oldest first. Any
    other commit, or a merge with content of its own, was in no member's review: refused."""
    members = []
    for line in git("log", "--first-parent", "--reverse", "--format=%H%x09%P%x09%s", f"{base}..{head}").stdout.splitlines():
        sha, parents, subject = line.split("\t", 2)
        found = re.match(r"Merge pull request #(\d+): (.*)$", subject)
        if not found or len(parents.split()) != 2:
            raise RuntimeError(f"{sha[:8]} on the batch is not one of its merges: {subject}")
        clean = git("merge-tree", "--write-tree", *parents.split(), check=False)
        if clean.returncode or clean.stdout.strip() != git("rev-parse", f"{sha}^{{tree}}").stdout.strip():
            raise RuntimeError(f"{sha[:8]} on the batch is not a plain merge of its member: {subject}")
        members.append({"number": int(found[1]), "title": found[2], "head": parents.split()[1]})
    return members


def verdict(checks, required):
    """(waiting|green|red, names). A required check that is missing, skipped or cancelled is
    neither green nor a reason to split."""
    if not any(name.startswith(FULL) for name in required):
        raise RuntimeError(f"main requires no {FULL} check, so nothing here proves a batch")
    failed = [n for n in required if checks.get(n) in FAILED]
    if failed:
        return "red", failed
    open_ = [n for n in required if checks.get(n) != "SUCCESS"]
    return ("waiting", open_) if open_ else ("green", [])


def only_ui_selectors(main, head):
    """The same simulator configuration except for test lists in existing UI shards."""
    configs = []
    for rev in (main, head):
        blob = git("show", f"{rev}:{SIMULATOR_CONFIG}", check=False)
        if blob.returncode:
            return False
        try:
            config = json.loads(blob.stdout)
            shards = config["ui_test"]["shards"]
        except (ValueError, KeyError, TypeError):
            return False
        if not isinstance(shards, dict):
            return False
        for name, tests in shards.items():
            if not isinstance(tests, list) or not tests or not all(
                    isinstance(test, str) and UI_SELECTOR.fullmatch(test)
                    for test in tests):
                return False
            shards[name] = None
        configs.append(config)
    return configs[0] == configs[1]


def independent_of_swift(path):
    """Skipping the simulator alone isn't enough. Linux Swift tests also read the
    account service's vectors and the source layout in docs/DESIGN.md."""
    return (path.startswith(("GuestRelay/src/", "GuestRelay/test/"))
            or (path.startswith(("docs/", "GuestRelay/")) and path.endswith(".md")
                and path != "docs/DESIGN.md"))


def overlap(head, main):
    """Files that make `head` untested on top of `main`: changed on both sides since they parted,
    or on either side and shared by everything. Simulator shards can cross a narrow
    set of changes independent of both the app and its Linux tests."""
    incoming = changed(head, main)
    theirs = incoming.keys()
    if not theirs:
        return []
    inputs = changed(main, head)
    ours = inputs.keys()
    shared = {f for f in ours | theirs if f.startswith(ALONE) or SHARED.match(f)}
    # A project or package manifest can make a previously unrelated path a build input.
    # So can a script shard. Only test selectors can cross unrelated main changes.
    if (shared == {SIMULATOR_CONFIG} and SIMULATOR_CONFIG in ours
            and all(incoming.values()) and all(independent_of_swift(f) for f in theirs)
            and all(f == SIMULATOR_CONFIG or (f.startswith(BUILD_DIRS) and f.endswith(".swift"))
                    for f in ours)
            and all(inputs.values())
            and only_ui_selectors(main, head)):
        return sorted(ours & theirs)
    return sorted(ours & theirs | shared)


def only_launch_failures(cases):
    """True when no test failed for good and only the test runner did (see DESIGN.md, `font`)."""
    outcomes = {}
    for case in cases:
        outcomes.setdefault(case["id"], []).append(case["outcome"])
    red = [name for name, seen in outcomes.items() if "failed" in seen and "passed" not in seen]
    return bool(red) and all("encountered an error" in name for name in red)


def fresh_name():
    return PREFIX + time.strftime("%Y%m%d-%H%M%S-", time.gmtime()) + secrets.token_hex(2)


class Train:
    def __init__(self, macserve):
        self.macserve = macserve

    def gh(self, *args):
        return run("gh", *args, "--repo", REPO).stdout

    def api(self, path, *args):
        return json.loads(run("gh", "api", *args, f"repos/{REPO}/{path}").stdout)

    def view(self, number):
        fields = "number,title,state,mergeable,headRefOid,baseRefName,statusCheckRollup,mergeCommit"
        return json.loads(self.gh("pr", "view", str(number), "--json", fields))

    def mark(self, number, head, state):
        self.api(f"statuses/{head}", "-f", f"state={state}", "-f", f"context={READY}", "-f",
                 f"description=#{number}: " + ("may share a full run" if state == "success" else "withdrawn"))

    def ready(self, number, sha, withdraw):
        head = self.view(number)["headRefOid"]
        if head != sha:
            raise RuntimeError(f"#{number} is at {head}, not at {sha}")
        self.mark(number, sha, "failure" if withdraw else "success")
        return {"number": number, "head": sha, "ready": not withdraw}

    def candidate(self, pr, trains):
        """(candidate, None) or (None, refusal)."""
        n, head = pr["number"], pr["headRefOid"]
        why = refusal(pr)
        if not why:
            git("fetch", "-q", "origin", "main", head)
            riding = [t["number"] for t in trains
                      if not git("merge-base", "--is-ancestor", head, t["headRefOid"], check=False).returncode]
            why = f"already in #{riding[0]}" if riding else None
        if why:
            return None, {"number": n, "why": why}
        level = run("gitmoot", "review", "level", "--repo", REPO, "--pr", str(n), check=False).stdout
        level = re.search(r"^level: (\S+)", level, re.M)
        diff = git("diff", "origin/main..." + head).stdout
        return {"number": n, "title": pr["title"], "head": head,
                "solo": solo(level and level[1], sorted(changed("origin/main", head)), diff)}, None

    def plan(self, size, named):
        listed = json.loads(self.gh("pr", "list", "--base", "main", "--state", "open", "--limit", "1000",
                                    "--json", "number,createdAt,headRefName,headRefOid,statusCheckRollup"))
        trains = [p for p in listed if p["headRefName"].startswith(PREFIX)]
        if trains:
            git("fetch", "-q", "origin", *[t["headRefOid"] for t in trains])
        prs = [self.view(n) for n in named or [
            p["number"] for p in sorted(listed, key=lambda p: p["createdAt"]) if READY in checks_of(p)]]
        ready, refused = [], []
        for pr in prs:
            candidate, why = self.candidate(pr, trains)
            (ready.append(candidate) if candidate else refused.append(why))
        members = batch(ready, size)
        return {"members": members, "waiting": [r["number"] for r in ready if r not in members], "refused": refused}

    def start(self, size, named):
        result = self.plan(size, named)
        if result["members"]:
            result.update(self.open(result["members"], fresh_name()))
        return result

    def open(self, members, name):
        """Merges the members on origin/main in a scratch checkout, pushes it as `name` and
        opens its pull request, ready for review so that the full checks run."""
        git("fetch", "-q", "origin", "main", *[m["head"] for m in members])
        with tempfile.TemporaryDirectory(prefix="train-") as scratch:
            git("worktree", "add", "-q", "--detach", scratch, "origin/main")
            try:
                there = lambda *a, **k: git("-C", scratch, *a, **k)
                merged, out = merge_all(members, there)
                if not merged:
                    return {"left_out": out}
                head = there("rev-parse", "HEAD").stdout.strip()
                there("push", "-q", "origin", f"HEAD:refs/heads/{name}")
            finally:
                git("worktree", "remove", "--force", "--", scratch, check=False)
        body = "One full run for:\n\n" + "\n".join(f"- #{m['number']} at {m['head']}" for m in merged) + (
            "\n\nMade by `Tools/ci/train.py`. Do not push to this branch: it is merged only at the head it built.")
        url = self.gh("pr", "create", "--head", name, "--base", "main", "--body", body,
                      "--title", "train: " + ", ".join(f"#{m['number']}" for m in merged)).strip()
        return {"pull_request": url, "head": head, "merged": [m["number"] for m in merged], "left_out": out}

    def studio_only(self, head, failed):
        """True when each failed check is a UI job in which only the test runner failed."""
        get = lambda path: json.load(urllib.request.urlopen(f"{self.macserve}{path}", timeout=60))
        latest = {}
        for job in get("/jobs?limit=200")["items"]:   # newest first
            if job["sha"] == head and job["kind"] == "simulator_ui_test":
                latest.setdefault(job["requested"]["shard"], job["id"])
        jobs = [latest.get(name.rsplit("/", 1)[-1]) for name in failed]
        return all(jobs) and all(only_launch_failures(get(f"/jobs/{j}/results")["cases"]) for j in jobs)

    def land(self, number, head, result):
        """Merges the batch onto the main that `result` was worked out for. GitHub cannot be told
        to refuse another main, so landed() looks at the merge again."""
        if git("ls-remote", "origin", "refs/heads/main").stdout.split()[0] != result["main"]:
            return {**result, "state": "waiting", "checks": ["main moved during this step"]}
        record = f"Tested at {head}. main_ahead: {result['main_ahead']}, overlap: none, main: {result['main']}"
        self.gh("pr", "merge", str(number), "--merge", "--match-head-commit", head, "--body", record)
        return self.landed(self.view(number))

    def landed(self, pr):
        """What a merged batch really landed on. `step` answers this again whenever it is asked."""
        head, merge = pr["headRefOid"], pr["mergeCommit"]["oid"]
        git("fetch", "-q", "origin", "main", head)
        onto = git("rev-parse", f"{merge}^1").stdout.strip()
        return {"train": pr["number"], "head": head, "members": [m["number"] for m in members_of(onto, head)],
                "state": "landed", "merge": merge, "main": onto,
                "main_ahead": int(git("rev-list", "--count", f"{head}..{onto}").stdout), "overlap": overlap(head, onto)}

    def step(self, number, split, land):
        pr = self.view(number)
        head = pr["headRefOid"]
        if pr["state"] == "MERGED":
            return self.landed(pr)
        git("fetch", "-q", "origin", "main", head)
        members = members_of("origin/main", head)
        result = {"train": number, "head": head, "members": [m["number"] for m in members]}
        if pr["state"] != "OPEN":
            return {**result, "state": pr["state"].lower()}
        gone = {m["number"]: why for m in members if (why := withdrawn(m, self.view(m["number"])))}
        if gone:
            return {**result, "state": "stale", "withdrawn": gone}
        main = git("rev-parse", "origin/main").stdout.strip()
        result.update(main=main, main_ahead=int(git("rev-list", "--count", f"{head}..{main}").stdout),
                      overlap=overlap(head, main))
        required = self.api("branches/main")["protection"]["required_status_checks"]["contexts"]
        state, names = verdict(checks_of(pr), required)
        result.update(state=state, checks=names)
        if state == "red" and self.studio_only(head, names):
            result["state"] = "studio"
        elif state == "red" and len(members) == 1:
            result["culprit"] = members[0]["number"]
        elif state == "red" and split:
            middle = (len(members) + 1) // 2
            result["halves"] = []
            try:
                for half in (members[:middle], members[middle:]):
                    result["halves"].append(self.open(half, fresh_name()))
            except Exception:   # leave the red train as it was, so that --split can run again
                for half in result["halves"]:
                    if "pull_request" in half:
                        self.gh("pr", "close", half["pull_request"].rsplit("/", 1)[-1], "--comment", "The split failed.")
                raise
            self.gh("pr", "close", str(number), "--comment", "Red: split into " + " and ".join(
                h.get("pull_request", "nothing (it no longer merges cleanly)") for h in result["halves"]))
        elif state == "green" and pr["mergeable"] != "MERGEABLE":
            result["state"] = "stale" if pr["mergeable"] == "CONFLICTING" else "waiting"
        elif state == "green" and result["overlap"]:
            result["state"] = "stale"
        elif state == "green" and land:
            return self.land(number, head, result)
        return result


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--macserve", default="http://127.0.0.1:7700/herdrup-ci/macserve-builds/v1")
    commands = p.add_subparsers(dest="command", required=True)
    c = commands.add_parser("ready")
    c.add_argument("number", type=int)
    c.add_argument("sha")
    c.add_argument("--withdraw", action="store_true")
    for name in ("plan", "start"):
        c = commands.add_parser(name)
        c.add_argument("--size", type=int, default=4)
        c.add_argument("--members", type=int, nargs="+", default=[])
    c = commands.add_parser("step")
    c.add_argument("train", type=int)
    c.add_argument("--split", action="store_true")
    c.add_argument("--land", action="store_true")
    a = p.parse_args()
    train = Train(a.macserve)
    if a.command == "step":
        result = train.step(a.train, a.split, a.land)
    elif a.command == "ready":
        result = train.ready(a.number, a.sha, a.withdraw)
    else:
        result = getattr(train, a.command)(a.size, a.members)
    json.dump(result, sys.stdout, indent=1)
    print()


if __name__ == "__main__":
    main()
