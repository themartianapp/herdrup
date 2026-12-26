#!/usr/bin/env python3
"""Keeps raw XCUITest `.isHittable` and "hittable" predicates behind HerdrUITests/Support/Waiting.swift.

Asking raw `isHittable` on an element that exists but is off screen, empty, or
clipped can record a test failure ("Activation point invalid and no suggested
hit points based on element frame") instead of returning false. An
`NSPredicate(format: "hittable == true")` asks the same thing, so a string with
such a condition counts too, whatever it is used for. UI tests must
use `isHittableOnScreen`, `waitForHittable(timeout:)`, or
`waitForNotHittable(timeout:)` from HerdrUITests/Support/Waiting.swift, outside
the explicitly justified sites in Tools/ci/uitest-hittable-allowlist.txt.

Run by test_uitest_hittable.py (Tools/ci/check.sh).
`python3 uitest_hittable_lint.py --list` prints raw sites in allowlist format.
"""
from __future__ import annotations

import re
import sys
from pathlib import Path

REPO = Path(__file__).resolve().parents[2]
HELPER_FILE = "HerdrUITests/Support/Waiting.swift"
ALLOWLIST = REPO / "Tools/ci/uitest-hittable-allowlist.txt"

RAW_HITTABLE = re.compile(r"\.\s*isHittable\b")
COMMENT_OR_STRING = re.compile(
    r'//[^\n]*|(?P<block>/\*)'
    r'|(?P<hashes>#*)"""(?P<long>.*?)"""(?P=hashes)'
    r'|(?P<marks>#+)"(?P<raw>[^\n]*?)"(?P=marks)'
    r'|"(?P<plain>(?:\\[^\n]|[^"\\\n])*)"', re.S)
BLOCK_EDGE = re.compile(r"/\*|\*/")
# "hittable" as a predicate reads it: the whole string (a key for %K, or a piece put together with
# +), or next to an operator. However the predicate itself is spelled, its text is in a string.
OPERATOR = r"(?:[=!<>]=?|<>|\b(?:IN|BETWEEN)\b)"
HITTABLE_CONDITION = re.compile(
    rf"\A\s*(?:isH|h)ittable\s*\Z|\b(?:isH|h)ittable\s*{OPERATOR}"
    rf"|(?:{OPERATOR}|&&|\|\||\(|\b(?:AND|OR|NOT)\b)\s*(?:isH|h)ittable\b")
QUOTED_VALUE = re.compile(r"'[^']*'")


def split_strings(text: str) -> tuple[str, list[tuple[int, str]]]:
    """(the Swift text with comments and strings turned into spaces, so what is left keeps its
    place; each string's start and contents)."""
    code: list[str] = []
    strings: list[tuple[int, str]] = []
    done = 0
    while token := COMMENT_OR_STRING.search(text, done):
        start, end = token.span()
        if token["block"]:
            depth = 1
            while depth and (edge := BLOCK_EDGE.search(text, end)):
                depth += 1 if edge[0] == "/*" else -1
                end = edge.end()
            if depth:
                end = len(text)
        elif (contents := next((token[k] for k in ("long", "raw", "plain") if token[k] is not None), None)) is not None:
            strings.append((start, contents))
        code += text[done:start], re.sub(r"[^\n]", " ", text[start:end])
        done = end
    return "".join(code) + text[done:], strings


def scan(path: Path, text: str) -> list[tuple[int, str]]:
    """Return [(1-based line, 'path: stripped line')] for raw `.isHittable` and strings with a
    "hittable" condition outside Waiting.swift."""
    rel = path.as_posix()
    if rel.endswith(HELPER_FILE):
        return []
    code, strings = split_strings(text)
    starts = [m.start() for m in RAW_HITTABLE.finditer(code)]
    starts += [start for start, contents in strings if HITTABLE_CONDITION.search(QUOTED_VALUE.sub("''", contents))]
    raw_lines = text.split("\n")
    lines = sorted({text.count("\n", 0, start) + 1 for start in starts})
    return [(line, f"{rel}: {raw_lines[line - 1].strip()}") for line in lines]


def lint(root: Path = REPO) -> list[tuple[int, str]]:
    """Return all raw `.isHittable` sites under root/HerdrUITests outside Waiting.swift."""
    hits: list[tuple[int, str]] = []
    for path in sorted((root / "HerdrUITests").rglob("*.swift")):
        hits += scan(path.relative_to(root), path.read_text())
    return hits


def allowlist() -> list[str]:
    if not ALLOWLIST.exists():
        return []
    return [l for l in ALLOWLIST.read_text().splitlines() if l.strip() and not l.startswith("#")]


if __name__ == "__main__":
    hits = lint()
    if "--list" in sys.argv:
        print("\n".join(site for _, site in hits))
        sys.exit(0)
    allowed = set(allowlist())
    errs = [f"{site} (line {line}): raw `.isHittable` can raise on off-screen or clipped elements; "
            f"use `isHittableOnScreen`, `waitForHittable(timeout:)`, or `waitForNotHittable(timeout:)`"
            for line, site in hits if site not in allowed]
    print("\n".join(errs) or "OK")
    sys.exit(1 if errs else 0)
