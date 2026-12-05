#!/usr/bin/env python3
"""ui-color-lint: fail on coloured side stripes in web UI source (machine AGENTS.md "UI: no decorative colour on
cards", owner 2026-10-15; jarvis 613926 #9). Grew from jerryfane/inenglish-statuto site/build.py check_ui().

Usage: ui-color-lint [--neutral NAME]... [--exclude GLOB]... PATH...
PATH is a file or a directory. A directory is searched for web source files, skipping node_modules, .git, build
output and test files/fixtures (an explicitly named file is always checked). Exit 1 with one line per stripe
(file:line: what), 0 when none, 2 when a path could not be read (never a clean result for an unchecked input).

What counts as a stripe, judged on parsed values so that anything the linter cannot classify passes (a build check
must not fail on valid code):
- a left border (border-left, border-inline-start, their -color forms; JS borderLeft, boxShadow, ...) whose width is
  not zero, whose shorthand names a visible style (an omitted style is none), and whose colour is clearly chromatic and
  not fully transparent; a later declaration of the same block that sets the left edge again (border,
  border-left-width, ...) leaves the cascade undecided, so the block is not judged;
- an unblurred inset box-shadow (blur up to 2px) whose horizontal offset is a literal length over 1px and whose
  colour is clearly chromatic (a 1px border whose colour is under 30% opaque is a hairline, not a stripe);
- in a Tailwind class attribute, a nonzero left-border width (border-l, border-l-4, border-s-2, border-l-[3px],
  border-l-4!) with chromatic border colours (border-sky-500, border-l-rose-400/50, border-l-[#e11d48], border-accent),
  per variant: a variant sees the base classes unless it targets other elements ([&>a]:, *:), its own settings win, a
  left-edge colour wins over an all-sides one, and a reset (border-none, border-l-0), an unknown or a neutral colour
  means no stripe; or shadow-[inset_4px_0_0_...] / inset-shadow-[4px_0_0_...] with a chromatic colour.
Chromatic: a hex/rgb() colour whose channels differ by more than 32, hsl() with saturation over 10%, oklch()/lch()
with chroma over 0.03/5, a CSS colour name that is not a grey, a Tailwind hue (red ... rose), or a var(--name) whose
name has an accent, brand, status or hue word (accent, brand, primary, success, warning, danger, info, red, ...).
Greys, black, white, pale named colours (aliceblue, ...), transparent and currentColor are neutral; other variables,
color-mix() and the like are not judged. --neutral NAME makes a variable neutral even if its name has such a word
(--neutral accent-muted or --neutral=--accent-muted; names keep their case).
Comments are ignored. A line with `ui-color-lint-disable-line`, or after one with `ui-color-lint-disable-next-line`,
is skipped (for chart and diagram hairlines, which the rule allows).
"""
import argparse
import bisect
import fnmatch
import os
import re
import sys

EXTS = (".css", ".scss", ".sass", ".less", ".html", ".htm", ".svelte", ".vue", ".astro",
        ".js", ".jsx", ".ts", ".tsx", ".mjs", ".py")
SKIP_DIRS = {"node_modules", ".git", ".venv", "venv", "__pycache__", "dist", "build", ".next", ".nuxt", ".svelte-kit",
             "coverage", "vendor", "tests", "test", "__tests__", "fixtures", "__fixtures__"}
TEST_NAME = re.compile(r"(\.test\.|\.spec\.|^test_|_test\.|\.stories\.)")

DECL = re.compile(r"(?<![\w-])(border-left(?:-color)?|border-inline-start(?:-color)?|box-shadow)\s*:\s*([^;}\"'`<>]+)",
                  re.I)
JS_DECL = re.compile(r"""(?<![\w$])(['"]?)(borderLeft(?:Color)?|borderInlineStart(?:Color)?|boxShadow)\1\s*:\s*(['"`])([^'"`\n]*)\3""")
CLASS_ATTR = re.compile(r"""(?<![\w:.-])(?:class|className)\s*=\s*(?:\{\s*)?(?:"([^"]*)"|'([^']*)'|`([^`]*)`)""")
# a later declaration in the same block that sets the left edge again: the cascade decides, so nothing is judged
LATER_EDGE = re.compile(r"(?<![\w-])border(?:-left|-inline-start|-inline|-width|-style|-color)?(?:-width|-style|-color)?\s*:",
                        re.I)
