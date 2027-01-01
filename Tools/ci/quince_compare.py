"""Read existing Mac evidence only. Never publish a check or start a Mac job.

A pending receipt outlives the PR in the scheduler. Only a merged final head with complete
coverage can become a match. Keep attempts, not logs; a disagreement needs human review.
"""
import json
import re
import subprocess
import urllib.request
from datetime import datetime
from pathlib import Path


MAC_APP = 5325850  # macserve-jerry
PREFIX = "mac-evidence/full/"
OTHER_SHARDS = {"font", "in-app", "settings-stack"}
OUTCOMES = {"passed": "PASS", "failed": "FAIL", "skipped": "SKIP"}
UNAVAILABLE = (OSError, ValueError, KeyError, TypeError, subprocess.SubprocessError)


def utc(value):
    return datetime.strptime(value, "%Y-%m-%dT%H:%M:%SZ")


def save(path, data):
    part = path.with_suffix(".tmp")
    part.write_text(json.dumps(data, sort_keys=True) + "\n")
    part.replace(path)


def mac_results(job):
    url = f"http://127.0.0.1:7700/isim/macserve-builds/v1/jobs/{job}/results"
    with urllib.request.urlopen(url, timeout=15) as response:
        return json.load(response)


def mac_rows(results, device):
    cases = results["cases"]
    if results["parse_status"] != "parsed" or not cases or len(cases) != results["tests"]:
        raise ValueError("incomplete Mac result")
    rows = {}
    for case in cases:
        name = case["id"].removesuffix("()")
        suite = "/HerdrUITests/" + name.split("/")[0]
        if not re.fullmatch(r"\w+/\w+", name) or not (case["suite"] or "").endswith(suite):
            raise ValueError("unidentified Mac test")
        attempts = rows.setdefault((name, device), [])
        if case["attempt"] != len(attempts) + 1:
            raise ValueError("missing or duplicate Mac attempt")
        attempts.append(OUTCOMES[case["outcome"]])
    return rows


def quince_rows(rows, text):
    results = {}
    for line in text.splitlines():
        fields = line.split("\t")
        if len(fields) < 6 or not re.fullmatch(r"T\d{3,}-r[12]", fields[0]):
            raise ValueError("invalid Quince row")
        number = int(fields[0][1:-3])
        if number >= len(rows):
            raise ValueError("unexpected Quince test")
        name, device = rows[number]
        if not re.fullmatch(r"\w+/\w+", name) or fields[4:6] != [device, "HerdrUITests/" + name]:
            raise ValueError("wrong Quince test or device")
        attempts = results.setdefault((name, device), [])
        if int(fields[0][-1]) != len(attempts) + 1 or fields[1] not in {"PASS", "FAIL", "SKIP", "TIMEOUT", "CRASH"}:
            raise ValueError("invalid Quince attempt")
        attempts.append(fields[1])
    if not results or len(results) != len(rows):
        raise ValueError("incomplete Quince result")
    return [[*key, attempts] for key, attempts in sorted(results.items())]


