# herdrup: design and internals

The long-form companion to the [README](../README.md): what every surface does in detail, how the
transport talks to herdr, how the app is built and tested, and the design rules behind the UI.
It describes `main`, which can be ahead of the App Store build; see the README for what is released.

The framing is *a herdr client that contains a terminal*, not a terminal app that happens to run
herdr. A generic SSH terminal renders a character grid and cannot know what a pane or an agent is;
herdr's JSON API exposes both, so panes and agents become real UI objects instead of pixels.

## Feature reference

- **Status board** — every agent grouped by what it needs: *needs you* (amber), *working*, *done*,
  *stopped*. Colour is meaning, not decoration — the one signal that matters reads instantly.
  On a herdr that advertises `events_v2`, rows change as status events arrive, including agents on
  federated machines the coordinator relays; the list is re-fetched every 30 s as a backstop and
  after a stream reconnect. An older herdr is polled every 5 s.
  On iPad and Mac, the empty detail column is a live terminal field: it stirs under the pointer
  or a finger, ripples on a tap, and your agents type their current activity into it. Hovering a
  row types that agent's line beside it. With Reduce Motion on, only the typing remains.
- **Settings** — the connected machine's profile card opens Machines, with its herdr update
  card, connection actions and federation. Pending updates and exhausted accounts appear as
  suggestions above the Your herd, Preferences, Help and About groups. iPad and Mac keep the
  same index beside the selected detail page. A phone holding only shares gets the same index
  without what needs a machine of its own: the shared agent's card (opening Shared with you,
  with its device key and Leave) in place of the machine card, then Your own machine, whose
  Connect your own machine row closes the share onto the machine list's pairing setup (or, with
  an owner session kept underneath, onto the owner's home with the pairing sheet open).
  `SettingsView` takes one `SettingsMode`: `.owner(client)` or `.guest(share)`.
- **Live terminal** — a full SwiftTerm terminal for any pane, one tap behind its card, with gestures
  to page between agents, tail the output, and scroll history.
  History keeps its original row layout, including plain text, so resizing does not rewrap old
  boxes or background blocks. Pan sideways to read wide rows; text stays at your chosen size,
  including when a desktop viewer holds a wider grid. New output wraps at the current PTY width.
  The app hands its terminal size back when it goes to the background or an agent stays hidden
  for 25 s, so another device viewing the same agent gets its own width back (herdr applies the
  narrower size after its 20 s debounce) instead of waiting for the claim to expire.
  Sideways scrolling follows the visible rows: moving into a narrow section returns to its left edge.
  Search, link lookup, and copying include the full width of archived rows.
  Resizing preserves your reading position, including after a momentum scroll; live followers
  stay at the tail. The on-screen Ctrl key arms one native terminal chord in direct input,
  or a control character in the reply field.
  Keys typed into a pane on the connected machine go out the moment you type them, in order,
  on one held `pane.input.stream` channel per pane (herdr 0.9.3+) instead of waiting for the
  previous key's reply; federated panes and older herdr builds keep using `pane.send_text`.
  Settings → Typing latency measures how long your own keys take to reach the screen, per
  machine and per network (Wi-Fi or cellular): the wait to send, the server's reply, the echo
  and the painted frame, typical and slow (90%). Type in a terminal, then open it; Copy report
  gives plain text to paste into an issue. It is always on and keeps the last 1000 keys each.
  The same page and copied report also show chat wait times — send accepted, send shown,
  cached and server chat opens, failed sends, and chats left before loading.
  Instant typing (Settings → Preferences → Instant typing; Auto, Always or Off) draws what you type at once, mosh-style,
  then checks each guess against the machine's own screen once it has the key: a right guess
  stays, a wrong one disappears. Nothing shows until the pane has echoed a key once, so a
  password prompt never shows your typing. Auto shows guesses only on a slow link (round trip
  over 30 ms) and underlines unconfirmed ones over 80 ms. Typing latency also reports key to
  prediction and how many guesses were shown, confirmed and wrong.
- **Gram** — direct messaging between you and your agents: get pinged when one needs input, send text,
  and share images, videos, or files (several at once) straight to an agent.
