#!/usr/bin/env python3
"""Picks the UI test classes to run for a change, from what changed together before.

    python3 Tools/ci/changed_tests.py --base origin/main --head HEAD

It answers "everything" unless every changed file is understood:

- an edited HerdrUITests/<Class>.swift picks that class;
- an app or package Swift file (SOURCE_DIRS) picks each class changed in at least MIN_SHARED of
  that file's past commits on main and in at least MIN_SHARE of them. A file with fewer than
  MIN_SHARED past commits says nothing yet, so it can affect all. So can one whose history
  singles out no class, unless another changed file picks some;
- a file that cannot affect the UI tests picks nothing;
- anything else (test support, project settings, vendored code, resources, fonts) picks all.

One limit: TerminalResizeTests.swift also holds the base class of the other terminal tests, and
an edit there picks only TerminalResizeTests.

This is the quick answer for a push. It does miss failures, so the full suite still has to
pass before a merge. The smoke tests are not listed here: they run on every push anyway.

It prints one JSON object, which ci.yml uploads for the macserve submitter to read:

    head_sha   the commit it answers for
    result     "list": run `classes`; "none": no class is affected; "everything": the change
               can affect any class, so only the full suite answers it
    classes    HerdrUITests classes to run, the ones closest to the change first
    left_out   affected classes over the limit (MAX_CLASSES, MAX_MINUTES)
    reason     why the result is "everything", else null

Only classes that run on iPhone are picked: an iPad-only class would skip its tests there and
look passed.
"""
import argparse
import json
import re
import subprocess
import sys
from collections import Counter, defaultdict

from ci_scope import is_no_ui_path

MAX_CLASSES = 6
MAX_MINUTES = 10
# Median minutes on the Mac's iPhone simulator, December 2026; the rest take DEFAULT_MINUTES or less.
MINUTES = {
    "GramTests": 10.7, "TerminalControlTests": 5.5, "ChatViewTests": 5.1,
    "ChatUXSmokeTests": 4.6, "TopicsTests": 3.5, "SettingsTests": 3.0, "TopicSuggestionsTests": 2.9,
    "TerminalResizeTests": 2.4, "ScrollTests": 2.4,
}
DEFAULT_MINUTES = 2.0
MIN_SHARE = 0.3
MIN_SHARED = 2
IPHONE_SHARDS = ("iphone-terminal", "iphone-app", "iphone-3")
UI_SELECTOR = re.compile(r"(Herdr(?:UI|InApp|Font)Tests/\w+)(?:/(\w+)(?:\(\))?)?")
SINCE = "2026-08-01"
TEST_FILE = re.compile(r"^HerdrUITests/(\w+Tests)\.swift$")
# A class split off another: the other's past commits count for it too, as its own say nothing yet.
# TopicsWideTests can go once it is in 30% (MIN_SHARE) of App/TopicsView.swift's commits by itself.
SPLIT_FROM = {"TopicsWideTests": "TopicsTests"}
SOURCE_DIRS = ("App/", "AskPush/", "HerdrNotificationService/", "HerdrShareExtension/", "HerdrWidgets/",
               "Shared/", "Sources/")
# Linux unit tests (but not the mock answers project.yml compiles into the app), the other test
# bundles, design notes, and the reference shots no pull request runs.
NOT_UI = re.compile(r"^(Tests/(?!HerdrKitTests/MockWireFixtures\.swift$)|HerdrFontTests/|HerdrInAppTests/|design/|goals/|HerdrUITests/Desktop\w*Reference\w*\.swift$)")


def learnable(path):
    return path.endswith(".swift") and path.startswith(SOURCE_DIRS)


def pick(files, commits, classes):
    """(affected classes, closest to the change first; why it can be any class, or None).
    `commits` is one list of changed paths per past commit; `classes` is every class that
    can be picked."""
    seen, together = Counter(), defaultdict(Counter)
    for paths in commits:
        tests = {m[1] for m in map(TEST_FILE.match, paths) if m}
        tests |= {new for new, old in SPLIT_FROM.items() if old in tests}
        for path in filter(learnable, paths):
            seen[path] += 1
            together[path].update(tests)
    closeness = {}
    unclear = None
    for path in files:
        if test := TEST_FILE.match(path):
            closeness[test[1]] = 2  # edited itself: before any class picked by history
        elif is_no_ui_path(path) or NOT_UI.match(path):
            continue
        elif not learnable(path):
            return [], f"{path} can affect every test"
        elif seen[path] < MIN_SHARED:
            return [], f"{path} has too little history"
        else:
            close = {name: n / seen[path] for name, n in together[path].items()
                     if name in classes and n >= MIN_SHARED and n >= MIN_SHARE * seen[path]}
            if not close:
                unclear = unclear or f"{path} changed with no class often enough"
            for name, share in close.items():
                closeness[name] = max(closeness.get(name, 0), share)
    ranked = sorted(closeness.keys() & set(classes), key=lambda name: (-closeness[name], name))
    return ranked, None if ranked else unclear