class Comparisons:
    def __init__(self, state, since, repo, devices, run):
        self.dir = state / "comparisons"
        self.dir.mkdir(exist_ok=True)
        self.since, self.repo, self.devices, self.run = since, repo, devices, run

    def checks(self, head):
        path = f"repos/{self.repo}/commits/{head}/check-runs?app_id={MAC_APP}&filter=latest&per_page=100"
        pages = json.loads(self.run("gh", "api", path, "--paginate", "--slurp"))
        found = {}
        for page in pages:
            for check in page["check_runs"]:
                if check["app"]["id"] != MAC_APP or check["head_sha"] != head or not check["name"].startswith(PREFIX):
                    continue
                shard = check["name"][len(PREFIX):]
                if shard not in self.devices and shard not in OTHER_SHARDS:
                    continue
                if shard in found:
                    raise ValueError("ambiguous Mac check")
                found[shard] = check
        return found

    def started(self, check):
        return ((check["status"] == "in_progress" and not check.get("conclusion")) or
                (check["status"] == "completed" and check["conclusion"] == "success")) and bool(
            check.get("started_at") and utc(check["started_at"]) >= self.since and
            re.fullmatch(r"j_[0-9a-f]{48}", check.get("external_id") or ""))

    def ready(self, head):
        if (self.dir / f"{head}.json").exists() or (self.dir / f"{head}.pending").exists():
            return False
        try:
            checks = self.checks(head)
            if any(c["status"] == "completed" and c["conclusion"] != "success" for c in checks.values()):
                return False
            return any(self.started(checks[s]) for s in self.devices if s in checks)
        except UNAVAILABLE as e:
            print(f"{head[:8]} Mac start unknown: {type(e).__name__}", flush=True)
            return False

    def retire(self, head):
        # Do not start a second shadow on a closed/reopened head, even after cancellation.
        path = self.dir / f"{head}.json"
        if not path.exists() and not path.with_suffix(".pending").exists():
            save(path, {"head": head, "result": "superseded"})

    def record(self, head, item, text):
        path = self.dir / f"{head}.pending"
        if path.with_suffix(".json").exists():
            return
        try:
            image = (Path(item["work"]) / "image").read_text().strip()
            if not re.fullmatch(r"sha256:[0-9a-f]{64}", image):
                raise ValueError("missing image digest")
            save(path, {"head": head, "pr": item["pr"], "image": image, "job": item["job"],
                        "full": bool(item["train"] or item.get("shadow")), "quince": quince_rows(item["rows"], text)})
        except UNAVAILABLE as e:
            print(f"{head[:8]} comparison not recorded: {type(e).__name__}", flush=True)

    def disposition(self, receipt):
        pr = json.loads(self.run("gh", "api", f"repos/{self.repo}/pulls/{receipt['pr']}"))
        if pr["head"]["sha"] != receipt["head"] or pr["base"]["ref"] != "main":
            return "superseded"
        if pr["state"] == "open":
            return "open"
        return "merged" if pr.get("merged_at") else "closed"

    def pair(self, receipt, expected):
        head = receipt["head"]
        checks = self.checks(head)
        if checks.keys() != self.devices.keys() | OTHER_SHARDS or any(
                c["status"] != "completed" or not self.started(c) for c in checks.values()):
            return None
        jobs = {s: c["external_id"] for s, c in checks.items()}
        if len(set(jobs.values())) != len(jobs):
            raise ValueError("duplicate Mac job")
        mac = {}
        for shard, device in self.devices.items():
            rows = mac_rows(mac_results(jobs[shard]), device)
            if mac.keys() & rows.keys():
                raise ValueError("duplicate Mac method and device")
            mac.update(rows)
        if set(mac) != set(expected):
            raise ValueError("Mac roster differs from exact-head manifest")
        compared = []
        for name, device, attempts in receipt["quince"]:
            other = mac.get((name, device))
            if not other:
                raise ValueError("missing Mac counterpart")
            compared.append([name, device, other, attempts])
        if not compared or (receipt["full"] and len(compared) != len(mac)):
            raise ValueError("incomplete comparison")
        differences = sum(a != b for _, _, a, b in compared)
        return {"result": "mismatch" if differences else "match", "differences": differences,
                "mac_jobs": jobs, "mac_total": len(mac), "compared": compared}

    def collect(self, manifest):
        # One pending head per timer tick. Never delay admission or inspect raw app logs.
        path = min(self.dir.glob("*.pending"), key=lambda p: p.stat().st_mtime_ns, default=None)
        if path is None:
            return
        path.touch()
        try:
            receipt = json.loads(path.read_text())
            state = self.disposition(receipt)
            if state == "open":
                return
            if state == "merged":
                result = self.pair(receipt, manifest(receipt["head"]))
                if result is None:
                    return
                receipt.pop("quince")
                receipt.update(result)
            else:
                receipt["result"] = state
            save(path.with_suffix(".json"), receipt)
            path.unlink()
            print(f"{path.stem[:8]} comparison: {receipt['result']}", flush=True)
            if receipt["result"] == "match":
                matches = {r["pr"] for file in self.dir.glob("*.json")
                           if (r := json.loads(file.read_text()))["result"] == "match"
                           and r["image"] == receipt["image"]}
                print(f"{len(matches)} matched batches" + ("; owner decision required" if len(matches) >= 5 else ""), flush=True)
        except UNAVAILABLE as e:
            print(f"{path.stem[:8]} comparison unavailable: {type(e).__name__}", flush=True)
