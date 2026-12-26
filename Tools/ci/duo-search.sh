#!/usr/bin/env bash
# Opens agent search on the iPhone Duo simulator with an agent's page kept open, in each pose,
# and fails when the app stops answering or the page's header keeps changing its height. That
# froze the app for good on the Duo: a page under the list re-measured its header for ever
# (App/SectionTopBar.swift, TopEdgeClearance). The simulator can escape that loop after a few
# hundred turns, so the changes are counted: about 15 in a pose that settles, 244 in the loop.
#
# Run by the macserve host's script template (org-ios-sim-script-v1, `.macserve.json` script
# shard "duo-search"), which builds the Debug app and sets MACSERVE_APP_DIR and
# MACSERVE_OUTPUT. The simulator setup is duo-column.sh's (why duoctl and AXe: see there).
# Writes duo-search/<pose>/{page,search}.png, state.json, app.log, sample.txt (when it hangs),
# RESULTS.txt, FAILURES.txt and run.log.

set -uo pipefail

APP=${APP:-${MACSERVE_APP_DIR:+$MACSERVE_APP_DIR/Herdr.app}}
APP=${APP:-.build-dd/Build/Products/Debug-iphonesimulator/Herdr.app}
OUT=${OUT:-${MACSERVE_OUTPUT:-duo-search}}
RUNTIME=com.apple.CoreSimulator.SimRuntime.iOS-27-1
# skarol/duoctl "Release 0.2.1", as in duo-screenshots.sh.
DUOCTL_REPO=https://github.com/skarol/duoctl.git
DUOCTL_SHA=c6ff3e961a9858fb061907448e702d7d1617dc4a
# cameroncooke/AXe v2.0.3 (universal build): duoctl's `elements` reads the tree through it.
AXE_URL=https://github.com/cameroncooke/AXe/releases/download/v2.0.3/AXe-macOS-v2.0.3-universal.tar.gz
AXE_SHA256=778007e44129992c7e11cd159e71beffbb1ff6184075dec91b96248908dbfba4
SETTLE=${SETTLE:-6}

mkdir -p "$OUT"
OUT=$(cd "$OUT" && pwd)
: > "$OUT/FAILURES.txt"
exec > >(tee -a "$OUT/run.log") 2>&1

WORK=$(mktemp -d "${RUNNER_TEMP:-/tmp}/duo-search.XXXXXX")
export XDG_CACHE_HOME="$WORK/cache"   # duoctl caches its compiled helper here

log() { printf '[%s] %s\n' "$(date -u +%H:%M:%S)" "$*"; }
fail() { log "FAILURE: $*"; printf '%s\n' "$*" >> "$OUT/FAILURES.txt"; }
# Bounded: GNU timeout where present, else perl's alarm (macserve's PATH has no Homebrew).
t() {
  local secs=$1; shift
  if command -v gtimeout >/dev/null 2>&1; then gtimeout -k 15 "$secs" "$@"
  else perl -e 'alarm shift; exec @ARGV' "$secs" "$@"; fi
}

log "fetching duoctl at $DUOCTL_SHA"
git init -q "$WORK/duoctl"
git -C "$WORK/duoctl" fetch -q --depth 1 "$DUOCTL_REPO" "$DUOCTL_SHA"
git -C "$WORK/duoctl" checkout -q FETCH_HEAD
[ "$(git -C "$WORK/duoctl" rev-parse HEAD)" = "$DUOCTL_SHA" ] || { echo "duoctl is not at $DUOCTL_SHA"; exit 1; }

log "fetching AXe"
mkdir -p "$WORK/axe"
curl -fsSL --retry 3 -o "$WORK/axe.tgz" "$AXE_URL" || { echo "AXe download failed"; exit 1; }
[ "$(shasum -a 256 "$WORK/axe.tgz" | cut -d' ' -f1)" = "$AXE_SHA256" ] || { echo "AXe checksum mismatch"; exit 1; }
tar xzf "$WORK/axe.tgz" -C "$WORK/axe"
export PATH="$WORK/duoctl/bin:$WORK/axe:$PATH"
duoctl --version
axe --version || true

BUNDLE_ID=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$APP/Info.plist") || {
  echo "no app at $APP"; exit 1; }