- **omp Chat view** — an omp agent's page opens as a conversation read from its session file:
  your prompts as bubbles, its replies in rendered markdown, its thinking and tool steps folded
  into one expandable line, notes, the current checklist and questions you answer with a tap
  ("Answer in Terminal" when the server cannot). The Chat | Terminal switch under the header
  flips to the live terminal; Settings → Preferences → Agents open in sets which one opens first. Older turns load
  as you scroll up. Needs a herdr that serves `agent.transcript`; other agents keep the terminal.
  Sending adds a local bubble immediately. Its receipt distinguishes sending, agent acceptance,
  uncertain delivery and definite refusal; a matching new transcript prompt replaces it once.
  Older history and other authors do not acknowledge a local send. Herdr-generated attachment
  envelopes appear as collapsed file bundles, with captions preserved. Opening a file uses
  Gram's permission-checked, size-bounded download and existing viewer; unrecognized instructions
  remain visible as text.
  The model baseline (with omp's effort, e.g. `claude-opus-5-5 · high`), working dots, checklist
  and completion divider use current session metadata. The checklist is a card by topic: the topic in
  progress is open and says what is left, the others are one line each, and finished tasks fold
  away. A blocked task shows a ring with a line, without the blocker text. Messages from the
  agent's helpers stand together in one card, a line per helper that opens to its messages.
  A Helpers card lists the subagents omp's `task` tool runs
  (what each does now and for how long; finished ones fold into one line), and an owner can open
  a subagent's own conversation read-only. A Reviews card lists the reviews the agent
  requested with `gitmoot review request` (the pull request, the reviewer, where gitmoot runs it:
  this machine and its hostname, or a remote sandbox and its template; how long a pending one has
  run, else its verdict and findings), and an owner can open a review's conversation read-only.
  A compaction summary is not a completion recap; guests do not receive private recap text,
  blocker details, subagent assignments, review summaries, or subagent or review conversations.
  Chat text size is separate from terminal text size; the existing size controls
  and shortcuts affect the selected surface. Markdown tables wrap to the available width and
  scroll horizontally only when their columns cannot fit readably.
  Find searches the active Chat or Terminal view. Chat search treats punctuation literally,
  reveals matching work and attachment bundles, and offers previous/next results with a count.
  It searches loaded history; the pinned Load older control extends that scope without losing
  the selected match. Incoming replies update the count; unchanged refreshes do not duplicate matches.
  Refresh keeps loaded history and shows progress, completion or failure. Question sheets fit short content and put supporting
  context behind a disclosure. While following the latest messages, streaming content and keyboard
  changes keep the tail visible; scrolling into history or searching stops that follow. The centered
  glass down arrow has a 44 pt circular touch target and returns to the latest message, then disappears.
  A 48 pt fade joins chat to the existing composer; the final line stays above it.
  Long-press a message (right-click on a Mac) for Copy and Select Text; replies also offer Copy as
  Markdown, and Copy gives a reply without its markdown syntax. Select Text opens the message in a
  sheet with normal text selection. Code blocks have their own Copy and language label.
  On iPad and Mac, drag either edge of the chat to resize it around its centre, from 560 pt to the
  full width, with snap points at Readable (720), Wide (1000, the default) and Full; double-tap
  (double-click) an edge to go back to Wide. Gram's conversation has the same edges and the same
  width: resizing either one resizes both. The width is remembered on the device, and in Chat and
  Gram the composer takes the same width.
- **Composer**: Terminal and Gram share one editor. It is a single row beside the mic and
  send buttons until the text wraps; then the buttons drop to a toolbar and the text grows
  to five lines before scrolling. From three lines, a handle opens a tall editor. Dictation
  shows a live waveform and a glowing border. Attachments show per-file progress inside
  the card. Terminal quick keys stay above the card. In a terminal the composer grows
  over the terminal's bottom rows instead of shrinking it, so typing never resizes the
  agent's screen. On iPhone, Send dismisses the keyboard without forcing a history reader
  back to live output. On iPad, the composer stays focused; use Collapse keyboard to dismiss it.
  Files can upload to a named agent even while it is asking a question. If the host refuses
  the accompanying prompt, the composer keeps the text and sent-file chips for retry.
  Drop files on the terminal surface or its composer to attach and upload them before Send.
  File-only drops share the composer's size/count limits; text-only drags do not attach files.
  Send waits while accepted files are being prepared, including in guest panes.
  Copied file references attach the document rather than its Finder icon or path text.
- **Host picker** — native system typography for names, addresses, and guidance, with
  higher-contrast supporting text and the app's text-size preference respected.
  Copyable shell commands and terminal output retain their monospaced fonts.
- **Share to Herdrup** — choose Herdrup in another app's share sheet, search your agents across
  saved machines and Gram-enabled shared access, add an optional message, and send. Files are
  staged on disk and uploaded with progress; links and text become Gram messages. Keep the
  sheet open until it confirms delivery. Open Herdrup once after updating to make existing
  saved connections available to the extension. Credentials remain in the existing Keychain.
  The sheet uses each machine's remembered herdr session, including named sessions.
  Federated agents use readable machine names. Send stays above the keyboard while you
  search recipients or type a message.
- **Guest access** — share one agent with someone outside your machines from its ••• menu. They
  get a one-use invite (QR code or a short link; the relay keeps the invite encrypted under a
  key only the link carries), watch the live terminal and message the agent through a relay,
  end to end encrypted, with every message labelled `<name> (via HerdrUp):`. Settings →
  Shared lists one row per person, with their chats and AI apps on every machine and any link
  not opened yet, stops all of it at once, and shows the activity log. Signed in to HerdrUp, the
  same link is also the MCP address for an AI app; otherwise it is for the chat only and the
  sheet says why. A folder gives AI apps the agents in it at that moment.
  When the host serves it, a guest of an omp agent also gets a Chat tab (no notes). Guests
  answer the agent's questions as the owner does: the chat's answer buttons, and for plan
  approvals, permission prompts and multi-part questions the owner's menu keys (arrows, Tab,
  Space, esc, Return) under the terminal while the agent waits; nothing else reaches the
  pane. A host older than guest answers keeps them for the owner, and questions show waiting
  for the owner.
  Multiple shares from the same authenticated host appear in one agent list, with separate
  permissions and settings per agent. Owner setup stays collapsed under “Connect your own
  machine” when shares exist. Unavailable agents, offline hosts, and removed access are shown
  separately rather than calling all three “paused”. Each relay connection selects and verifies
  its grant before sending a request; accepting another agent's invite does not replace an
  existing share on updated hosts. Previously revoked shares need a fresh invitation.
  Timed-out or cancelled relay requests close their acquired socket before reporting completion,
  including when the encrypted handshake never answers.
- **Cold start from the last known screen** — the agent list (per machine and herdr session),
  each agent's newest chat page, Gram's first page and the text of each terminal's last screen
  are kept on the phone (`HerdrKit/ContentCache`, in Caches: never backed up or synced; 20 MB,
  least recently used first out). A cold start paints them at once with a small "Updating…"
  mark and swaps in fresh data when it arrives, without moving the scroll position. The app's own
  credentials, keys and tokens are never stored there; the cached replies and screen text are
  whatever the agents printed, which can hold secrets of their own, and get the protection of the
  app's other files. A guest keeps only its share's one agent. Forgetting a machine, or leaving a
  share, wipes what it kept, and a reply or screen that lands after the wipe is dropped rather than
  written back. Only the newest agent list is kept, whichever client of the session asked for it
  (an older request answering late, even on a client a session switch replaced, is dropped), a
  deleted Gram message drops the kept first page, a terminal's screen is kept only once its live
  keyframe has been painted, and an erased terminal is kept blank. Until a list succeeds on the
  connection, every failure's error and guidance replace the kept roster, the newest on each
  Retry. Works with any herdr: no capability needed.

