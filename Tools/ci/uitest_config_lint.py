#!/usr/bin/env python3
"""Keeps the app's UI-test launch configuration behind App/UITestConfig.swift.

A reused app gets each test's configuration through UITestConfig (the key-agnostic reset), so:
  1. no file in App/ but UITestConfig.swift reads the process environment or arguments;
  2. UITestConfig.swift and every line that uses UITestConfig sit inside `#if DEBUG`
     (a release build has no UI-test configuration and must behave exactly as before);
  3. no configuration read is captured once per process - anywhere inside a `static let/var`
     initializer, a file-scope `let/var` or a `lazy var`, or in a stored property or `init` of
     a type in a file with a `static let shared` - outside the list in
     Tools/ci/uitest-config-cached.txt. The read's enclosing `{` scopes decide: the first
     function, accessor, computed property or type body met walking out means it is read each
     time. Such a value would keep the first test's configuration after a reconfigure. The
     list holds today's sites and may only shrink. A value that must be made once per
     configuration goes through `UITestConfig.cached`, which a reset clears.

     Line-based, not a Swift parser, and it sees only the text `UITestConfig.`: it misses a
     once-per-process value that reads the configuration through something else (a `static
     let` of a computed property that reads it, an object a `static let` in another file
     makes, a singleton not called `shared`, a read in a function that runs once per
     process such as `application(_:didFinishLaunchingWithOptions:)`). Those are caught by
     the comparison runs (each switched class run reused, fresh and in reverse order) and
     by the classes that stay fresh.

Run by test_uitest_config.py (Tools/ci/check.sh). `python3 uitest_config_lint.py --list-cached`
prints the cached sites in the allowlist's format.
"""
from __future__ import annotations

import re
import sys
from pathlib import Path

REPO = Path(__file__).resolve().parents[2]
CONFIG_FILE = "App/UITestConfig.swift"
ALLOWLIST = REPO / "Tools/ci/uitest-config-cached.txt"

PROCESS_READ = re.compile(r"\bProcessInfo\s*\.\s*processInfo\s*\.\s*(environment|arguments)\b|\bgetenv\s*\(|\bCommandLine\s*\.\s*arguments\b")
CONFIG_READ = re.compile(r"\bUITestConfig\s*\.")
MODIFIERS = (r"\s*(?:@\w+(?:\([^)]*\))?\s+)*"
             r"(?:(?:private|fileprivate|public|internal|nonisolated|final|override|indirect)(?:\(set\))?\s+)*")
DECL = re.compile(MODIFIERS + r"(?P<static>static\s+|class\s+)?(?P<lazy>lazy\s+)?"
                  r"(?P<kind>let|var|func|init|deinit|case|subscript|get|set|willSet|didSet)\b")
TYPE_DECL = re.compile(MODIFIERS + r"(?:struct|class|enum|extension|actor|protocol)\s+\w")
# A stored `shared` (`static let shared = ...`, `static var shared: T = ...`); a computed one
# (`static var shared: T { UITestConfig.cached { T() } }`) makes a new one per configuration.
SINGLETON = re.compile(r"\bstatic\s+(?:let\s+shared\b|var\s+shared\s*(?::[^={]*)?=)")
STRING = re.compile(r'"(?:\\.|[^"\\])*"')
# What a cached read reads: one key (`UITestConfig.environment["HERDR_X"]`), or, for the
# whole environment (`let env = UITestConfig.environment`, a computed subscript), every
# `HERDR_*` key its file names.
KEYED_READ = re.compile(r'UITestConfig\s*\.\s*environment\s*\[\s*"(HERDR_\w+)"\s*\]')
ENV_READ = re.compile(r"UITestConfig\s*\.\s*environment\b")
KEY = re.compile(r'"(HERDR_\w+)"')
# The test side's copy of those keys: a reuse across configurations keeps every one equal.
LAUNCH_ONLY_FILE = "App/UITestNotifications.swift"
LAUNCH_ONLY = re.compile(r"static\s+let\s+launchOnlyKeys\s*:\s*Set<String>\s*=\s*\[(?P<body>[^\]]*)\]")
# Keys read once per process where this lint cannot see it (its docstring's limits), by hand.
READ_AT_LAUNCH = {
    "HERDR_MOCK_PUSH_TAP": "App/AppDelegate.swift: application(_:didFinishLaunchingWithOptions:)",
    "HERDR_MOCK_PUSH_AUTH": "App/GuestPush.swift: GuestPushCenter.shared keeps the mock system it was made with",
}


