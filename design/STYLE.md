# Herdrup style

How every Herdrup surface should look and feel: the iOS/iPad/Mac app in this repo, Herdrup Desktop and
the web chat ([jerryfane/herdrup-desktop](https://github.com/jerryfane/herdrup-desktop)). Read it before
any UI change. The values live in [`tokens.json`](tokens.json) ([README](README.md)); this page says how to
use them. The look itself is pinned by the screenshots in [`reference/`](reference/).

## Look

- **Space.** Dense lists, separated by space and hairlines, not boxes. Rows lead at `space.rowLead` (20)
  and trail at `space.rowTrail` (16); screens inset `space.screenInset` (16); vertical rhythm uses the
  four stack steps only (2, 6, 8, 12). A gap that is not a token is a bug.
- **Type.** Geist (`font.app`) for the interface, the system font for agent rows (`text.rowName`,
  `text.rowPreview`), IBM Plex Mono (`font.machine`) for machine facts: hostnames, ids, paths, account
  labels. Use a `text.*` role, never a new size. Body is 400, names, titles and labels 600, and 700 only
  for count pills and the machine hero title; sizes run 10–17, with 20 and 24 kept for machine cards.
  Hierarchy comes from weight and the three text colours, not from size jumps. TeX formulas in chat
  replies use Latin Modern Math (`font.math`) at the size and in the ink of the text around them;
  display formulas start at the column's leading edge and scroll sideways when wider than it.
- **Contrast.** Dark only. Three grounds (`ground`, `surface`, `surfaceRaised`) and three text levels
  (`text`, `textDim`, `textFaint`); a quieter element steps down one level, never to a new grey.
  Violet (`brand`) is the one accent: tappable text actions and selection. Status colours mean agent
  state and appear only as a small dot or badge.

## Banned

- A coloured side stripe, a tinted background per category, or a coloured border per status on any card,
  row or panel (owner rule, 2026-10-15). Cards are neutral: surface plus a 1 px hairline.
- A colour, font, size, radius or gap that is not a token. Add the token here first.
- A second accent colour, decorative gradients (agent avatars are the one exception), decorative shadows.
- Card grids for things that are a list; a hero with two buttons; marketing copy inside the app.
- Two primary actions competing on one screen.

## Components

Use [shadcn/ui](https://ui.shadcn.com) and the [Radix](https://www.radix-ui.com/primitives) primitives
behind it as the reference for **behaviour**, not as code: which states a component has (hover,
focus-visible, pressed, disabled, loading, error), its keyboard model (Tab order, Esc, arrow keys,
focus trap and return) and its accessibility roles. Rebuild the component once in plain TypeScript/CSS
(desktop and web) or SwiftUI (this repo) with our tokens, and reuse it. Never import React, Tailwind or
shadcn packages, and never copy their default look (radius, shadow, slate greys, font).

## Screenshot check

Every PR that changes what a screen looks like:

1. Write the layout in words first: what is on screen, in what order, and the one primary action.
2. Build it, then screenshot the real surface at phone width and at wide width (desktop/web: the app or a
   browser; iOS: the simulator or the mac-evidence artefacts). Compare with the matching `reference/`
   screenshot when there is one.
3. List up to five things in the screenshot that look like a default template or break this page
   (banned items, off-token spacing, an extra colour, misaligned edges or baselines, a competing action).
   Fix each, screenshot again, and repeat until the list is empty.
4. Put the final screenshots and the line `Style check: list empty` in the PR description.
