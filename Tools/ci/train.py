#!/usr/bin/env python3
"""Merge trains: ready pull requests share one full simulator run, then merge together.

    python3 Tools/ci/train.py plan  [--size 4]              which pull requests could go now
    python3 Tools/ci/train.py start [--members N N ...]     build the batch, push it, open its PR
    python3 Tools/ci/train.py step TRAIN_PR [--split] [--land]

A pull request joins when it carries the `ci:batch` label, targets main, its fast checks pass and
its head is still the commit that was labelled. Naming it with --members labels it at its head. It rides alone
when its review level is level3_required (or unknown), it changes a version, or it changes CI
itself (ALONE). Members stay drafts, so only the batch's own pull request buys a full run.

Each member is merged onto the batch with a merge commit, so GitHub marks it merged when the
batch lands; one that does not merge cleanly is left out, never resolved here. The batch's
commits are its only record of who is in it: `step` reads the members back from them.

`step` says what the batch's checks mean: waiting, green, red, studio (every failure is a test
runner the simulator would not launch: ask for a rerun, do not split) or stale (a member moved,
closed, went red or lost its label, or main has since changed a file the batch changes or one
that affects everything: start again). `main_ahead` counts the commits on main that the batch was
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

REPO = "themartianapp/herdrup"
LABEL = "ci:batch"
ALONE = (".github/", ".macserve.json", "Tools/ci/")
# A change here can affect everything, so it never counts as separate from another change.
SHARED = re.compile(r"^(\.github/|\.macserve\.json$|Tools/ci/|project\.yml$|(.*/)?Package\.(swift|resolved)$)")
VERSION = re.compile(r"^[+-]\s*(MARKETING_VERSION|CURRENT_PROJECT_VERSION)\b", re.M)
FAST = ("mac-evidence/fast/smoke", "mac-evidence/org-ios-sim-build-v1", "HerdrKit and SwiftTerm (Linux)")
FULL = "mac-evidence/full/"
FAILED = ("FAILURE", "ERROR", "TIMED_OUT")


def run(*args, check=True):
    done = subprocess.run(args, capture_output=True, text=True)
    if check and done.returncode:
        raise RuntimeError(f"{' '.join(args[:4])}: {done.stderr.strip()}")
    return done


def checks_of(pr):
    return {c.get("name") or c.get("context"): (c.get("conclusion") or c.get("state") or "").upper()
            for c in pr["statusCheckRollup"]}


def labelled_head(timeline, rollup):
    """True when LABEL was added at the current head. GitHub lists a commit by its commit date, so
    one pushed after the label can sit before it: the head's checks must have started first too."""
    labelled = None
    for event in timeline:
        kind = event.get("event")
        if kind == "labeled" and event.get("label", {}).get("name") == LABEL:
            labelled = event["created_at"]
        elif kind in ("committed", "head_ref_force_pushed"):
            labelled = None
    started = [c["startedAt"] for c in rollup if c.get("startedAt")]
    return bool(labelled and started) and min(started) < labelled


def refusal(pr):
    """Why `pr` cannot join any batch now, or None."""
    if pr["baseRefName"] != "main":
        return f"targets {pr['baseRefName']}"
    checks = checks_of(pr)
    waiting = [name for name in FAST if checks.get(name) != "SUCCESS"]
    return f"fast checks not green: {', '.join(waiting)}" if waiting else None


def withdrawn(member, now):
    """Why a batch may no longer carry `member`, whose pull request is `now`, or None."""
    if now["state"] != "OPEN":
        return now["state"].lower()
    if now["headRefOid"] != member["head"]:
        return "head changed"
    if LABEL not in [label["name"] for label in now["labels"]]:
        return f"{LABEL} was removed"
    checks = checks_of(now)
    red = [name for name in FAST if checks.get(name) in FAILED]
    return f"fast checks red: {', '.join(red)}" if red else None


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


def members_of(git, base, head):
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


def overlap(git, head, main):
    """Files that make `head` untested on top of `main`: changed on both sides since they parted,
    or on either side and shared by everything. A rename counts as both its names."""
    fork = git("merge-base", head, main).stdout.strip()
    if fork == git("rev-parse", main).stdout.strip():
        return []
    ours, theirs = (set(git("diff", "--no-renames", "--name-only", "-z", fork, side).stdout.split("\0")) - {""}
                    for side in (head, main))
    return sorted(ours & theirs | {f for f in ours | theirs if SHARED.match(f)})


def only_launch_failures(cases):
    """True when no test failed for good and only the test runner did (see DESIGN.md, `font`)."""
    outcomes = {}
    for case in cases:
        outcomes.setdefault(case["id"], []).append(case["outcome"])
    red = [name for name, seen in outcomes.items() if "failed" in seen and "passed" not in seen]
    return bool(red) and all("encountered an error" in name for name in red)


def fresh_name():
    return time.strftime("train/%Y%m%d-%H%M%S-", time.gmtime()) + secrets.token_hex(2)