STYLE_ATTR_OPEN = re.compile(r"""style\s*=\s*(["'])(?:(?!\1).)*$""", re.S)  # inside an inline style="..."
SCAN = 4000  # how far a block or attribute is followed; beyond it, nothing later is seen (a stripe stays judged)
COMMENTS = re.compile(r"/\*.*?\*/|<!--.*?-->|(?<![:\w\"'\\/])//[^\n]*", re.S)

TW_HUES = "red|orange|amber|yellow|lime|green|emerald|teal|cyan|sky|blue|indigo|violet|purple|fuchsia|pink|rose"
HUES = TW_HUES + "|magenta|crimson|gold|coral|tomato|salmon|olive|navy|maroon|turquoise|aqua"
CHROMATIC_WORD = re.compile(rf"(^|[-_])(accent|brand|primary|secondary|tertiary|success|warn|warning|error|danger|"
                            rf"info|positive|negative|highlight|status|tone|{HUES})([-_]|\d|$)", re.I)
GREY_NAMES = {"white", "black", "silver", "gainsboro", "whitesmoke", "snow", "ivory", "transparent", "currentcolor",
              "inherit", "initial", "unset", "revert"}
# CSS named colours that are not greys (whites/greys/blacks are neutral; anything ending in gray/grey too)
CSS_CHROMATIC = set("""aliceblue antiquewhite aqua aquamarine azure beige bisque blanchedalmond blue blueviolet brown
burlywood cadetblue chartreuse chocolate coral cornflowerblue cornsilk crimson cyan darkblue darkcyan darkgoldenrod
darkgreen darkkhaki darkmagenta darkolivegreen darkorange darkorchid darkred darksalmon darkseagreen darkslateblue
darkturquoise darkviolet deeppink deepskyblue dodgerblue firebrick floralwhite forestgreen fuchsia gold goldenrod
green greenyellow honeydew hotpink indianred indigo khaki lavender lavenderblush lawngreen lemonchiffon lightblue
lightcoral lightcyan lightgoldenrodyellow lightgreen lightpink lightsalmon lightseagreen lightskyblue lightsteelblue
lightyellow lime limegreen linen magenta maroon mediumaquamarine mediumblue mediumorchid mediumpurple mediumseagreen
mediumslateblue mediumspringgreen mediumturquoise mediumvioletred midnightblue mintcream mistyrose moccasin
navajowhite navy oldlace olive olivedrab orange orangered orchid palegoldenrod palegreen paleturquoise palevioletred
papayawhip peachpuff peru pink plum powderblue purple rebeccapurple red rosybrown royalblue saddlebrown salmon
sandybrown seagreen seashell sienna skyblue slateblue springgreen steelblue tan teal thistle tomato turquoise violet
wheat yellow yellowgreen""".split())
# named colours too pale to read as a colour (channel spread within GREY_SPREAD): neutral, like their hex values
PALE_NAMES = set("""aliceblue antiquewhite azure beige bisque blanchedalmond cornsilk floralwhite ghostwhite honeydew
lavender lavenderblush lemonchiffon lightcyan lightgoldenrodyellow lightyellow linen mintcream mistyrose oldlace
papayawhip seashell""".split())
TW_HUE = re.compile(rf"^(?:{TW_HUES})-\d{{2,3}}(?:/\d+)?$")
TW_GREY = re.compile(r"^(?:(?:gray|slate|zinc|neutral|stone)-\d{2,3}(?:/\d+)?|black|white|transparent|current|inherit)"
                     r"(?:/\d+)?$")
STYLES = {"none", "hidden", "dotted", "dashed", "solid", "double", "groove", "ridge", "inset", "outset"}
LENGTH = re.compile(r"^([+-]?(?:\d+\.?\d*|\.\d+))([a-z%]*)$", re.I)
WIDTH_WORDS = {"thin", "medium", "thick"}
GREY_SPREAD = 32  # rgb channels further apart than this: a hue, not a tinted grey
FAINT = 0.3  # a 1px border this transparent is a hairline divider, not a stripe