def limit(ranked):
    """(classes to run, classes left out). The closest class always runs, even alone over
    MAX_MINUTES; the others join in order while they fit."""
    run, left_out, minutes = [], [], 0
    for name in ranked:
        cost = MINUTES.get(name, DEFAULT_MINUTES)
        if run and (len(run) == MAX_CLASSES or minutes + cost > MAX_MINUTES):
            left_out.append(name)
        else:
            run.append(name)
            minutes += cost
    return run, left_out


def git(*args):
    return subprocess.run(["git", "-c", "core.quotePath=false", *args], capture_output=True, text=True,
                          check=True).stdout


# The paired Swift tests end with a brace at the indentation of the declaration.
# Compare just that method: several unrelated copies can share a file.
_METHOD = re.compile(r"^([ \t]*)(?:@\w+ +)*func +(test\w+)\s*\([^\n]*\n.*?^\1\}[ \t]*$", re.M | re.S)
_PAIR = re.compile(r"In-process version of `(HerdrUITests/\w+)/(test\w+)`[^\n]*\n"
                   r"(?:[ \t]*(?:///|@)[^\n]*\n)*[ \t]*(?:@\w+ +)*func +(test\w+)\s*\(")


def _methods(source):
    return {match[2]: match[0] for match in _METHOD.finditer(source)}


def _warn_stale_copies(fork, head, files):
    if not any(map(TEST_FILE.match, files)):
        return
    modified = set(git("diff", "--no-renames", "--diff-filter=M", "--name-only",
                       fork, head, "--", "HerdrUITests", "HerdrInAppTests").splitlines())
    originals = {}
    for path in git("ls-tree", "-r", "--name-only", head, "HerdrInAppTests/").splitlines():
        if not re.fullmatch(r"HerdrInAppTests/[\w/]+\.swift", path) or (path in files and path not in modified):
            continue
        source = git("show", f"{head}:{path}")
        copies = _methods(source)
        before = _methods(git("show", f"{fork}:{path}")) if path in modified else copies
        for target, method, copy in _PAIR.findall(source):
            original = target + ".swift"
            if original not in modified or copy not in copies or before.get(copy) != copies[copy]:
                continue
            if original not in originals:
                originals[original] = [_methods(git("show", f"{rev}:{original}")) for rev in (fork, head)]
            old, new = originals[original]
            if method in old and method in new and old[method] != new[method]:
                print(f"::warning file={original}::{method} changed but its in-app copy did not. "
                      f"Check {copy} in {path}.", file=sys.stderr)


def select(base, head):
    """pick() for base...head, learning only from commits already in the merge base."""
    fork = git("merge-base", base, head).strip()
    files = git("diff", "--no-renames", "--name-only", fork, head).splitlines()
    _warn_stale_copies(fork, head, files)
    log = git("log", "--first-parent", "--no-renames", "-m", "--name-only", "--format=%x00", f"--since={SINCE}", fork)
    commits = [entry.split("\n") for entry in log.split("\0")[1:]]
    shards = json.loads(git("show", f"{head}:.macserve.json"))["ui_test"]["shards"]
    classes = {s.removeprefix("HerdrUITests/") for name in IPHONE_SHARDS for s in shards[name]}
    return pick(files, commits, classes)


def answer(base, head):
    ranked, reason = select(base, head)
    run, left_out = limit(ranked)
    return {"head_sha": git("rev-parse", head).strip(),
            "result": "everything" if reason else "list" if run else "none",
            "classes": run, "left_out": left_out, "reason": reason}


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--base", default="origin/main")
    p.add_argument("--head", default="HEAD")
    a = p.parse_args()
    print(json.dumps(answer(a.base, a.head), indent=1))


if __name__ == "__main__":
    main()