def debug_only(condition: str) -> bool:
    """`DEBUG`, or a conjunction with DEBUG as one term (`DEBUG && canImport(UIKit)`)."""
    if "||" in condition:
        return False
    return any(term.strip().strip("()") == "DEBUG" for term in condition.split("&&"))


def debug_mask(lines: list[str]) -> list[bool]:
    """Per line: inside an `#if` branch that only DEBUG builds compile (`#else` flips it off)."""
    stack: list[bool] = []
    mask = []
    for line in lines:
        s = line.strip()
        if s.startswith("#if"):
            stack.append(debug_only(s[3:]))
        elif s.startswith("#elseif") or s.startswith("#else"):
            if stack:
                stack[-1] = False
        elif s.startswith("#endif"):
            if stack:
                stack.pop()
        mask.append(any(stack))
    return mask


class Braces:
    """The `{` scopes of one file: for any position, which scopes enclose it (innermost last),
    and for each scope the text that opens it (what precedes its `{` on that line, back to the
    previous brace). Comments and string literals are blanked first."""

    def __init__(self, lines: list[str]):
        self.code = [STRING.sub(lambda m: '"' + " " * (len(m.group()) - 2) + '"', l.split("//", 1)[0])
                     for l in lines]
        self.openers: list[tuple[int, str]] = []  # (line, opening text)
        self.at_start: list[tuple[int, ...]] = []
        stack: list[int] = []
        for i, code in enumerate(self.code):
            self.at_start.append(tuple(stack))
            last = 0
            for col, ch in enumerate(code):
                if ch == "{":
                    self.openers.append((i, code[last:col]))
                    stack.append(len(self.openers) - 1)
                    last = col + 1
                elif ch == "}":
                    if stack:
                        stack.pop()
                    last = col + 1

    def at(self, i: int, col: int) -> tuple[tuple[int, ...], str]:
        """(enclosing scopes, the text from the innermost brace on this line - or the line's
        start - up to col) at line i, column col."""
        stack = list(self.at_start[i])
        code = self.code[i]
        n = sum(1 for o in self.openers if o[0] < i)
        last = 0
        for c, ch in enumerate(code[:col]):
            if ch == "{":
                stack.append(n)
                n += 1
                last = c + 1
            elif ch == "}":
                if stack:
                    stack.pop()
                last = c + 1
        return tuple(stack), code[last:col]


def classify(text: str, enclosing: tuple[int, ...], braces: Braces, singleton: bool) -> str | None:
    """What one declaration (or statement) means for a read inside it: a cached kind, "each"
    (evaluated every time: a function, accessor or computed property), "type" (a type's
    body), or None (not a declaration: control flow, a closure; look further out)."""
    if TYPE_DECL.match(text):
        return "type"
    m = DECL.match(text)
    if not m:
        return None
    kind = m.group("kind")
    if kind == "case":
        return None  # a switch case: what encloses it decides
    if kind == "init" and enclosing and singleton and TYPE_DECL.match(braces.openers[enclosing[-1]][1]):
        return "singleton init"
    if kind not in ("let", "var"):
        return "each"
    if "=" not in text:
        # A computed property (`var x: T {` with no `=`), or a local `let x: T` assigned later.
        return "each" if kind == "var" else None
    if m.group("static"):
        return "static"
    if m.group("lazy"):
        return "lazy"
    if not enclosing:
        return "global"
    owner = braces.openers[enclosing[-1]][1]
    if TYPE_DECL.match(owner):
        return "singleton property" if singleton else "each"
    return None  # a local: what encloses it decides


def cached_site(lines: list[str], braces: Braces, i: int, col: int, singleton: bool) -> tuple[str, int] | None:
    """(kind, line of the declaration) when the read at line i, column col is evaluated once
    per process or per singleton, else None. Walks out from the statement holding the read
    through the scopes enclosing it, to the first declaration that decides."""
    enclosing, before = braces.at(i, col)
    # The statement holding the read: on this line after the innermost brace, else the
    # nearest line above in the same scope that starts a declaration.
    head, text = i, before
    if not (DECL.match(before) or TYPE_DECL.match(before)):
        opener_line = braces.openers[enclosing[-1]][0] if enclosing else -1
        for j in range(i - 1, opener_line, -1):
            if braces.at_start[j] == enclosing and DECL.match(braces.code[j]):
                head, text = j, braces.code[j]
                break
    steps = [(head, text, enclosing)] + [
        (braces.openers[s][0], braces.openers[s][1], enclosing[:k]) for k, s in reversed(list(enumerate(enclosing)))]
    for line, text, outside in steps:
        kind = classify(text, outside, braces, singleton)
        if kind in ("each", "type"):
            return None
        if kind:
            return kind, line
    return None