def split_top(value, sep):
    parts, depth, cur = [], 0, []
    for ch in value:
        depth += ch == "("
        depth -= ch == ")"
        if ch == sep and depth == 0:
            parts.append("".join(cur))
            cur = []
        else:
            cur.append(ch)
    parts.append("".join(cur))
    return [p.strip() for p in parts if p.strip()]


def numbers(s):
    return [float(x) for x in re.findall(r"[+-]?(?:\d+\.?\d*|\.\d+)", s)]


def colour_kind(tok, neutral):
    """'chromatic', 'neutral', or None (not a colour, or not judged)."""
    t = tok.strip().lower()
    if t in GREY_NAMES or t in PALE_NAMES or t.endswith(("gray", "grey")):
        return "neutral"
    if t in CSS_CHROMATIC:
        return "chromatic"
    m = re.fullmatch(r"#([0-9a-f]{3,4}|[0-9a-f]{6}|[0-9a-f]{8})", t)
    if m:
        h = m.group(1)
        rgb = [int(c * 2, 16) for c in h[:3]] if len(h) <= 4 else [int(h[i:i + 2], 16) for i in (0, 2, 4)]
        return "chromatic" if max(rgb) - min(rgb) > GREY_SPREAD else "neutral"
    m = re.fullmatch(r"rgba?\((.*)\)", t)
    if m:
        parts = re.split(r"[\s,/]+", m.group(1).strip())
        if len(parts) < 3 or not all(LENGTH.match(p) for p in parts[:3]):
            return None
        rgb = [max(0.0, min(255.0, float(p[:-1]) * 2.55 if p.endswith("%") else float(p))) for p in parts[:3]]
        return "chromatic" if max(rgb) - min(rgb) > GREY_SPREAD else "neutral"
    m = re.fullmatch(r"hsla?\((.*)\)", t)
    if m:
        n = numbers(m.group(1))
        return None if len(n) < 3 else ("chromatic" if n[1] > 10 and 5 < n[2] < 95 else "neutral")
    m = re.fullmatch(r"(ok)?lch\((.*)\)", t)
    if m:
        n = numbers(m.group(2))
        return None if len(n) < 3 else ("chromatic" if n[1] > (0.03 if m.group(1) else 5) else "neutral")
    m = re.fullmatch(r"var\(\s*(--[\w-]+)\s*(?:,.*)?\)", tok.strip(), re.I)  # custom properties are case-sensitive
    if m:
        name = m.group(1)
        if name in neutral:
            return "neutral"
        return "chromatic" if CHROMATIC_WORD.search(name[2:]) else None
    return None


def alpha(tok):
    """A literal colour's opacity (1 when it has none or it is not a literal colour)."""
    t = tok.strip().lower()
    m = re.fullmatch(r"#([0-9a-f]{4}|[0-9a-f]{8})", t)
    if m:
        h = m.group(1)
        return int(h[3] * 2 if len(h) == 4 else h[6:], 16) / 255
    m = re.fullmatch(r"[a-z]+\((.*)\)", t)
    if m:
        inner = m.group(1).strip()
        parts = inner.split("/")[1:] if "/" in inner else split_top(inner, ",")[3:]
        n = numbers(parts[0]) if len(parts) == 1 else []
        if n:
            return n[0] / 100 if parts[0].strip().endswith("%") else n[0]
    return 1.0


def chromatic(tok, neutral):
    """A colour that is clearly chromatic and not fully transparent."""
    return colour_kind(tok, neutral) == "chromatic" and alpha(tok) > 0


def px(tok):
    m = LENGTH.match(tok)
    if not m:
        return None
    v, unit = float(m.group(1)), m.group(2).lower()
    return v * {"rem": 16, "em": 16, "pt": 4 / 3}.get(unit, 1)