class Train:
    def __init__(self, macserve):
        self.macserve = macserve

    def gh(self, *args):
        return run("gh", *args, "--repo", REPO).stdout

    def api(self, path, *args):
        return json.loads(run("gh", "api", *args, f"repos/{REPO}/{path}").stdout)

    def view(self, number):
        fields = "number,title,state,mergeable,headRefOid,headRefName,baseRefName,statusCheckRollup,labels"
        return json.loads(self.gh("pr", "view", str(number), "--json", fields))

    def candidate(self, pr, labelled):
        """(candidate, None) or (None, refusal)."""
        n = pr["number"]
        why = refusal(pr)
        if labelled and not why:
            pages = self.api(f"issues/{n}/timeline?per_page=100", "--paginate", "--slurp")
            if not labelled_head([e for page in pages for e in page], pr["statusCheckRollup"]):
                why = f"head changed after {LABEL} was added"
        if why:
            return None, {"number": n, "why": why}
        level = run("gitmoot", "review", "level", "--repo", REPO, "--pr", str(n), check=False).stdout
        level = re.search(r"^level: (\S+)", level, re.M)
        diff = self.gh("pr", "diff", str(n))
        files = [f for pair in re.findall(r"^diff --git a/(.*) b/(.*)$", diff, re.M) for f in pair]
        return {"number": n, "title": pr["title"], "head": pr["headRefOid"],
                "solo": solo(level and level[1], files, diff)}, None

    def plan(self, size, named):
        if named:
            prs = [self.view(n) for n in named]
        else:
            listed = json.loads(self.gh("pr", "list", "--label", LABEL, "--state", "open", "--limit", "50",
                                        "--json", "number,createdAt"))
            prs = [self.view(p["number"]) for p in sorted(listed, key=lambda p: p["createdAt"])]
        ready, refused = [], []
        for pr in prs:
            candidate, why = self.candidate(pr, not named)
            (ready.append(candidate) if candidate else refused.append(why))
        members = batch(ready, size)
        return {"members": members, "waiting": [r["number"] for r in ready if r not in members], "refused": refused}

    def start(self, size, named):
        result = self.plan(size, named)
        for m in result["members"] if named else []:
            self.gh("pr", "edit", str(m["number"]), "--add-label", LABEL)
        if result["members"]:
            result.update(self.open(result["members"], fresh_name()))
        return result

    def open(self, members, name):
        """Merges the members on origin/main in a scratch checkout, pushes it as `name` and
        opens its pull request, ready for review so that the full checks run."""
        run("git", "fetch", "-q", "origin", "main", *[m["head"] for m in members])
        with tempfile.TemporaryDirectory(prefix="train-") as scratch:
            run("git", "worktree", "add", "-q", "--detach", scratch, "origin/main")
            try:
                git = lambda *a, **k: run("git", "-C", scratch, *a, **k)
                merged, out = merge_all(members, git)
                if not merged:
                    return {"left_out": out}
                head = git("rev-parse", "HEAD").stdout.strip()
                git("push", "-q", "origin", f"HEAD:refs/heads/{name}")
            finally:
                run("git", "worktree", "remove", "--force", "--", scratch, check=False)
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
        to refuse another main, so the merge is checked again afterwards."""
        main = result["main"]
        if run("git", "ls-remote", "origin", "refs/heads/main").stdout.split()[0] != main:
            result.update(state="waiting", checks=["main moved during this step"])
            return
        record = f"Tested at {head}. main_ahead: {result['main_ahead']}, overlap: none, main: {main}"
        self.gh("pr", "merge", str(number), "--merge", "--match-head-commit", head, "--body", record)
        result["state"] = "landed"
        run("git", "fetch", "-q", "origin", "main")
        merge = json.loads(self.gh("pr", "view", str(number), "--json", "mergeCommit"))["mergeCommit"]["oid"]
        onto = run("git", "rev-parse", f"{merge}^1").stdout.strip()
        result["merge"] = merge
        if onto != main:
            result.update(landed_on=onto, overlap=overlap(lambda *a: run("git", *a), head, onto))

    def step(self, number, split, land):
        pr = self.view(number)
        head = pr["headRefOid"]
        run("git", "fetch", "-q", "origin", "main", head)
        members = members_of(lambda *a, **k: run("git", *a, **k), "origin/main", head)
        result = {"train": number, "head": head, "members": [m["number"] for m in members]}
        if pr["state"] != "OPEN":
            return {**result, "state": pr["state"].lower()}
        gone = {m["number"]: why for m in members if (why := withdrawn(m, self.view(m["number"])))}
        if gone:
            return {**result, "state": "stale", "withdrawn": gone}
        git = lambda *a, **k: run("git", *a, **k)
        main = git("rev-parse", "origin/main").stdout.strip()
        result.update(main=main, main_ahead=int(git("rev-list", "--count", f"{head}..{main}").stdout),
                      overlap=overlap(git, head, main))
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
            self.land(number, head, result)
        return result


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--macserve", default="http://127.0.0.1:7700/herdrup-ci/macserve-builds/v1")
    commands = p.add_subparsers(dest="command", required=True)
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
    else:
        result = getattr(train, a.command)(a.size, a.members)
    json.dump(result, sys.stdout, indent=1)
    print()


if __name__ == "__main__":
    main()
