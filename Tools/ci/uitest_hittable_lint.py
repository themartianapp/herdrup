#!/usr/bin/env python3
"""Keeps raw XCUITest `.isHittable` and "hittable" predicates behind HerdrUITests/Support/Waiting.swift.

Asking raw `isHittable` on an element that exists but is off screen, empty, or
clipped can record a test failure ("Activation point invalid and no suggested
hit points based on element frame") instead of returning false. An
`NSPredicate(format: "hittable == true")` asks the same thing. UI tests must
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
# Up to the format's opening quote, matched in the blanked code; the format is then read from
# the raw text at the same place.
PREDICATE = re.compile(r'\bNSPredicate\s*(?:\.\s*init\s*)?\(\s*format:\s*#*"')
HITTABLE = re.compile(r"\b(?:isH|h)ittable\b")
HITTABLE_KEY = re.compile(r'"(?:isH|h)ittable"')
QUOTED_VALUE = re.compile(r"'[^']*'")


def blank_comments_and_strings(text: str) -> str:
    """The text with Swift comments (// and nested /* ... */) and string contents turned into
    spaces, so every character that is left keeps its place."""
    buf: list[str] = []
    i = 0
    n = len(text)
    block_depth = 0
    in_string = False

    while i < n:
        ch = text[i]
        nxt = text[i + 1] if i + 1 < n else ""

        if ch == "\n":
            buf.append(ch)
            in_string = False
            i += 1
            continue

        if block_depth > 0:
            if ch == "/" and nxt == "*":
                block_depth += 1
                buf.append("  ")
                i += 2
            elif ch == "*" and nxt == "/":
                block_depth -= 1
                buf.append("  ")
                i += 2
            else:
                buf.append(" ")
                i += 1
            continue

        if in_string:
            if ch == "\\" and nxt not in ("", "\n"):
                buf.append("  ")
                i += 2
            elif ch == '"':
                in_string = False
                buf.append('"')
                i += 1
            else:
                buf.append(" ")
                i += 1
            continue

        if ch == "/" and nxt == "/":
            while i < n and text[i] != "\n":
                buf.append(" ")
                i += 1
            continue

        if ch == "/" and nxt == "*":
            block_depth = 1
            buf.append("  ")
            i += 2
            continue

        if ch == '"':
            in_string = True
            buf.append('"')
            i += 1
            continue

        buf.append(ch)
        i += 1

    return "".join(buf)


def asks_hittable(text: str, code: str, start: int) -> bool:
    """Whether the predicate whose format opens just before `start` reads "hittable": in the
    format, outside 'quoted values', or as the key given for a %K."""
    end = code.find('"', start)
    if end < 0:
        return False
    text_format = QUOTED_VALUE.sub("", text[start:end])
    if HITTABLE.search(text_format):
        return True
    if "%K" not in text_format:
        return False
    depth, close = 1, end
    while close < len(code) and depth:
        depth += {"(": 1, ")": -1}.get(code[close], 0)
        close += 1
    return any(code[end + m.start()] == '"' for m in HITTABLE_KEY.finditer(text[end:close]))


def scan(path: Path, text: str) -> list[tuple[int, str]]:
    """Return [(1-based line, 'path: stripped line')] for raw `.isHittable` and "hittable"
    predicates outside Waiting.swift."""
    rel = path.as_posix()
    if rel.endswith(HELPER_FILE):
        return []
    code = blank_comments_and_strings(text)
    starts = [m.start() for m in RAW_HITTABLE.finditer(code)]
    starts += [m.start() for m in PREDICATE.finditer(code) if asks_hittable(text, code, m.end())]
    raw_lines = text.split("\n")
    lines = sorted({code.count("\n", 0, start) + 1 for start in starts})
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