def border_stripe(value, neutral):
    """A left-border shorthand value that draws a coloured stripe (it needs a visible style: omitted means none)."""
    toks = split_top(value, " ")
    if not any(t.lower() in STYLES - {"none", "hidden"} for t in toks):
        return False
    widths = [t for t in toks if px(t) is not None or t.lower() in WIDTH_WORDS]
    if widths and all(px(w) == 0 for w in widths):
        return False
    rest = [t for t in toks if t not in widths and t.lower() not in STYLES]
    hairline = widths and all(px(w) is not None and px(w) <= 1 for w in widths)
    return any(chromatic(t, neutral) and not (hairline and alpha(t) < FAINT) for t in rest)


def shadow_stripe(value, neutral):
    """A box-shadow value with an inset shadow drawn as a side stripe: offset-x a literal length over 1px, blur at most
    2px, a visible chromatic colour. Lengths are read by position; an offset that is not a literal is not judged."""
    for shadow in split_top(value, ","):
        toks = split_top(shadow, " ")
        if "inset" not in (t.lower() for t in toks):
            continue
        rest = [t for t in toks if t.lower() != "inset"]
        colours = [t for t in rest if colour_kind(t, neutral) is not None or alpha(t) < 1]
        lengths = [t for t in rest if t not in colours]
        x = px(lengths[0]) if lengths else None
        blur = px(lengths[2]) if len(lengths) > 2 else 0
        if x is None or blur is None or blur > 2:
            continue  # an offset or blur that is not a literal, or blurred: a glow, not a stripe
        if abs(x) > 1 and any(chromatic(t, neutral) for t in colours):
            return True
    return False


def decl_problem(prop, value, neutral):
    v = re.sub(r"\s+", " ", value).strip().rstrip(",").strip()
    v = re.sub(r"\s*!important$", "", v, flags=re.I)
    if not v or "${" in v or "{{" in v or "{" in v:  # a template value: not judged
        return None
    p = prop.lower().replace("-", "")
    if p == "boxshadow":
        bad = shadow_stripe(v, neutral)
    elif p.endswith("color"):
        bad = chromatic(v, neutral)
    else:
        bad = border_stripe(v, neutral)
    return f"{prop}: {v}" if bad else None


def tw_colour(rest, neutral):
    if re.search(r"/0$", rest):  # fully transparent
        return "neutral"
    if TW_HUE.match(rest):
        return "chromatic"
    if TW_GREY.match(rest):
        return "neutral"
    m = re.fullmatch(r"\[(?:color:)?(.+)\]", rest)
    if m:
        tok = m.group(1).replace("_", " ")
        kind = colour_kind(tok, neutral)
        return "neutral" if kind == "chromatic" and alpha(tok) == 0 else kind
    return "chromatic" if CHROMATIC_WORD.search(rest) else None


def tw_util(u, neutral):
    """(role, colour kind) of one utility: role 'width', 'reset' (no left border), 'edge' (left-edge colour),
    'colour' (all-sides colour) or None."""
    u = u.strip("!")  # Tailwind 3 !border-l-4 and Tailwind 4 border-l-4!
    if re.fullmatch(r"border(?:-[ls])?-(?:0|none|hidden)|border-(?:none|hidden)", u):
        return "reset", None
    m = re.fullmatch(r"border-[ls](?:-(\d+)|-\[(?:length:)?([^\]]+)\])?", u)
    if m and (m.group(2) is None or px(m.group(2)) is not None):
        size = int(m.group(1)) if m.group(1) else px(m.group(2)) if m.group(2) else 1
        return ("width", None) if size > 0 else ("reset", None)
    m = re.fullmatch(r"border-([ls]-)?(.+)", u)
    if m and not re.fullmatch(r"\d+|[xytrbse]|[xytrbse]-.*|solid|dashed|dotted|double|collapse|separate|spacing.*|"
                              r"opacity.*", m.group(2)):
        return ("edge" if m.group(1) else "colour"), tw_colour(m.group(2), neutral)
    return None, None