def cached_keys(text: str) -> set[str]:
    """The `HERDR_*` keys one Swift file under App/ reads once per process (rule 3's sites)."""
    lines = text.splitlines()
    braces = Braces(lines)
    singleton = bool(SINGLETON.search(text))
    keys: set[str] = set()
    for i, line in enumerate(lines):
        for read in CONFIG_READ.finditer(braces.code[i]):
            if not cached_site(lines, braces, i, read.start(), singleton):
                continue
            keyed = KEYED_READ.match(line, read.start())
            if keyed:
                keys.add(keyed.group(1))
            elif ENV_READ.match(line, read.start()):
                keys |= set(KEY.findall(text))
    return keys


def launch_only_keys(root: Path = REPO) -> set[str]:
    """The keys `UITestNotification.launchOnlyKeys` lists."""
    match = LAUNCH_ONLY.search((root / LAUNCH_ONLY_FILE).read_text())
    return set(KEY.findall(match.group("body"))) if match else set()


def scan(path: Path, text: str) -> tuple[list[str], list[tuple[str, str]]]:
    """(errors, cached sites as (kind, 'path: declaration')) for one Swift file under App/."""
    rel = path.as_posix()
    lines = text.splitlines()
    mask = debug_mask(lines)
    braces = Braces(lines)
    singleton = bool(SINGLETON.search(text))
    errors: list[str] = []
    cached: list[tuple[str, str]] = []
    is_config = rel.endswith(CONFIG_FILE)
    for i, line in enumerate(lines):
        code = line.split("//", 1)[0]
        if is_config:
            if code.strip() and not mask[i] and not code.strip().startswith("#"):
                errors.append(f"{rel}:{i + 1}: UITestConfig.swift must be wholly inside #if DEBUG")
            continue
        if PROCESS_READ.search(code):
            errors.append(f"{rel}:{i + 1}: read the launch configuration through UITestConfig, not the process")
        reads = list(CONFIG_READ.finditer(braces.code[i]))
        if reads and not mask[i]:
            errors.append(f"{rel}:{i + 1}: UITestConfig is DEBUG-only; wrap this read in #if DEBUG")
        for read in reads:
            site = cached_site(lines, braces, i, read.start(), singleton)
            if site:
                entry = (site[0], f"{rel}: {lines[site[1]].strip()}")
                if entry not in cached:
                    cached.append(entry)
    return errors, cached


def lint(root: Path = REPO) -> tuple[list[str], list[str]]:
    """(errors, cached sites) for root/App, cached sites deduplicated in allowlist format."""
    errors: list[str] = []
    sites: list[str] = []
    keys: set[str] = set()
    for path in sorted((root / "App").rglob("*.swift")):
        text = path.read_text()
        e, c = scan(path.relative_to(root), text)
        errors += e
        for _, site in c:
            if site not in sites:
                sites.append(site)
        keys |= cached_keys(text)
    keys |= set(READ_AT_LAUNCH)
    listed = launch_only_keys(root)
    for key in sorted(keys - listed):
        errors.append(f"{LAUNCH_ONLY_FILE}: launchOnlyKeys misses {key}, read once per process")
    for key in sorted(listed - keys):
        errors.append(f"{LAUNCH_ONLY_FILE}: launchOnlyKeys lists {key}, which nothing reads once per process")
    return errors, sites


def allowlist() -> list[str]:
    return [l for l in ALLOWLIST.read_text().splitlines() if l.strip() and not l.startswith("#")]


if __name__ == "__main__":
    errs, sites = lint()
    if "--list-cached" in sys.argv:
        print("\n".join(sites))
        sys.exit(0)
    allowed = set(allowlist())
    errs += [f"{s}: a configuration read cached once per process; use a read each time"
             for s in sites if s not in allowed]
    print("\n".join(errs) or "OK")
    sys.exit(1 if errs else 0)
