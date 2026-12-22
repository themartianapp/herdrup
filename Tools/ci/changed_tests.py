#!/usr/bin/env python3
"""Picks the UI test classes to run for a change, from what changed together before.

    python3 Tools/ci/changed_tests.py --base origin/main --head HEAD

It answers "every class" unless every changed file is understood:

- an edited HerdrUITests/<Class>.swift picks that class;
- an app or package Swift file picks each class changed in at least MIN_SHARED of that file's
  past commits on main and in at least MIN_SHARE of them. A file with no history picks all;
- a file that cannot affect the UI tests picks nothing;
- anything else (test support, project settings, vendored code, resources, fonts) picks all.

This is the quick answer for a push. It does miss failures, so the full suite still has to
pass before a merge. The smoke tests are not listed here: they run on every push anyway.
"""
import argparse
import json
import re
import subprocess
from collections import Counter, defaultdict

from ci_scope import is_no_ui_path

MIN_SHARE = 0.3
MIN_SHARED = 2
SINCE = "2026-08-01"
TEST_FILE = re.compile(r"^HerdrUITests/(\w+Tests)\.swift$")
# Linux unit tests, design notes, and the reference shots no pull request runs.
NOT_UI = re.compile(r"^(Tests/|design/|goals/|HerdrUITests/Desktop\w*Reference\w*\.swift$)")


def learnable(path):
    return path.endswith(".swift") and not path.startswith(("HerdrUITests/", "Tests/", "Vendor/"))


def pick(files, commits, classes):
    """(picked classes, why everything was picked or None). `commits` is one list of changed
    paths per past commit; `classes` is every UI test class at the head."""
    classes = set(classes)
    seen, together = Counter(), defaultdict(Counter)
    for paths in commits:
        tests = {m[1] for m in map(TEST_FILE.match, paths) if m}
        for path in filter(learnable, paths):
            seen[path] += 1
            together[path].update(tests)
    picked = set()
    for path in files:
        if test := TEST_FILE.match(path):
            picked.add(test[1])
        elif is_no_ui_path(path) or NOT_UI.match(path):
            continue
        elif not learnable(path):
            return classes, f"{path} can affect every test"
        elif not seen[path]:
            return classes, f"{path} has no history"
        else:
            picked |= {c for c, n in together[path].items() if n >= MIN_SHARED and n >= MIN_SHARE * seen[path]}
    return picked & classes, None


def git(*args):
    return subprocess.run(["git", "-c", "core.quotePath=false", *args], capture_output=True, text=True,
                          check=True).stdout


def select(base, head):
    """pick() for base...head, learning only from commits already in the merge base."""
    fork = git("merge-base", base, head).strip()
    files = git("diff", "--no-renames", "--name-only", fork, head).splitlines()
    log = git("log", "--first-parent", "--no-renames", "-m", "--name-only", "--format=%x00", f"--since={SINCE}", fork)
    commits = [entry.split("\n") for entry in log.split("\0")[1:]]
    tree = git("ls-tree", "--name-only", head, "HerdrUITests/").splitlines()
    return pick(files, commits, {m[1] for m in map(TEST_FILE.match, tree) if m})


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--base", default="origin/main")
    p.add_argument("--head", default="HEAD")
    a = p.parse_args()
    classes, everything = select(a.base, a.head)
    print(json.dumps({"everything": everything, "classes": sorted(classes)}, indent=1))


if __name__ == "__main__":
    main()