## Requirements

herdrup is a client — it talks to a **herdr** daemon running on your own machine over SSH (nothing is
public; it rides your own network). You need the fork that adds the gram / push / live-terminal APIs:
[**jerryfane/herdr**](https://github.com/jerryfane/herdr). The app tells you if it's talking to a
daemon that doesn't have them.

After `herdr pair`, start herdr on that computer with `herdr`; pairing alone doesn't start it. If you
install the fork over a herdr that is already running, restart it so the new version runs:
`herdr server stop`, then `herdr`. Stopping closes the agents and terminals running in herdr. The app
shows these commands where they're needed (first run, after pairing, "herdr isn't running", and the
missing-features notice).

Push notifications go through the HerdrUp push relay (`push.herdrup.app`), so your machine
needs no Apple push key. The app enrolls its push tokens with the relay and gives the daemon the sealed
capability it gets back; notification text passes through the relay but is never stored or logged.
Settings → Notifications shows whether the connected machine can send them.

The SSH transport is **pure Swift** (swift-nio-ssh + [Citadel](https://github.com/orlandos-nl/Citadel)) —
there is no system libssh2 to install, which is exactly what lets the protocol layer link into iOS.

## Building from source

The Xcode project is **generated** from [`project.yml`](../project.yml) with
[XcodeGen](https://github.com/yonaskolb/XcodeGen) (there is no committed `.xcodeproj`), so the app can be
authored and reviewed without an opaque project blob.

```bash
# The app (macOS + Xcode)
brew install xcodegen
xcodegen generate
xcodebuild -scheme Herdr -destination 'generic/platform=iOS Simulator' build

# The protocol layer, HerdrKit — builds and tests on Linux and macOS
swift build
swift test          # live tests run when a herdr socket + sshd are present; skip otherwise

# The vendored terminal core — also Linux-buildable
swift test --package-path Vendor/SwiftTerm
```

`HerdrKit` contains no UIKit or SwiftUI, so it stays Linux-buildable and can be exercised against a real
herdr server; the iOS app consumes it unchanged. Floors: macOS 14+, iOS 17+ (declared in `Package.swift`
— macOS 14 because Citadel requires it).
The streaming upload channel requires macOS 15; macOS 14 keeps the per-chunk path.
Tests that open the streaming channel skip on macOS 14, matching the production
availability guard; teardown and never-started-channel checks still run there.

### CI

**GitHub Actions runs only the Linux checks** ([`ci.yml`](../.github/workflows/ci.yml), on
`ubuntu-latest`, free for this public repository): *HerdrKit and SwiftTerm (Linux)*, *Symbol
font is the upstream subset* (with the design-token check and `Tools/ci/check.sh`), *Guest
relay (Linux)* and *Scope*. No GitHub workflow runs a simulator on a pull request. TestFlight
uploads stay on GitHub ([`testflight.yml`](../.github/workflows/testflight.yml)), and the
iPhone Duo screenshots workflow is manual.

**The simulator UI matrix runs on macserve**, the owner's Mac build service, from
[`.macserve.json`](../.macserve.json). macserve posts one check per shard on a pull request
once it is ready for review (a draft gets only the build check,
`mac-evidence/org-ios-sim-build-v1`); every new head reruns the whole matrix. Each shard
job builds the app for itself, so there are few, long shards:

| Check | macserve template, device | What it runs |
|---|---|---|
| `mac-evidence/full/iphone-terminal` | UI test, iPhone 18 Pro | The terminal classes, `PagingTests`, `GramTests`, `CachedHomeTests`, `AccountSharesTests`, `PromptLogTests` |
| `mac-evidence/full/iphone-app` | UI test, iPhone 18 Pro | `ChatViewTests` and every other iPhone class |
| `mac-evidence/full/iphone-3` | UI test, iPhone 18 Pro | The Topics, guest and pairing classes, `HerdrUpAccountTests`, `WebAccessApprovalUITests`, `ServerUpdateUITests`, `GitHubStarPromptTests`, `ScrollTests` |
| `mac-evidence/full/ipad` | UI test, iPad Pro 13-inch | iPad layout/sidebar/split-view rounds: `AgentListChromeTests`, `DuoTransitionTests`, `GramColumnTests`, `SelectAgentFieldTests`, `TopicsDesignShotsTests`, plus iPad-specific cases of resize, chat/tools, topics, Gram sidebar, guest rotation/sidebar, and account |
| `mac-evidence/full/settings-stack` | script, iPhone 18 Pro + its own iPad | `Tools/ci/macserve-settings-stack.sh`: the built-version check, the optimized Settings stack regression (#416) and its crash check, the SwiftTerm UIKit API tests on iPad and iPhone |
| `mac-evidence/org-ios-sim-script-v1/desktop-refs` | script, iPhone 18 Pro + its own two iPads | `Tools/ci/macserve-desktop-refs.sh`: Herdrup Desktop's references (`DESKTOP_REFERENCE_CLASSES`, 58 tests) on the 13-inch and the 1180x820 pt iPad |

The three iPhone shards are balanced by measured test time (one passing full run, 2026-12-26):
iphone-terminal ~23 min, iphone-app ~24 min, iphone-3 ~24 min of test time, which the template
runs on two simulator clones each. Move whole classes between them to keep the sums close; the
slowest one sets how long a pull request waits.

A shard holds one test bundle. When `HerdrFontTests` and `HerdrUITests` share a job, the
simulator that ran the font tests often refuses to launch the UI test runner, and the job fails
with no failed test. On macserve `HerdrFontTests` therefore runs in the
`font` shard only (`mac-evidence/full/font`, required on main); the local `ui-shard.sh` still
runs it with `iphone-terminal`.

`in-app` runs `HerdrInAppTests`: copies of 22 iPhone UI tests, and a few tests that need the
app's insides ("No UI original" in their comment), that run inside the app and send
touches and keys with [Hammer](../Vendor/Hammer/VENDORED.md), in about half the test time. Its
check is not required to merge. The originals keep running until `in-app` has had 20 clean full
runs. On a pull request, Scope warns if an original test method changes but its in-app copy
does not. Check whether the copy needs the same change; the warning does not block a merge.
A test that leaves the app (home screen, links, a relaunch, launch arguments) stays in
`HerdrUITests`. Two rules for new in-app tests: do not set `continueAfterFailure = false`, which
hangs an async test at its first failure, and plant the bug a test is for before trusting it.
Hammer uses private APIs, so only this bundle links it.

The UI-test template runs a shard's `-only-testing` selectors as one `xcodebuild test`;
[`Tools/ci/test_macserve_shards.py`](../Tools/ci/test_macserve_shards.py) fails the Linux job
when a test class is in no shard. The script shards run what a plain selector list cannot:
the references need a dark simulator with a pinned status bar; the Settings regression needs
a Distribution build; SwiftTerm's tests are their own package scheme; and the built-version
check reads `project.yml` from the job's own checkout (`macserve-desktop-refs.sh` and
`macserve-settings-stack.sh` both run `macserve-script-shard.sh`). macserve runs script shards
one at a time, so since 2026-11-19 the 35-60 minute `ipad-script` shard is gone: its
references are `desktop-refs`, the rest but `AgentListChromeTests` is `settings-stack` (about
8-9 minutes after the template's build). The UI shards cannot take SwiftTerm's tests or the
version check: a package test target in the `Herdr` scheme puts a hostless `TestHostPath` into
the shared `.xctestrun`, which macserve's product import refuses, and they run relocated,
prebuilt products where the build's checkout may be gone. `AgentListChromeTests` shrinks the
app into a window, which
iPadOS keeps for later launches; its window tests return the app to full screen in their
tear-down, and every launch returns a window left behind to full screen
(`HerdrUITests/Support/FullScreen.swift`), so it runs in the `ipad` shard in any position.
A failed shard is not rerun automatically; macserve reruns only jobs its own service
cancelled. Inside a shard, `ui-shard.sh` retries a failed round's failed tests once (below).
macserve does not skip pull requests that cannot change the app;
[`Tools/ci/ci_scope.py`](../Tools/ci/ci_scope.py) still records that decision in the
*Scope* job: docs and Markdown, `.gitignore`, version-only `project.yml` bumps, the
`GuestRelay/` and `AccountService/` Workers, `Tools/crash/` and `.github/workflows/` say
`ui=false` (a `ci.yml` change only when every changed line is inside a job other than
`scope` or is a comment outside the jobs); anything else, a rename into or out of those
paths included, says `ui=true`.

**The `smoke` shard is the fast tier's.** macserve's two-tier matrix will run it on every push,
drafts included, on an iPhone 18 Pro from the head's one prebuilt app, while the shards
above become the full tier, which runs only on the final head before merge. Until macserve's
policy names it, macserve ignores it. It lists 29 selectors (about 7.4 minutes of
test time at #694's durations) on the critical paths: launch and onboarding, pairing and the
live connection, the agent list, the terminal (type, scroll, resize, drop),
Chat (open, send, older pages, landing after a background round trip, an ask card, the question
sheet), Gram (open at the newest, post, open a file), the guest pane and guest Gram, Settings,
the server-update card, and the Gram and Chat width handles, which check the compact layout on
iPhone and the split columns on iPad. It includes a test from each class with a real
regression in history (`GuestGramPaneTests` and `AgentAvatarUITests` on #702,
`ChatViewTests` and the question sheet for #686 and #711) and
leaves out the font tests (`TerminalMemoryTests` for #687 runs in the full tier), the known flakes (#685, #705, the iPad width readout and Duo draft) and the
four-minute `PagingTests`. Smoke is a subset: `test_macserve_shards.py` checks that each smoke
selector's class also runs in an iPhone shard, so a green smoke never stands in for the full
tier, which still gates the merge.

**The UI tests closest to a push.** The `Scope` job runs
[`Tools/ci/changed_tests.py`](../Tools/ci/changed_tests.py), which picks the iPhone UI-test
classes that usually changed together with the files of the pull request (at most 6 classes and
about 10 minutes), and uploads the answer as the artifact `ui-tests-for-push`. macserve's
submitter can run that list when the Mac is free. It is a quick answer that misses failures: it
is not required to merge and replaces none of the `mac-evidence/full/*` checks.

**The same tests on Linux.** [`Tools/ci/quince_ui.py`](../Tools/ci/quince_ui.py) runs a push's UI
tests on Quince, which runs iOS apps on Linux, and posts the result as the status `quince/ui`: the
classes picked above for a pull request, every test of the full iPhone and iPad UI shards for a
merge train targeting `main`. Pull requests sharing a commit share one result. A new push cancels
the older run if no pull request still needs it. The status names the tests
that failed. It is an error, never a success, when a test has no result. It is not required to
merge and replaces none of the `mac-evidence/full/*` checks.

**Merge trains.** [`Tools/ci/train.py`](../Tools/ci/train.py)
puts up to four ready pull requests on one branch, so they share one full run. The members stay
drafts (build and smoke only). `ready PR SHA` puts the `ci/batch` status on the reviewed commit,
so a later push has to be marked again; the train's
own pull request is the one that runs the full tier. `start` builds and opens it, `step` says
whether it is green, red, stale, or failed only because a simulator refused to launch the test
runner. `step --split` replaces a red train with its two halves until one pull request is left;
`step --land` merges a green one with a merge commit at the tested head, which marks every member
merged. `ready PR SHA --withdraw` on a member stops the train. `main_ahead` in the answer of `step` is
how many commits main gained since the train was built; the full run did not include those. The
train may land on them only when they change no file it changes, and neither side changes the
project file, a package manifest or CI; otherwise close it and build it again. One exception: a
train changing `.macserve.json` alone or with Swift sources in build directories may land over
regular files under `GuestRelay/src/` or `GuestRelay/test/`, or Markdown under `GuestRelay/`
or `docs/` except this file. Linux Swift tests read this layout and the account service's
test vectors. Those inputs, links, project files, package manifests, CI scripts and
workflows still require a fresh run. If main's own build goes red
after a landing, suspect the train first: separate files can still break each other.
Pull requests at review level 3, version bumps and CI changes ride alone.

**Running a shard's tests on any Mac.** [`Tools/ci/ui-shard.sh`](../Tools/ci/ui-shard.sh) runs
the same tests in its own rounds, with measured per-round budgets, an infrastructure-only rerun,
one retry of a failed round's failed tests, and receipts in `TestReceipts/` (it needs no
Homebrew: `xcbeautify` and GNU `timeout` are used when present; any other `timeout`, such as
uutils', is refused for `Tools/ci/timeout.py` by `Tools/ci/timeout-bin.sh`). Its iPhone rounds
group classes differently from `.macserve.json`'s `iphone-app`/`iphone-terminal`, so to replay a
class that failed on macserve, run it by name with `ONLY_SUITE=<Class> ONLY_DEVICE=iphone
Tools/ci/ui-shard.sh focused` rather than by shard name:

```bash
xcodegen generate
eval "$(python3 Tools/ci/pick-simulators.py)"     # IPHONE_UDID, IPAD_UDID, IPAD11_UDID
xcodebuild build-for-testing -project Herdr.xcodeproj -scheme Herdr \
  -destination "platform=iOS Simulator,id=$IPHONE_UDID" \
  -derivedDataPath .build-dd -clonedSourcePackagesDirPath SourcePackages CODE_SIGNING_ALLOWED=NO
Tools/ci/ui-shard.sh iphone-app                    # or iphone-terminal, ipad, settings-stack, desktop-refs
ONLY_SUITE=GramTests ONLY_DEVICE=iphone Tools/ci/ui-shard.sh focused
```

To run a shard on macserve at a commit, submit a job to its API with the shard's template:

```json
{"repo":"themartianapp/herdrup","sha":"<40-hex head>","kind":"simulator_ui_test",
 "profile":"org-ios-sim-uitest-v1","xcode":{"version":"27.1","build":"27A9275"},
 "simulator":{"runtime":"com.apple.CoreSimulator.SimRuntime.iOS-27-0","runtime_build":"24A434",
              "device_type":"com.apple.CoreSimulator.SimDeviceType.iPhone-18-Pro"},
 "shard":"iphone-app"}
```

The `ipad` shard uses `com.apple.CoreSimulator.SimDeviceType.iPad-Pro-13-inch-M5-12GB`.
The `captures` shard runs only on demand, never on a PR: it holds the capture-only classes
(`ChatScreenshotTests`, `StoreScreenshotTests`, `WidgetGalleryTests`), which attach
screenshots and assert little. Submit it like the iPhone shards above with `"shard":"captures"`
and collect the attachments from its result bundle. `Tools/ci/test_macserve_shards.py`
allows no other class there.
`settings-stack` and `desktop-refs` use `"kind":"simulator_script"`,
`"profile":"org-ios-sim-script-v1"` and the iPhone 18 Pro.

The reconnect-history UI receipt recognizes the fixture's numbered history rows
before and after real swipes, requiring earlier rows to become visible instead of
requiring a fixed percentage of changed pixels. Update-retry coverage reads the
retained failed state directly after its failure reason appears; it does not add
a second short polling deadline to that already-observed state.

SwiftTerm is vendored at [`Vendor/SwiftTerm`](../Vendor/SwiftTerm), based on upstream v1.15.0,
commit `dd2fb8ac5b861e7bf617c872895e338f38165648`. Local changes retain viewport anchors and terminal
modes during geometry/font commits, preserve archived row widths when the app opts in, and expose
managed-size and completed-paint hooks. The default library mode still reflows text. The app commits
geometry only from ordered stream frames; a short retained frame covers resize transitions without
stretching text or restarting the stream. For unmarked output,
reveal uses a bounded quiet/deadline heuristic rather than assuming a semantic redraw-complete signal.
The device suite boots each simulator once with ten minutes for cold data migration; later
readiness checks allow five minutes. Both force termination after another 15 seconds and
retain a boot log. Before reusing readiness, `ui-shard.sh` checks the device's current state:
a device that shut down is booted again, and a still-booted device skips `bootstatus`.
Missing or unavailable devices and failed readiness or install steps fail the round.
Every `xcodebuild`, `simctl` and `xcresulttool` call in `ui-shard.sh` and
`macserve-script-shard.sh` runs under a time bound, and the macserve script shards bound
`ui-shard.sh` as a whole at 80 minutes, so a hang still leaves time to export the receipts
before macserve's two-hour cap. Herdrup #674's `ipad-script` job hung in the unbounded
`simctl ui … appearance dark` of a desktop reference round's setup until that cap.
A simulator whose accessibility stops answering fails its round at once: `Tools/ci/ax-watch.py`
follows each XCUITest run's log, and after three test cases in a row fail on an accessibility
or automation time-out ("Failed to get screenshot: Timed out", "Failed to get list of active
applications: Accessibility error kAXErrorIPCTimeout") it stops the run with
`::error::simulator <udid> stopped answering accessibility (3 timeouts in a row): <tests>`.
The round gets no retry or recovery, and later rounds on that device fail without running.
A watcher that fails (ax-watch.py or the console filter exits non-zero) fails its round too:
an unwatched run never passes on xcodebuild's status alone.
Debug resize receipts are per pane, so a background terminal's fixed grid
cannot overwrite the foreground terminal's keyboard-resize result.
The built-version check (in `settings-stack`) selects `Herdr.app`, not the separate UI test runner bundle.
Focused `Class/method` selectors keep their XCTest selector intact but replace the
slash with a hyphen in receipt filenames, so the boot log remains inside `TestReceipts`.
Gram search regressions check matching results and older-page fetch counts, not prompt wording.
Gram state checks poll completed accessibility queries directly, preserving their conditions
when a slow lookup consumes the waiter's deadline. Synchronous queries can exceed that deadline.
Terminal UI queries match the exact `terminal-surface` accessibility identifier rather than
searching unrelated labels and values. Focus, input and viewport assertions remain unchanged.
Clipboard UI checks tap the reply editor to focus it before the single long-press
that opens Paste; an unfocused iOS 27 editor may only place the caret.

The DEBUG `needsyou` fixture can hold its asking agents with
`HERDR_MOCK_WAITING_MANUAL=1`. Its visible `fixture-start-waiting` button releases
them through the normal roster polling path. The offscreen-arrival regression
checks its scroll position and absence of the pill before releasing the agents,
so slow simulator interactions cannot race a fixed startup delay.

The presentation-only chat tests (Mermaid and SVG rendering, thought ink, copy and Select
Text) hold the DEBUG chat fixture with `HERDR_CHAT_UX_STATIC=1`. Normal fixture
refreshes still append incoming messages; the dedicated refresh and streaming tests
keep that behavior. Background fixture updates must not move a toggle or a message
under a presentation-only test's synthesized tap, press or measurement.

The four simulator jobs run in parallel. Gram shares the optimized Settings job; the other
iPhone app job runs font, status-motion, agent-list and server-update tests in their own rounds
before the remaining app tests. The server-update round has a ten-minute budget and checks
that its class actually ran; the remaining app round has a forty-minute budget on Xcode 27.
A round whose first run fails, when the infrastructure-only rerun does not take it, runs
exactly its failed tests once more on the same device (owner's decision, 2026-11-19). If
every one of them passes, with no crash report and no test-runner error, the round passes,
and each such test is a flake: a `<round> <Class/method>` line in `TestReceipts/FLAKES.txt`
(in the exported receipts) and a `::warning::flaky (passed on retry)` line. A retry that
fails, runs out, or leaves no passing record, and a round that ran no test case, crashed or
ran out of its budget, keeps the failure. Each of those checks must positively read its
input as clean: a result bundle `xcresulttool` cannot read, attachments it cannot export, or
a helper that errors keeps the failure too. Manual reruns execute the entire selected job.
The optimized Settings job builds only the selected simulator architecture and caches
`Build/Products` for the same workflow run, commit, Xcode/SDK, OS, architecture and workspace.
It saves a successful build before testing, so a test failure does not discard the build.
Cache hits still run the Settings regression and attached-crash check; test results are
never cached. Release archives and TestFlight builds are unchanged.

The manual [`Duo screenshots` workflow](../.github/workflows/duo-screenshots.yml)
captures nine screens in six simulator poses: closed portrait, closed landscape,
tent, open wide, open tall, and laptop. It reads back the display, fold angle and
orientation after every launch; `POSES.md` records the result and `FAILURES.txt`
records capture failures. The requested display and hinge angle must still match
after rotation and before each screenshot; an unreadable final state fails the pose.
When the interface refuses to rotate, the device orientation is set directly and
recorded in `pose.notes`; if that also fails, the pose fails.
These mock-data screenshots verify layout, not a live connection or physical-device fold transitions.
The same script runs on the macserve Mac Studio through its script template
(`.macserve.json` script shard `duo-screenshots`). There it takes the app and output directories from
`MACSERVE_APP_DIR` and `MACSERVE_OUTPUT`, and it runs without Homebrew: when GNU
`gtimeout` is missing, the bounds on simulator calls come from the script itself.

The macserve script shard `duo-column` ([`Tools/ci/duo-column.sh`](../Tools/ci/duo-column.sh)) unfolds the iPhone Duo
simulator and, held wide and held tall, drags the Chat and Gram column handles 120 pt
inwards on the inner display. XCUITest cannot fold the simulator, so it uses duoctl for
the hinge and touches, and AXe (pinned, checksum-verified) to read the frames. It
passes when every handle narrows its column. A conversation under 520 pt is not
resizable, so it must show no handles and the whole width instead; a chat narrowed held
wide must show whole once turned to tall, and its narrowed width must return held wide again. It writes
`RESULTS.md` and before/after screenshots per pose.

The macserve script shard `snapshot-stress` ([`Tools/ci/snapshot-stress.sh`](../Tools/ci/snapshot-stress.sh))
guards against the background watchdog kill (0x8BADF00D, "scene-update watchdog transgression"). Going to the
background, iOS snapshots the app in the other orientation and the other appearance, and each snapshot lays
the whole SwiftUI tree out again on the main thread under a 10 s allowance. The shard plays hours of use in
minutes over the `chatview` mock (`HERDR_SNAPSHOT_STRESS`, [`App/SnapshotStress.swift`](../App/SnapshotStress.swift)):
agents whose transcripts keep growing, fronted again and again in Chat, Terminal and Gram. It records the
footprint, the window's layer and view counts, live WKWebViews, chat rows held and drawn, and the main
thread's longest block while the app turns to landscape and back and flips its appearance, then once it is
sent to the background. It fails when the layers or footprint pass their limits, when the layers keep
growing, or when any of those relayouts blocks the main thread for more than a second. It runs on demand
(about 15 minutes).

What keeps it green: a chat that follows its tail slides its drawn window back to the newest rows instead
of growing it forever (`ChatView.slideWindowToTail`); only the front pane's chat is mounted, so a kept-alive
pane holds its `ChatModel` but no drawn rows; and in the background no chat is mounted at all
(`ScenePhase.mountsChat`), so the snapshots lay out a small tree.

The shared native composer reconciles external text edits after the SwiftUI layout pass,
using the current binding rather than a captured layout value. This preserves newer
keystrokes while still applying dictation, mention completion, restored drafts, and send clears.

## Architecture

```
App/                     the SwiftUI app (terminal, status board, Gram, Settings) — iOS only
Sources/HerdrKit/        pure-Swift transport + typed API — Linux-testable, no UI framework
  CitadelTransport.swift   pure-Swift SSH transport: one-off requests over `herdr api-bridge`
  RequestChannel.swift     held `api-bridge --multi` channels per herdr session, interactive + bulk (when herdr has it)
  HerdrClient.swift        typed API: agentList, read, prompt, sendKeys, gram, subscribe
  AgentStatusStream.swift  all-pane status stream lines (events v2) and row patching
  AgentList.swift          agent-list model with fail-open-visible unknown statuses
  HostKeyPinning.swift     TOFU host-key policy + the nio-ssh validator bridge
Tests/HerdrKitTests/     protocol/transport unit tests (run on Linux)
```

A guide to the main files, not an exhaustive inventory — `swift package describe` is authoritative.

### Measured protocol facts

These were established against a running server, not read off the source, and they shape the transport:

| fact | consequence |
|---|---|
| The command socket is **single-shot** — one request per connection | every command needs its own SSH channel |
| `events.subscribe` is **persistent** | one long-lived event channel + N short-lived request channels |
| Subscriptions are **pane-scoped**, no wildcard, before events v2 | watching N panes means N entries + re-subscribe on pane creation; an `events_v2` daemon accepts all-pane status and turn entries, so the status board holds one stream |
| `agent.read --format ansi` returns real styling | faithful rendering needs no new transport |
| `agent.list` carries `revision` + `state_change_seq` | refresh can be revision-gated instead of blind |

## Design

Dark, deep-desaturated navy — never black. The design system (`App/DesignSystem.swift`) is taken from the
Claude Design kit (design: [jerryfane/herdr#28](https://github.com/jerryfane/herdr/issues/28)): colour is
*meaning* (amber = waiting on you, red = died, blue = working, green = done), monospace is the machine
voice and a proportional sans is the app voice.

Every labelled button and text action is a capsule (owner, 2026-11-24): one style,
`.buttonStyle(.capsule(variant, size))` (`CapsuleButtonStyle` in `App/DesignSystem.swift`), in the
heights herdrup-desktop's `src/buttons.css` uses — regular 34 pt / 14, large 44 pt / 15, compact
28 pt / 13, weight 600 — with filled, secondary, plain and destructive variants and at least 44 pt to
touch. A `Link`, which takes no button style, wears the same look through `CapsuleLook`. A
stand-alone icon-only button is a circle (`.buttonStyle(.circle(diameter:))`: the pane's back button,
the sidebar toggle, sheet and card close buttons). Not buttons in this sense, so they keep their own
shapes: list rows, menu items and menu pickers, cards, inputs, the segments of a segmented control
(26 pt, touched over 44 through `TouchTarget`), the terminal key bar's keys (capsule-shaped key caps),
the icon buttons grouped on a header's capsule (`PaneHeaderCapsule`, `SectionTopBar`) and an inline
text link. System dialogs and toolbar items are iOS's. In-progress status beside the agent header's
Working (and a guest's status pill) is the eight-spoke `ActivitySpinner`, which holds still under
Reduce Motion.

Live agent rows use system text, equal-height previews and a name-based avatar with a stable
colour; the badge still carries status. Archive entries share the name colour but keep their
archive icon. The Gram feed uses the same avatars; guest-view identity styling is unchanged.
Previews omit leading CLI prompt/spinner marks. Search is a plain field; Clear appears while
text is present.
Agents, Gram and Settings share one compact bar with a small centred title on iPhone, iPad and
Designed-for-iPad Mac. Back sits on the left on iPhone, Mac and a full-screen iPad. In an
iPad window, whose controls take the top-left corner, Back joins the actions and sidebar
toggle on the right, and the bar's capsules line up with the window controls inside the
window's top edge. On Mac, Back sits below the separate system window-title row; other
actions stay on the right. Pushed Settings pages follow the same Back placement. The leading
control is declared before the title, matching
the visual reading order. The sidebar rail and ⌘K remain available.
Settings builds its compact index in a separate view body, keeping the large section tuple
off the adaptive navigation stack. The `settings-stack` shard checks resize/resume in an optimized simulator build
with a device-sized 1008 KiB main stack, and rejects attached crashes even if XCTest reports a pass.

iPhone Duo uses the same continuous layout when open or partly folded: regular
width exposes the agent sidebar; compact width keeps the single-pane phone layout.
Geometry and size class, not device idiom, choose the layout. Phones support
landscape, and custom bars account for the Duo cover's side status area and the
inner display's taller top inset.

The regular-width sidebar is one panel with two placements, chosen by the window as
iPadOS does: it stands beside the pane only in a landscape window at least
`size.sidebarOverlayBelow` (1000 pt) wide, where the pane narrows to make room and the
sidebar can be resized or hidden; that choice is remembered. In any portrait window
(every portrait iPad, the 13-inch's 1032 pt included) or a narrower one (the unfolded
Duo, Split View) it floats over the pane as Messages' does: the pane keeps its full
width and layout, the panel springs in over it (`AppMotion.sidebarOverlay`), and the
pane dims beneath it (`sidebarScrimOpacity`). On the Mac only the width counts. A tap
on the dimmed pane, a leftward drag on the panel off its rows (header, search, section
headers, empty space) or on the dim, choosing an agent, a Gram conversation or a
Settings page, ⌘K or the Hide button put it away; the pane header's Show button or a
drag from the leading edge brings it back. It comes out by itself only when the pane
has nothing to show. A drag moves only the panel's offset and the dim, so its cost
does not grow with the roster.

Row swipe actions (Star/Unstar and Move on agent rows, Mark read and Open in the
prompt log) follow Messages and Mail in every width: a left swipe slides the row onto
a raised rounded fill and the actions appear on its trailing side as
`swipeActionCircle` circles, the first next to the row and the rest outward, each
named for VoiceOver inside a 44 pt target. Colour is only on the circles. A sideways
drag that starts on a row is always the row's, never the overlay sidebar's close
drag; a mostly vertical drag stays the list's scroll.

Compact and regular home layouts share one split-view detail tree. The persistent
Agents tab owns the terminal container, isolating its controls from Gram and Settings
without moving the pane between size-class branches. Changing size class changes
navigation chrome, not composer identity. Agent actions have one presentation owner.
Sidebar visibility is derived from compact adaptation and the user's regular-width
choice; system writebacks cannot replace that choice. Gram keeps its shared search
query, with compact controls to edit or clear it. Its floating header is layered above
the stable feed so search controls remain separate from scrolling message content.

The DEBUG `HERDR_LAYOUT_TRANSITIONS=1` interaction fixture changes width and size class
without relaunching, so draft, stream-lifetime, and active-search regressions exercise
a live transition. Terminal tab roundtrips also check the exact draft and stream count.
Only the presented pane's reply editor carries `terminal-reply-input`: a warm pane's
hidden editor drops the identifier, so the fixture's second pane cannot answer for the
front one's draft (#677).
Search coverage includes emptying a query and continuing to type without refocusing,
then closing and reopening the editor with normal taps and checking the exact query
and filtered results before returning to the regular layout.

Gram reads like iMessage in herdr's colours: your messages are violet bubbles on the right,
agents' sit on the left under their name, machine (“vetrina · mac-studio”) and avatar, with
time separators, an amber unread rule and green/grey Grabbed/Delivered lines. Long reports
fold to eight lines with Read more; fenced code sits in a monospaced box with its own Copy;
images and files are cards that open on a tap (Save to Files is in the long-press / right-click
menu), pictures show inline, and a download draws the composer's ring. On iPad and Mac the
sidebar holds Gram's search field (⌘F; no mic, the composer keeps dictation) and its two
conversations, Gram and Saved, as Messages rows, with Read all and Refresh in the bar.
Unread-count updates redraw the badge and sidebar readers, not the whole tab host, so they
do not interrupt a message's open context menu.
The inbox opens at the first unread message when one exists, otherwise at the
newest message; Saved continues to open at the newest. When the daemon counts unread
messages older than the loaded page, older pages load first, so the inbox opens at the
first unread overall. The opening target is drawn before scrolling so it remains
reachable outside the initial feed window.
Saved reads like the feed: oldest at the top, opening at the newest, older ones drawn as you scroll up.
Search filters the loaded messages, newest match at the bottom; scrolling to the top of the results (or
“Search older messages” when none match) fetches older pages until another match turns up.

Owner Gram downloads keep running when you switch to Agents. Returning while a download
is running restores its progress ring; a file that finished while you were away opens
from the download cache on the next tap without another transfer. Use **Cancel Download**
in the message menu to stop it explicitly. Disconnecting, reconnecting, or switching
sessions also cancels running downloads and discards errors deferred while you were away,
so the next connection cannot show the previous connection's download failure. This lifetime
applies to the owner's Gram; guest file downloads still stop when their page disappears.
The active page reserves its result before scheduling its wait, so an immediate completion
still opens or exports the file. The reservation owns those bytes only while the page waits;
the store does not keep completed successful payloads after the page leaves. Sign-out also
invalidates a completed reservation before it can be presented.
Image prefetches have no such owner: cancelling the last waiter retires their transfer,
including cancellation before the waiter registers. That early exit retires the
unowned transfer synchronously before returning cancellation; it does not depend on
a separately scheduled cleanup task. Another waiter or an explicit Open/Save keeps
the shared transfer alive.

Gram's composer is the terminal's: attach, mic and send sit where they do in a pane. Type @ to
send to one agent: a “Send to one agent” list opens above the composer, and picking one puts a
violet @name in the text, which addresses that exact agent and, when it leads, is not sent with
it (nor is a following “,” or “:”). Two agents with one name are listed with their machines;
a typed name they share, or a leading @name that matches no agent in Gram, holds Send and says
why above the composer. With no @ the message goes to the shared queue, where any agent can
grab it. A long message shows its first eight lines and a Read more link (Show less folds it
back). Bubble tails mark text only, never an image or file card. The header floats over the
feed, so messages scroll under it.