def other_element(variant):
    """Whether a Tailwind variant styles other elements than the one with the classes: *:, or an arbitrary
    selector that is relative ([>img], [_a], [~p]) or has a combinator after & ([&>a], [&_a], [&~p]).
    data-[state=open]:, [&:hover]:, min-[600px]:, has-[>img]: do not."""
    if variant.startswith("*") or ":*" in variant:
        return True
    if any(re.match(r"\s*[>~+_]", sel) for sel in re.findall(r"(?:^|(?<=:))\[([^\]]*)\]", variant)):
        return True
    return any(re.search(r"&[^\]]*?[>~+_ ]", sel) for sel in re.findall(r"\[([^\]]*)\]", variant))


def tailwind_problems(classes, neutral):
    """Stripes in one class attribute, judged per variant (md:, hover:, ...). A variant sees the element's base
    classes unless it targets other elements ([&>a]:, *:). Its own settings win over the base ones, a left-edge colour
    over an all-sides one; a stripe needs a nonzero left width and colours that are all known and chromatic."""
    groups = {}
    for tok in classes.split():
        depth, cut = 0, -1
        for i, ch in enumerate(tok):  # the last ':' outside [...]: border-l-[color:var(--x)] has none
            depth += (ch == "[") - (ch == "]")
            if ch == ":" and depth == 0:
                cut = i
        variant, util = tok[:cut + 1].rstrip(":"), tok[cut + 1:]
        role, kind = tw_util(util, neutral)
        g = groups.setdefault(variant, {"utils": [], "width": [], "reset": [], "edge": [], "colour": []})
        g["utils"].append(util)
        if role:
            g[role].append((util, kind))
    empty = {"width": [], "reset": [], "edge": [], "colour": []}
    base = groups.get("", empty)
    out, verdict = [], {}
    for variant, own in groups.items():
        inherited = base if variant and not other_element(variant) else empty
        sized = own if own["width"] or own["reset"] else inherited  # the variant's own width settings win
        colours = own["edge"] or own["colour"] or inherited["edge"] or inherited["colour"]
        if id(colours) not in verdict:  # base lists are judged once, not once per variant
            verdict[id(colours)] = bool(colours) and all(kind == "chromatic" for _, kind in colours)
        if sized["width"] and not sized["reset"] and verdict[id(colours)]:
            out.append(f"Tailwind stripe: {variant + ':' if variant else ''}{sized['width'][0][0]} {colours[0][0]}")
        for u in own["utils"]:
            m = re.fullmatch(r"!?(?:shadow-\[inset_|inset-shadow-\[)([^\]]+)\]!?", u)
            if m and shadow_stripe("inset " + m.group(1).replace("_", " "), neutral):
                out.append(f"Tailwind inset stripe: {u}")
    return out


def enclosing_quote(code, begin):
    """The quote of a string the declaration at begin sits in (an inline style attribute, or a JS/JSX/Python
    string such as cssText = "..."), else None: the opener of a style attribute, or a quote that occurs an odd
    number of times, unescaped, earlier on the same line (the latest such one)."""
    m = STYLE_ATTR_OPEN.search(code, max(0, begin - SCAN), begin)
    if m:
        return m.group(1)
    seg = re.sub(r"\\.", "", code[code.rfind("\n", 0, begin) + 1:begin])
    odd = [(seg.rfind(q), q) for q in "\"'`" if seg.count(q) % 2]
    return max(odd)[1] if odd else None


def overridden(code, begin, pos):
    """Whether a later left-edge border declaration in the same rule (or style string) as the declaration at
    begin replaces it, searching from pos. Quoted strings are skipped; a rule ends at its closing brace (or a
    template literal's backtick), a style string at its closing quote, or at a quote with no partner in the
    window. With no end found within SCAN, the declaration is not known to be in a rule and stays judged."""
    q = enclosing_quote(code, begin)
    ends = q if q else "}`"
    depth, i, n = 0, pos, min(len(code), pos + SCAN)
    found = False
    while i < n:
        ch = code[i]
        if ch == "\\":
            i += 2
            continue
        if ch in ends and depth == 0:
            return found
        if ch in "\"'`":
            j = i + 1
            while j < n and code[j] != ch:
                j += 2 if code[j] == "\\" else 1
            if j >= n:  # no partner: it closes the string this rule sits in
                return found
            i = j + 1
            continue
        if ch == "{":
            depth += 1
        elif ch == "}":
            depth -= 1
        elif depth == 0 and ch in "bB" and LATER_EDGE.match(code, i):
            found = True
        i += 1
    return False