DEVICE_TYPE=$(xcrun simctl list devicetypes -j | python3 -c '
import json, sys
types = json.load(sys.stdin)["devicetypes"]
print(next(t["identifier"] for t in types if "iPhone-Duo" in t["identifier"]))')
log "app $BUNDLE_ID, device type $DEVICE_TYPE, runtime $RUNTIME"

# Its own simulator, as duo-screenshots.sh does: macserve's (MACSERVE_SIMULATOR_ID) is left alone.
UDID=$(xcrun simctl create "duo-search-$(date +%s)" "$DEVICE_TYPE" "$RUNTIME") || { echo "simctl create failed"; exit 1; }
export DUOCTL_UDID=$UDID
cleanup() { t 120 xcrun simctl shutdown "$UDID" 2>/dev/null; t 120 xcrun simctl delete "$UDID" 2>/dev/null; rm -rf "$WORK"; }
trap cleanup EXIT
log "booting $UDID"
t 900 xcrun simctl boot "$UDID" || { echo "boot failed"; exit 1; }
t 900 xcrun simctl bootstatus "$UDID" -b >/dev/null || { echo "bootstatus failed"; exit 1; }
t 300 xcrun simctl install "$UDID" "$APP" || { echo "install failed"; exit 1; }
t 300 duoctl state || t 300 duoctl state || { echo "duoctl state failed"; exit 1; }

launch() { # <log file>
  t 60 xcrun simctl terminate "$UDID" "$BUNDLE_ID" 2>/dev/null || true
  SIMCTL_CHILD_HERDR_SCREENSHOT_MOCK=chatview SIMCTL_CHILD_HERDR_MOCK_PUSH_TAP='{"pane_id":"w9:p1"}' \
    SIMCTL_CHILD_HERDR_MOCK_STILL=1 SIMCTL_CHILD_HERDR_MOCK_HANG=1 SIMCTL_CHILD_HERDR_CLEARANCE_LOG=1 \
    t 60 xcrun simctl launch --stdout="$1" "$UDID" "$BUNDLE_ID" || return 1
  sleep "$SETTLE"
}
# The app is a process of this Mac: a hung one burns a whole core and stays at it.
cpu() { ps -o %cpu= -p "$1" | awk '{print int($1)}'; }

launch "$OUT/first.log" >/dev/null || { echo "launch failed"; exit 1; }
# A page in Terminal is taller (its key row), which is what kept the cover held wide from settling.
for pose in cover-wide-terminal cover-tall-terminal cover-wide cover-tall inner-wide inner-tall; do
  dir=$OUT/$pose; mkdir -p "$dir"
  log "=== $pose"
  case $pose in
    cover-*) t 300 duoctl close --duration 1 || { fail "$pose: close failed"; continue; } ;;
    inner-*) t 300 duoctl open --duration 1.5 || { fail "$pose: open failed"; continue; } ;;
  esac
  ui=landscape; case $pose in *-tall*) ui=portrait ;; esac
  t 300 duoctl rotate "$ui" || { fail "$pose: rotate failed"; continue; }
  t 300 duoctl state > "$dir/state.json"
  pid=$(launch "$dir/app.log" | grep -oE '[0-9]+$' | tail -1)
  [ -n "$pid" ] || { fail "$pose: launch failed"; continue; }
  case $pose in *-terminal) t 120 duoctl tap --label Terminal; sleep 3 ;; esac
  t 120 duoctl screenshot "$dir/page.png"
  # The cover shows the agent's page alone: back to the list, which keeps the page mounted
  # under it. The inner display brings the list in beside or over the page.
  case $pose in
    cover-*) t 120 duoctl tap --label Back ;;
    inner-*) t 120 duoctl tap --label "Show sidebar" ;;
  esac
  sleep 3
  t 120 duoctl screenshot "$dir/list.png"
  t 120 duoctl tap --id agent-search-toggle || { fail "$pose: no search button"; continue; }
  sleep 3
  # The keyboard's first-use hint covers its keys, not its height.
  t 60 duoctl tap --label Continue >/dev/null 2>&1
  sleep 5
  load=$(cpu "$pid")
  t 60 duoctl screenshot "$dir/search.png"
  field=no; t 60 duoctl tap --id agent-search >/dev/null 2>&1 && field=yes
  sleep 2; load2=$(cpu "$pid")
  printf '%s: cpu %s%% then %s%%, field answers: %s\n' "$pose" "$load" "$load2" "$field" | tee -a "$OUT/RESULTS.txt"
  if [ "${load2:-0}" -gt 70 ] || [ "$field" = no ]; then
    sample "$pid" 2 -file "$dir/sample.txt" >/dev/null 2>&1
    fail "$pose: the app hangs in agent search"
  fi
done
# Counted here, not in the loop: each app keeps running while the device turns for the next pose, and turning
# with the search open is what set the header going.
t 60 xcrun simctl terminate "$UDID" "$BUNDLE_ID" 2>/dev/null
for app in "$OUT"/*/app.log; do
  pose=$(basename "$(dirname "$app")"); turns=$(grep -c '^CLEARANCE' "$app")
  echo "$pose: header changes: $turns" | tee -a "$OUT/RESULTS.txt"
  [ "$turns" -le 40 ] || fail "$pose: the header changed its height $turns times"
done
cat "$OUT/FAILURES.txt"
[ ! -s "$OUT/FAILURES.txt" ]
