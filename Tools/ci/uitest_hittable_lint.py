#!/usr/bin/env python3
"""Keeps raw XCUITest `.isHittable` and "hittable" predicates behind HerdrUITests/Support/Waiting.swift.

Asking raw `isHittable` on an element that exists but is off screen, empty, or
clipped can record a test failure ("Activation point invalid and no suggested hit points based on element frame") instead of returning false. An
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
# Read from the raw line, as the name sits in a string; the code line shows it is no comment.
PREDICATE = re.compile(r"\bNSPredicate\s*\(\s*format:")
PREDICATE_HITTABLE = re.compile(r'\bNSPredicate\s*\(\s*format:\s*"[^"]*\b(?:isH|h)ittable\b')


def strip_comments_and_strings(text: str) -> list[str]:
    """Return lines with Swift comments (// and nested /* ... */) and string literals blanked."""
    out: list[str] = []
    buf: list[str] = []
    i = 0
    n = len(text)
    block_depth = 0
    in_string = False

    while i < n:
        ch = text[i]
        nxt = text[i + 1] if i + 1 < n else ""

        if ch == "\n":
            out.append("".join(buf))
            buf.clear()
            in_string = False
            i += 1
            continue

        if block_depth > 0:
            if ch == "/" and nxt == "*":
                block_depth += 1
                i += 2
            elif ch == "*" and nxt == "/":
                block_depth -= 1
                i += 2
            else:
                i += 1
            continue

        if in_string:
            if ch == "\\" and i + 1 < n:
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
                i += 1
            continue

        if ch == "/" and nxt == "*":
            block_depth = 1
            i += 2
            continue

        if ch == '"':
            in_string = True
            buf.append('"')
            i += 1
            continue

        buf.append(ch)
        i += 1

    out.append("".join(buf))
    return out


def scan(path: Path, text: str) -> list[tuple[int, str]]:
    """Return [(1-based line, 'path: stripped line')] for raw `.isHittable` and "hittable"
    predicates outside Waiting.swift."""
    rel = path.as_posix()
    if rel.endswith(HELPER_FILE):
        return []
    raw_lines = text.splitlines()
    code_lines = strip_comments_and_strings(text)
    hits: list[tuple[int, str]] = []
    for i, code in enumerate(code_lines):
        raw = raw_lines[i] if i < len(raw_lines) else ""
        if RAW_HITTABLE.search(code) or (PREDICATE.search(code) and PREDICATE_HITTABLE.search(raw)):
            hits.append((i + 1, f"{rel}: {raw.strip()}"))
    return hits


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