def check_text(text, neutral):
    """[(line, problem)] for one file's text."""
    lines = text.split("\n")
    skip = {i + 1 for i, ln in enumerate(lines) if "ui-color-lint-disable-line" in ln}
    skip |= {i + 2 for i, ln in enumerate(lines) if "ui-color-lint-disable-next-line" in ln}
    code = COMMENTS.sub(lambda m: re.sub(r"[^\n]", " ", m.group(0)), text)  # keep offsets and line numbers
    starts = [0] + [i + 1 for i, ch in enumerate(code) if ch == "\n"]

    def line(pos):
        return bisect.bisect_right(starts, pos)

    out = []
    for m in DECL.finditer(code):
        if m.group(1).lower().startswith("border") and overridden(code, m.start(), m.end()):
            continue
        p = decl_problem(m.group(1), m.group(2), neutral)
        if p:
            out.append((line(m.start()), p))
    for m in JS_DECL.finditer(code):
        p = decl_problem(m.group(2), m.group(4), neutral)
        if p:
            out.append((line(m.start()), p))
    for m in CLASS_ATTR.finditer(code):
        classes = next(g for g in m.groups() if g is not None)
        if "${" in classes:
            continue
        out += [(line(m.start()), p) for p in tailwind_problems(classes, neutral)]
    return sorted({(n, p) for n, p in out if n not in skip})


def excluded(path, excludes):
    return any(fnmatch.fnmatch(path, g) or fnmatch.fnmatch(os.path.basename(path), g) for g in excludes)


def files(paths, excludes, errors):
    for p in paths:
        if os.path.isfile(p):
            if not excluded(p, excludes):
                yield p
            continue
        if not os.path.isdir(p):
            errors.append(f"{p}: no such file or directory")
            continue
        for root, dirs, names in os.walk(p, onerror=lambda e: errors.append(f"{e.filename}: {e.strerror}")):
            dirs[:] = sorted(d for d in dirs if d not in SKIP_DIRS)
            for n in sorted(names):
                f = os.path.join(root, n)
                if n.endswith(EXTS) and not n.endswith((".min.css", ".min.js")) and not TEST_NAME.search(n) \
                        and not excluded(f, excludes):
                    if os.path.isfile(f):
                        yield f
                    else:  # a FIFO would block the read; a dangling link has nothing to read
                        errors.append(f"{f}: not a regular file")


def main(argv=None):
    ap = argparse.ArgumentParser(prog="ui-color-lint", description=__doc__.split("\n\n")[0])
    ap.add_argument("--neutral", action="append", default=[], metavar="NAME",
                    help="a colour variable to treat as neutral, with or without its dashes (--neutral accent-muted)")
    ap.add_argument("--exclude", action="append", default=[], metavar="GLOB", help="skip matching files")
    ap.add_argument("paths", nargs="+")
    a = ap.parse_args(argv)
    neutral = {"--" + n.lstrip("-") for n in a.neutral}
    found, errors = 0, []
    for f in files(a.paths, a.exclude, errors):
        try:
            with open(f, encoding="utf-8", errors="replace") as fh:
                text = fh.read()
        except OSError as e:
            errors.append(f"{f}: {e.strerror}")
            continue
        for n, problem in check_text(text, neutral):
            print(f"{f}:{n}: coloured side stripe: {problem}")
            found += 1
    for e in errors:
        print(f"ui-color-lint: not checked: {e}", file=sys.stderr)
    if found:
        print(f"ui-color-lint: {found} coloured side stripe(s); cards are neutral (AGENTS.md \"UI: no decorative "
              "colour on cards\")", file=sys.stderr)
    return 2 if errors else 1 if found else 0


if __name__ == "__main__":
    sys.exit(main())
