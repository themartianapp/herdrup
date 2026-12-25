#!/usr/bin/env bash
# Runs one simulator shard of the device suite on any Mac, in rounds with measured budgets,
# boot checks, one infrastructure-only rerun and one retry of a round's failed tests. The
# caller has built the app and test bundles into .build-dd (build-for-testing) and exported
# IPHONE_UDID, IPAD_UDID and, for desktop-refs and focused reference runs, IPAD11_UDID
# (`eval "$(python3 Tools/ci/pick-simulators.py)"` picks them).
#
# The shard names and classes are .macserve.json's, where macserve runs them as PR checks:
#   - iphone-terminal, iphone-app and ipad are its ui_test shards. macserve's simulator
#     UI-test template runs each as one xcodebuild test run of the listed classes on one
#     simulator (mac-evidence/org-ios-sim-uitest-v1/<shard>). Here the same classes run in
#     rounds, for a local or diagnostic run of that shard.
#   - desktop-refs and settings-stack are its script shards
#     (mac-evidence/org-ios-sim-script-v1/<shard>): Tools/ci/macserve-desktop-refs.sh and
#     Tools/ci/macserve-settings-stack.sh run Tools/ci/macserve-script-shard.sh, which creates
#     the iPads the shard needs and runs that shard as it is.
#
#   iphone-terminal  TERMINAL_CLASSES, then HerdrFontTests (macserve: the `font` shard), PagingTests, GramTests and
#                    CachedHomeTests in rounds of their own, on iPhone
#   iphone-app       ChatViewTests, StatusMotionTests, the guest classes and ChatUXSmokeTests
#                    in rounds of their own, then every other HerdrUITests class on iPhone
#   ipad             iPad-specific rounds, then AgentListChromeTests, on iPad
#   settings-stack   three things the UI-test template cannot run, each with the job's own
#                    checkout: the iPad Settings resize/resume regression on an optimized
#                    Distribution build with the device-sized stack (herdrup#416), with its
#                    crash check; the SwiftTerm UIKit API tests (their own package scheme) on
#                    iPad and iPhone; and, in macserve-script-shard.sh, the built Herdr.app's
#                    version against project.yml's MARKETING_VERSION
#   desktop-refs     Herdrup Desktop's references on both iPads (dark, status bar pinned by
#                    simctl): 58 tests, about 19 min, a script shard of their own
#   focused          ONLY_SUITE on ONLY_DEVICE: iphone, ipad, or ipad-pro-13 for the references
#
# The iPhone rounds are complementary BY CONSTRUCTION here: iphone-terminal runs exactly
# TERMINAL_CLASSES plus its listed classes, while iphone-app skips those same identifiers, so
# a new test class lands in iphone-app without anyone listing it. A misspelled or renamed
# entry would silently drop that class, so iphone-terminal fails unless its result bundles
# show every listed class executed tests. .macserve.json lists classes explicitly instead;
# Tools/ci/test_macserve_shards.py fails when a test class is in no macserve shard.
set -uo pipefail

shard="${1:?usage: ui-shard.sh iphone-terminal|iphone-app|ipad|settings-stack|desktop-refs|focused}"
TERMINAL_CLASSES=(TerminalControlTests TerminalResizeTests TerminalSearchTests TerminalSelectionTests TerminalDropTests)
SIM_STATE="$(cd "$(dirname "$0")" && pwd)/sim-state.py"
XCRESULT_TESTS="$(dirname "$SIM_STATE")/xcresult-tests.py"
BUILD_PROGRESS="$(dirname "$SIM_STATE")/build-progress.py"
mkdir -p TestReceipts
SIM_TMP=$(mktemp -d)

# GNU timeout, or Tools/ci/timeout.py, never another `timeout` (timeout-bin.sh says why).
# shellcheck source=Tools/ci/timeout-bin.sh
. "$(dirname "$SIM_STATE")/timeout-bin.sh"

# xcbeautify where installed, for a readable console; the raw log is always tee'd first.
beautify() {
  if command -v xcbeautify >/dev/null 2>&1; then xcbeautify; else cat; fi
}

# bounded SECONDS COMMAND...: runs COMMAND, TERMs it after SECONDS (KILL 5 s later).
bounded() {
  local seconds="$1"
  shift
  "$TIMEOUT_BIN" --signal=TERM --kill-after=5s "${seconds}s" "$@"
}

PROJECT=(-project Herdr.xcodeproj -scheme Herdr
  -derivedDataPath .build-dd -clonedSourcePackagesDirPath SourcePackages
  CODE_SIGNING_ALLOWED=NO)

# Build the optimized simulator products; tests use the generated .xctestrun below.
# Only the selected simulator architecture runs this test. Distribution otherwise builds
# an unused x86_64 copy on the arm64 hosted runner (baseline 38829646885).
SETTINGS_PROJECT=(-project Herdr.xcodeproj -scheme Herdr -configuration Distribution
  -derivedDataPath .build-dd-settings-stack -clonedSourcePackagesDirPath SourcePackages
  ENABLE_TESTABILITY=YES 'SWIFT_ACTIVE_COMPILATION_CONDITIONS=$(inherited) DEBUG'
  ONLY_ACTIVE_ARCH=YES CODE_SIGNING_ALLOWED=NO)

recorder=
# BOUNDED: SIGINT asks the recorder to finish the video; one that never exits is killed
# after 60 s. Run 40728450580's iPad shard (Xcode 27.1) logged "simulator ... failed to
# become ready within 5m" for iPadResize while recordVideo ran, then nothing for four hours
# until the 255m job timeout: its receipts hold a 0-byte terminal-resize-iPad.mp4 next to
# an unfinished terminal-resize-iPad.mp4.sb-* temp file, so the recorder never exited and
# the old bare `wait` here never returned.
stop_recording() {
  if [ -n "$recorder" ]; then
    kill -INT "$recorder" 2>/dev/null || true
    local waited=0
    while kill -0 "$recorder" 2>/dev/null && [ "$waited" -lt 60 ]; do
      sleep 1
      waited=$((waited + 1))
    done
    if kill -0 "$recorder" 2>/dev/null; then
      echo "::warning::screen recorder $recorder did not stop within 60 s of SIGINT; killed (video incomplete)"
      kill -KILL "$recorder" 2>/dev/null || true
    fi
    wait "$recorder" 2>/dev/null || true
    recorder=
  fi
}
trap stop_recording EXIT

# Bound the entire boot request + readiness wait, not just xcodebuild. A stuck
# CoreSimulator must leave time for receipt upload. TERM gets 15 s before KILL.
# First-boot data migration took 5m41s in run 38916529804. Each device's first (cold)
# boot gets 10m; later readiness checks of the same device keep the shorter 5m.
# Per device, because a shard can cold-boot several: desktop-refs both iPads.
cold_booted=" "
# Devices that bootstatus reported ready earlier in this job. Do not repeat bootstatus
# for a still-booted device: on Xcode 27, with the screen recorder running, the second
# readiness check of an iPad that had just been reported ready hung its whole 5m in three
# focused iPad runs in a row (40828227115, 40834877074 with empty logs; 40839462725, whose
# stamped log shows the hang is the first command, `simctl list devices`, and a 60 s
# bounded `simctl list` before it timed out too). This cache is not current device state:
# run 40994033942 saw cached-ready iPhones shut down before later installs. Reuse the
# bounded service probe below before returning readiness to any caller.
ready_devices=" "
# After bootstatus reports a device ready (and the screen recorder starts), CoreSimulator
# can stop answering every simctl request for minutes on Xcode 27: the ipad shard of
# 40827550901 waited 3.5 min for its second readiness check to print anything; focused
# iPad runs waited past 5m in that check (above) and, with the check skipped, in
# `simctl install` (40844294026, and 40822219713 / 40823615938 with no recorder at all).
# So readiness includes waiting until the service answers a cheap query, before install
# or any other simulator operation. Each probe is bounded so a wedged one is abandoned,
# and the busiest processes are logged while the service is silent. Free when it answers.
service_settle_budget=900
wait_for_simulator_service() {
  local log="$1" udid="$2" start probe=0 device_status
  simulator_device_state=
  start=$(date +%s)
  while :; do
    probe=$((probe + 1))
    if "$TIMEOUT_BIN" --signal=TERM --kill-after=5s 30s xcrun simctl list devices --json >"$SIM_TMP/devices.json" 2>>"$log"; then
      echo "$(date -u +%FT%TZ) CoreSimulator answered after $(( $(date +%s) - start )) s ($probe probes)" | tee -a "$log"
      device_status=0
      simulator_device_state=$(python3 "$SIM_STATE" device "$SIM_TMP/devices.json" "$udid" 2>>"$log") || device_status=$?
      if [ "$device_status" -eq 3 ]; then
        simulator_device_state=Unavailable
        echo "::error::infrastructure: simulator $udid is unavailable, its runtime is gone (actions/runner-images#14946); see $log"
        return 1
      elif [ "$device_status" -ne 0 ]; then
        echo "::error::cannot determine current simulator state for $udid; see $log"
        return 1
      fi
      echo "$(date -u +%FT%TZ) $udid current state: $simulator_device_state" >>"$log"
      return 0
    fi
    if [ $(( $(date +%s) - start )) -ge "$service_settle_budget" ]; then
      echo "::error::CoreSimulator did not answer simctl within ${service_settle_budget}s of the boot; see $log"
      return 1
    fi
    {
      echo "$(date -u +%FT%TZ) probe $probe: simctl list did not answer in 30 s; busiest processes:"
      ps -axo pid,etime,pcpu,rss,comm | sort -k3 -nr | head -8
    } >>"$log" 2>&1
  done
}

# A SIMULATOR RUNTIME CAN BE UNMOUNTED MID-JOB (actions/runner-images#14946 on GitHub's Xcode 27
# image): every booted simulator on it goes down, and every simctl or xcodebuild call on its
# devices fails until it is mounted again. 13 hosted jobs from 2026-10-29 to 2026-11-07 lost
# their runtime and then failed every later round, e.g. 42335785645 ("The iOS 27.2 simulator
# runtime is not available. runtime path not found") and 41841861442 ("Unable to boot device
# because we cannot determine the runtime bundle"). boot_simulator checks each round's
# runtime, and recover_simulator names a lost one as infrastructure, with the mount log. It
# does not remount: that meant `simctl shutdown all` and restarting simdiskimaged and
# CoreSimulatorService, which on a shared Mac (macserve runs two jobs at once) would take
# down every other job's simulators.
runtime_verdict=
# check_device_runtime UDID LOG: 0 when the device's runtime is Ready and mounted and the device
# is available on it, 1 when simctl says otherwise, 2 when simctl did not answer (readiness then
# waits for the service as before).
check_device_runtime() {
  local udid="$1" log="$2" status=0 device_status=0
  runtime_verdict="simctl did not answer"
  if ! bounded 60 xcrun simctl runtime list -j >"$SIM_TMP/runtimes.json" 2>>"$log" \
      || ! bounded 60 xcrun simctl list devices --json >"$SIM_TMP/devices.json" 2>>"$log"; then
    echo "$(date -u +%FT%TZ) runtime check: simctl did not answer in 60 s" >>"$log"
    return 2
  fi
  python3 "$SIM_STATE" runtimes "$SIM_TMP/runtimes.json" "$SIM_TMP/devices.json" "$udid" \
    >"$SIM_TMP/runtime-verdict.txt" 2>&1 || status=1
  sed "s/^/$(date -u +%FT%TZ) runtime: /" "$SIM_TMP/runtime-verdict.txt" >>"$log"
  runtime_verdict=$(grep -v '(ignored)' "$SIM_TMP/runtime-verdict.txt" | paste -sd ';' -)
  # A mounted runtime that CoreSimulator has not matched the device to is lost all the same:
  # probe run 42766613734's device stayed "unavailable, runtime profile not found" after the
  # runtime was mounted again.
  python3 "$SIM_STATE" device "$SIM_TMP/devices.json" "$udid" >>"$log" 2>&1 || device_status=$?
  if [ "$device_status" -eq 3 ]; then
    status=1
    runtime_verdict="$runtime_verdict; $udid is unavailable"
  fi
  return "$status"
}
# The unified log of runtime mounts and unmounts: the evidence of what took a runtime away.
save_runtime_log() {
  local out="$1" minutes="$2"
  bounded 180 log show --last "${minutes}m" --style compact \
    --predicate 'process == "simdiskimaged" OR (process == "CoreSimulatorService" AND (eventMessage CONTAINS[c] "unmount" OR eventMessage CONTAINS[c] "runtime"))' \
    >"$out" 2>&1 || true
}

boot_simulator() {
  local udid="$1" log="$2" status=0 budget=10m simulator_device_state= runtime_status=0
  echo "$(date -u +%FT%TZ) checking simulator readiness for $udid" >"$log"
  # Every round states its runtime's mount on stdout: the job log then shows whether the
  # runtime stayed mounted through the shard.
  check_device_runtime "$udid" "$log" || runtime_status=$?
  if [ "$runtime_status" -eq 1 ]; then
    ready_devices="${ready_devices/ $udid / }"
    echo "::error::infrastructure: the runtime of simulator $udid is not Ready and mounted: $runtime_verdict; see $log"
    return 1
  fi
  echo "$(date -u +%FT%TZ) runtime of $udid: $runtime_verdict"
  case "$ready_devices" in *" $udid "*)
    # Reuse the service-settle query instead of trusting historical bootstatus.
    # Its state result is caller-local, never a second persistent readiness cache.
    if ! wait_for_simulator_service "$log" "$udid"; then
      ready_devices="${ready_devices/ $udid / }"
      return 1
    fi
    if [ "$simulator_device_state" = Booted ]; then
      echo "$(date -u +%FT%TZ) $udid is still Booted: no boot, no bootstatus" | tee -a "$log"
      return 0
    fi
    ready_devices="${ready_devices/ $udid / }"
    echo "$(date -u +%FT%TZ) $udid is Shutdown; invalidated cached readiness" >>"$log"
    ;;
  esac
  case "$cold_booted" in *" $udid "*) budget=5m ;; esac
  cold_booted="$cold_booted$udid "
  # Each step is stamped in the log before it starts: simctl's own output is block-buffered
  # into the pipe and lost when the timeout kills it, which left only empty logs to read.
  "$TIMEOUT_BIN" --signal=TERM --kill-after=15s "$budget" bash -c '
    # Boot only a device that is not booted; bootstatus is the readiness authority.
    # On Xcode 27, `simctl boot` of an iPad that had just finished booting hung with no
    # output: run 40728450580 (iPadResize-boot.log empty, "failed to become ready within
    # 5m") and run 40774306376 with no recorder running ("IPAD-REC-DIAG norec-boot
    # exit=124 secs=307"), while bootstatus on the same iPad answered "Device already
    # booted". Xcode 26 rejected the same call at once ("Unable to boot device in current
    # state: Booted"), which this used to rely on.
    echo "$(date -u +%FT%TZ) simctl list devices"
    if ! xcrun simctl list devices | grep -F "($1)" | grep -qF "(Booted)"; then
      echo "$(date -u +%FT%TZ) simctl boot $1"
      xcrun simctl boot "$1" || true
    fi
    echo "$(date -u +%FT%TZ) simctl bootstatus $1 -b"
    exec xcrun simctl bootstatus "$1" -b
  ' _ "$udid" 2>&1 | tee -a "$log" || status=$?
  if [ "$status" -ne 0 ]; then
    echo "::error::simulator $udid failed to become ready within $budget (exit $status); see $log"
    return 1
  fi
  # Bootstatus alone does not prove CoreSimulator is answering or that the target
  # stayed booted. Settle once here for all consumers, not again during install.
  if ! wait_for_simulator_service "$log" "$udid" || [ "$simulator_device_state" != Booted ]; then
    echo "::error::simulator $udid is not confirmed Booted after boot; see $log"
    return 1
  fi
  # iOS shows a "Speed up your typing by sliding your finger…" tip over the first software
  # keyboard a device brings up. On run 42845538567 (job 129935052849) it covered the
  # keyboard in TerminalSelectionTests, and its blue Continue button counted as selection
  # colour. The device's own preference marks the tip as seen; an erase (recover_simulator)
  # clears it, and every boot sets it again. Set in both domains iOS versions have read it
  # from. Best effort: a device that refuses still runs the round, as it did before.
  for domain in com.apple.keyboard.preferences com.apple.Preferences; do
    bounded 30 xcrun simctl spawn "$udid" defaults write "$domain" DidShowContinuousPathIntroduction -bool true \
      >>"$log" 2>&1 || echo "$(date -u +%FT%TZ) could not mark the keyboard tip as seen in $domain" >>"$log"
  done
  ready_devices="$ready_devices$udid "
}

# Installs the app under test after boot and before xcodebuild's first launch, and fails
# the round if the install fails (herdrup#418). Run 39991292867: on a just cold-booted
# iPhone the first three GramTests timed out acquiring XCTest's background assertion while
# the home screen still showed the app as "Installing…". This only installs: nothing
# launches the app, so each test's first launch is still the real XCTest launch.
# xcodebuild installs the same build again; that install finds the system settled.
# Every round that launches an app through XCUIApplication on a booted simulator does this:
# run_suite (the Debug app) and the iPad Settings regression (the Distribution app).
# swiftterm_api runs package unit tests in a test host, with no app for XCUITest to launch.
# Callers must obtain current readiness through boot_simulator before using simctl.
APP_UNDER_TEST=.build-dd/Build/Products/Debug-iphonesimulator/Herdr.app
SETTINGS_APP_UNDER_TEST=.build-dd-settings-stack/Build/Products/Distribution-iphonesimulator/Herdr.app
install_app_under_test() {
  local udid="$1" log="$2" app="${3:-$APP_UNDER_TEST}" bundle_id start
  if [ ! -d "$app" ]; then
    echo "::error::app under test not found at $app"
    return 1
  fi
  bundle_id=$(bundle_identifier "$app") || {
    echo "::error::cannot read CFBundleIdentifier from $app"
    return 1
  }
  start=$(date +%s)
  echo "$(date -u +%FT%TZ) install $bundle_id from $app on $udid" >"$log"
  if ! "$TIMEOUT_BIN" --signal=TERM --kill-after=15s 5m \
      xcrun simctl install "$udid" "$app" >>"$log" 2>&1; then
    echo "::error::installing $bundle_id on $udid failed or timed out; see $log"
    return 1
  fi
  echo "$(date -u +%FT%TZ) simctl install returned after $(( $(date +%s) - start )) s" >>"$log"
  # simctl install returns when installd is done; the container proves the system has it.
  # 5m, as the install. Run 40728450580 (Xcode 27.1, first install after a cold boot) logged
  # only the install line on two iPhones before "no app container ... (or the query timed
  # out)", 169 s and 204 s after the install began. The query prints the path or an error,
  # so an empty log means the old 1m bound killed it while the simulator was still busy;
  # the same run's other cold-boot install took 186 s against 26-84 s on Xcode 26.
  if ! "$TIMEOUT_BIN" --signal=TERM --kill-after=15s 5m \
      xcrun simctl get_app_container "$udid" "$bundle_id" app >>"$log" 2>&1; then
    echo "::error::$bundle_id has no app container on $udid after install (or the query timed out); see $log"
    return 1
  fi
  echo "$(date -u +%FT%TZ) installed in $(( $(date +%s) - start )) s" | tee -a "$log"
}

# bundle_identifier APP: prints APP's CFBundleIdentifier.
bundle_identifier() {
  /usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$1/Info.plist"
}

# bundle_short_version APP: prints APP's CFBundleShortVersionString.
bundle_short_version() {
  /usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$1/Info.plist"
}

# THE ONE INFRASTRUCTURE RECOVERY OF A ROUND. A round whose simulator could not be prepared
# (runtime, boot, readiness or install failed) or whose test runner died before any test case
# ran, or whose one case never got its app (lost_app_launch), has no test result. It gets
# one recovery and one more attempt; a second infrastructure
# failure, and every failure of a test case that ran, stands. Hosted runs needed each step:
# a lost runtime (above) needs remounting; "Mach error -308 - (ipc/mig) server died" from
# `simctl install` (41524978734, 41402657305, after CoreSimulator was silent for 151-375 s)
# needs the device rebooted; a runner that crashed before its first test (41775711449) and a
# device xcodebuild could not find (41616977089) need both. A device that could not even be
# prepared is also erased, so the retry cold-boots a clean one.
recovered_rounds=" "
recover_simulator() {
  local udid="$1" label="$2" reason="$3" erase="$4" status=0 part
  local log="TestReceipts/$label-recovery.log"
  case "$recovered_rounds" in *" $label "*)
    echo "::error::infrastructure: $label: $reason, after the round's one recovery; see TestReceipts/$label-*"
    return 1
    ;;
  esac
  recovered_rounds="$recovered_rounds$label "
  stop_recording
  # xcodebuild refuses an existing -resultBundlePath, and the retry rewrites the boot and
  # install logs, so the first attempt's evidence moves aside first.
  for part in first.log first.xcresult boot.log install.log; do
    if [ -e "TestReceipts/$label-$part" ]; then
      mv "TestReceipts/$label-$part" "TestReceipts/$label-${part%%.*}-unstarted.${part#*.}"
    fi
  done
  echo "::warning::infrastructure, not a test result: $label: $reason. Recovering $udid and retrying the round once; the first attempt is TestReceipts/$label-*-unstarted.*, the recovery $log"
  echo "$(date -u +%FT%TZ) recovery of $label on $udid: $reason" >"$log"
  check_device_runtime "$udid" "$log" || status=$?
  if [ "$status" -ne 0 ]; then
    echo "$(date -u +%FT%TZ) the runtime of $udid is not confirmed Ready and mounted: $runtime_verdict" | tee -a "$log"
    save_runtime_log "TestReceipts/$label-recovery-runtime-events.log" 60
    echo "::error::infrastructure, not a test result: $label: the runtime of $udid is lost ($runtime_verdict); see $log and TestReceipts/$label-recovery-runtime-events.log"
    return 1
  fi
  echo "$(date -u +%FT%TZ) simctl shutdown $udid" >>"$log"
  bounded 120 xcrun simctl shutdown "$udid" >>"$log" 2>&1 || true
  ready_devices="${ready_devices/ $udid / }"
  if [ "$erase" = erase ]; then
    echo "$(date -u +%FT%TZ) simctl erase $udid" | tee -a "$log"
    if bounded 180 xcrun simctl erase "$udid" >>"$log" 2>&1; then
      # An erased device boots cold again: it gets the cold-boot budget.
      cold_booted="${cold_booted/ $udid / }"
    else
      echo "$(date -u +%FT%TZ) erase failed; booting the device as it is" | tee -a "$log"
    fi
  fi
}

# Steps that need a booted device but install no app (screen recorders, the SwiftTerm package
# tests, the desktop references' device settings): boot, with the one recovery.
ensure_simulator() {
  local udid="$1" label="$2"
  simulator_is_dead "$udid" "$label" && return 1
  boot_simulator "$udid" "TestReceipts/$label-boot.log" && return 0
  recover_simulator "$udid" "$label" "its simulator could not be booted (see the error above)" erase || return 1
  boot_simulator "$udid" "TestReceipts/$label-boot.log"
}

# prepare_round LABEL UDID APP [SETUP]: boots the device, runs SETUP UDID (device settings the
# round needs: desktop_reference_device_setup, settings_device_setup) and installs APP, with
# the round's one recovery when that fails. reprepare_round takes the same arguments and
# does it once, after a recovery rebooted or erased the device, so the settings hold again.
prepare_round() {
  local label="$1" udid="$2" app="$3" setup="${4:-}"
  simulator_is_dead "$udid" "$label" && return 1
  reprepare_round "$label" "$udid" "$app" "$setup" && return 0
  recover_simulator "$udid" "$label" "its simulator could not be prepared (see the error above)" erase || return 1
  reprepare_round "$label" "$udid" "$app" "$setup"
}
reprepare_round() {
  local label="$1" udid="$2" app="$3" setup="${4:-}"
  boot_simulator "$udid" "TestReceipts/$label-boot.log" || return 1
  if [ -n "$setup" ] && ! "$setup" "$udid"; then
    echo "::error::$label: $setup failed on $udid"
    return 1
  fi
  install_app_under_test "$udid" "TestReceipts/$label-install.log" "$app"
}
# The optimized Settings regression starts from a fresh install of its Distribution app.
settings_device_setup() {
  bounded 120 xcrun simctl uninstall "$1" com.jerryfane.herdr 2>/dev/null || true
  bounded 120 xcrun simctl uninstall "$1" com.jerryfane.herdr.uitests.xctrunner 2>/dev/null || true
}

# settings_device_run XCTESTRUN: the Settings regression on the iPad, once.
# -collect-test-diagnostics never: on a simulator launch failure (e.g. j_445b9a4c, j_6ec65d95,
# j_c0873b4c), Xcode's default on-failure `simctl diagnose` copies 100+ MB of host CoreSimulator
# logs into Staging/1_Test/Diagnostics/simctl_diagnostics/ silently for >10m until macserve's
# stall watchdog kills the job before xcresult finalizes. App crash reports (.ips) remain
# attached to the test action.
settings_device_run() {
  watched_test_run TestReceipts/settings-device-stack-first.log 40m \
      xcodebuild test-without-building -xctestrun "$1" \
      -destination "platform=iOS Simulator,id=$IPAD_UDID" \
      -parallel-testing-enabled NO \
      -collect-test-diagnostics never \
      -test-timeouts-enabled YES \
      -default-test-execution-time-allowance 300 \
      -maximum-test-execution-time-allowance 600 \
      -resultBundlePath TestReceipts/settings-device-stack-first.xcresult \
      -only-testing:HerdrUITests/SettingsTests/testCompactSettingsSurviveResizeAndResume
}

# Prints one -only-testing argument per failed Class/method test case in an .xcresult.
failed_tests() {
  bounded 300 xcrun xcresulttool get test-results tests --path "$1" 2>/dev/null | python3 "$XCRESULT_TESTS" failed-tests
}

# Succeeds only when a round executed no test case at all: its log has no XCTest start or
# result line and its result bundle records no Class/method test case. The runner-error pseudo
# case (see failed_tests) does not count as a test. A bundle that cannot be read counts
# as "tests may have run", so a round that ran a test is never treated as unstarted.
ran_no_test_case() {
  local log="$1" bundle="$2"
  if grep -qE "^Test Case '.*' (started\.|(passed|failed|skipped) \()" "$log"; then
    return 1
  fi
  bounded 300 xcrun xcresulttool get test-results tests --path "$bundle" 2>/dev/null | python3 "$XCRESULT_TESTS" ran-none
}

# Succeeds only when a one-case round failed because CoreSimulator lost the app's launch: the
# case has exactly one error, and it is app.launch()'s "did not return a process handle nor
# launch error" (j_a2260428, j_60e47a86) in the launch helper (Support/Launch.swift), so the
# test checked nothing. The same error from a later line, as at app.activate(), comes after
# checks and stands. An app that dies while
# it starts could read the same, so a crash report attached to the case, or attachments that
# cannot be read, keep the failure.
lost_app_launch() {
  local log="$1" bundle="$2" crash_check="$3" errors
  [ "$(grep -cE "^Test Case '.*' started\." "$log")" -eq 1 ] || return 1
  errors=$(grep -E ': error: -\[' "$log") || return 1
  [ "$(printf '%s\n' "$errors" | wc -l)" -eq 1 ] || return 1
  case "$errors" in
    */Launch.swift:*"Failed to get launch progress"*"did not return a process handle nor launch error"*) ;;
    *) return 1 ;;
  esac
  bounded 600 xcrun xcresulttool export attachments --path "$bundle" --output-path "$crash_check" >/dev/null || return 1
  [ -d "$crash_check" ] && [ -z "$(find "$crash_check" -name '*.ips')" ]
}

# A SIMULATOR WHOSE ACCESSIBILITY STOPPED ANSWERING FAILS ITS ROUND AT ONCE. Herdrup #674's
# ipad-script job j_1b3bd71b: five DesktopReferenceShots cases in a row failed after 150-170 s
# each on "Failed to get screenshot: Timed out while requesting screenshot." or "Failed to get
# list of active applications: Accessibility error kAXErrorIPCTimeout", the round and the
# next ran out their 15m and 20m budgets on the same iPad, and the job then hung in an
# unbounded simctl call until macserve's 2 h cap. Every XCUITest run of a round now runs
# under watched_test_run: ax-watch.py follows its log, and after three such cases in a row
# it stops the run (SIGINT to its timeout process, which passes it on to xcodebuild's group;
# --kill-after ends what is left). The round then fails with that reason: no retry, no
# infrastructure rerun, no recovery, and every later round on the device fails at once
# instead of spending its budget there. A recovery (shutdown, erase, cold boot) and a
# second run of the round would cost the round's whole budget again (up to 20m) on top of
# the ~8 min the three time-outs took, putting the shard near an hour; macserve#201 will add
# per-test time limits.
AX_WATCH="$(dirname "$SIM_STATE")/ax-watch.py"
dead_simulators=" "
# watched_test_run LOG BUDGET COMMAND...: runs COMMAND (an xcodebuild test run) under
# BUDGET, with SIGINT when it runs out and KILL 60 s later, its output in LOG and on the
# console. Returns COMMAND's status (124 when it ran out). When ax-watch.py stopped it,
# ${LOG%.log}-accessibility-stop.txt lists the timed-out cases (accessibility_stopped).
# THE WATCHER FAILS CLOSED (review of #748, P2-a): when the watcher pipeline (ax-watch.py,
# then the console filter) exits non-zero, nothing watched the run, so a passing COMMAND
# does not pass: watcher_failed holds the reason, the round fails with it (watcher_stopped)
# and the status is 1; a failing COMMAND keeps its own status. ax-watch.py exits 0 after the
# deliberate stop too, which has its own verdict.
watcher_failed=
watched_test_run() {
  local log="$1" budget="$2" stop="${1%.log}-accessibility-stop.txt" runner watcher status=0 watch_status=0
  shift 2
  watcher_failed=
  rm -f "$stop" "$stop.done"
  : >"$log" || return 1
  "$TIMEOUT_BIN" --signal=INT --kill-after=60s "$budget" "$@" >>"$log" 2>&1 &
  runner=$!
  # A subshell, so `wait` returns the whole pipeline's status (pipefail): `wait` on a
  # background pipeline's $! gets only its last command's, the console filter's.
  ( python3 "$AX_WATCH" "$log" "$runner" "$stop" | beautify ) &
  watcher=$!
  wait "$runner" || status=$?
  : >"$stop.done"
  wait "$watcher" || watch_status=$?
  rm -f "$stop.done"
  if [ "$watch_status" -ne 0 ]; then
    watcher_failed="accessibility watcher failed (exit $watch_status)"
    echo "::error::$watcher_failed; the run in $log was not watched"
    [ "$status" -ne 0 ] || status=1
  fi
  return "$status"
}
# watcher_stopped LABEL: succeeds, with the round's error, when the last watched_test_run's
# watcher pipeline failed; the round then fails with no retry, rerun or recovery.
watcher_stopped() {
  [ -n "$watcher_failed" ] || return 1
  echo "::error::$1 failed: $watcher_failed"
}
# accessibility_stopped LABEL UDID LOG: succeeds, with the round's error, when ax-watch.py
# stopped LOG's run; UDID then counts as dead for the rest of the job.
accessibility_stopped() {
  local label="$1" udid="$2" stop="${3%.log}-accessibility-stop.txt"
  [ -s "$stop" ] || return 1
  dead_simulators="$dead_simulators$udid "
  echo "::error::simulator $udid stopped answering accessibility (3 timeouts in a row): $(paste -sd ' ' "$stop"); $label stopped early, see $3"
}
# simulator_is_dead UDID LABEL: succeeds, with LABEL's error, when a round already found that
# UDID stopped answering accessibility.
simulator_is_dead() {
  case "$dead_simulators" in *" $1 "*)
    echo "::error::$2 not run: simulator $1 stopped answering accessibility earlier in this job"
    return 0
    ;;
  esac
  return 1
}

# One xcodebuild invocation of a round into TestReceipts/$label-first.*.
# A WALL-CLOCK BOUND PER INVOCATION, so one wedged case cannot eat the job budget
# and take the receipt upload down with it. Per-case allowances make xcodebuild
# fail a stuck test with diagnostics instead of blocking to the deadline.
first_run() {
  local label="$1" udid="$2" budget="$3" status=0
  shift 3
  watched_test_run "TestReceipts/$label-first.log" "$budget" xcodebuild test-without-building "${PROJECT[@]}" \
      -destination "platform=iOS Simulator,id=$udid" \
      -parallel-testing-enabled NO \
      -collect-test-diagnostics never \
      -test-timeouts-enabled YES \
      -default-test-execution-time-allowance 300 \
      -maximum-test-execution-time-allowance 600 \
      -resultBundlePath "TestReceipts/$label-first.xcresult" \
      "$@" || status=$?
  # The first case's result and time is the first real XCTest launch after install.
  grep -m1 -E "^Test Case '.*' (passed|failed|skipped) \(" "TestReceipts/$label-first.log" \
    | sed 's/^/first test after install: /' >>"TestReceipts/$label-install.log" || true
  return "$status"
}

# What the last run_suite round came to, for check_classes_ran's message: passed, failed,
# timeout (its budget ran out) or unstarted (no test case could run).
last_round_result=
# run_suite [--setup FN] LABEL UDID BUDGET XCODEBUILD_ARGS...: one round of the Debug app.
# FN UDID applies device settings the round needs, before every install (prepare_round).
run_suite() {
  local setup=
  if [ "$1" = --setup ]; then
    setup="$2"
    shift 2
  fi
  local label="$1" udid="$2" budget="$3"
  shift 3
  local status=0 runner_error
  last_round_result=unstarted
  # Boot outside the test deadline. Booting during the build was measured to slow both.
  prepare_round "$label" "$udid" "$APP_UNDER_TEST" "$setup" || return 1
  first_run "$label" "$udid" "$budget" "$@" || status=$?
  if accessibility_stopped "$label" "$udid" "TestReceipts/$label-first.log" || watcher_stopped "$label"; then
    last_round_result=failed
    stop_recording
    return 1
  fi
  # A round whose test runner died before any test started is a simulator failure, not a
  # test result. Run 41775711449 (iPhoneTerminal, Xcode 27): 199 s after launch, "Early
  # unexpected exit, operation never finished bootstrapping ... The test runner crashed
  # while preparing to run tests", zero test cases, and the whole PR's CI ran again. Such a
  # round gets the recovery (recover_simulator) and a fresh copy of its budget. The retry
  # used to get only what was left: on #628 run 41996536208 the crash took 4 min of
  # iPhoneChat's 10m, the retry got 429 s, ran 13 of 15 ChatViewTests and timed out. The
  # job deadline stays the ceiling on the total. A round in which any test case ran is
  # never retried, and a timeout is never retried (below).
  if [ "$status" -ne 0 ] && [ "$status" -ne 124 ] && [ "$status" -ne 130 ] \
      && ran_no_test_case "TestReceipts/$label-first.log" "TestReceipts/$label-first.xcresult"; then
    runner_error=$(grep -m1 -E 'encountered an error|Unable to find a device matching' "TestReceipts/$label-first.log" | sed 's/^[[:space:]]*//')
    recover_simulator "$udid" "$label" "executed no test case (xcodebuild exit $status): ${runner_error:-no runner error line in the log}" reboot || return 1
    status=0
    reprepare_round "$label" "$udid" "$APP_UNDER_TEST" "$setup" || return 1
    first_run "$label" "$udid" "$budget" "$@" || status=$?
    if accessibility_stopped "$label" "$udid" "TestReceipts/$label-first.log" || watcher_stopped "$label"; then
      last_round_result=failed
      stop_recording
      return 1
    fi
  fi
  if [ "$status" -eq 0 ]; then
    last_round_result=passed
    return 0
  fi
  stop_recording
  if [ "$status" -eq 124 ] || [ "$status" -eq 130 ]; then
    last_round_result=timeout
    # A timeout is a failure on its own evidence; a rerun would spend the budget again.
    echo "::error::$label exceeded its ${budget} budget; see TestReceipts/$label-first.log"
    return 1
  fi
  last_round_result=failed
  local failed rerun
  failed=$(failed_tests "TestReceipts/$label-first.xcresult")
  if [ -n "$failed" ]; then
    rerun=0
    infra_rerun "$label" "$udid" "$failed" "$APP_UNDER_TEST" "$setup" || rerun=$?
    if [ "$rerun" -ne 2 ]; then
      [ "$rerun" -eq 0 ] && last_round_result=passed
      return "$rerun"
    fi
  fi
  retry_failed_tests "$label" "$udid" "$failed" "$APP_UNDER_TEST" || return 1
  last_round_result=passed
  return 0
}

# A FAILED TEST GETS ONE RETRY (owner's decision, 2026-11-19: flaky tests blocked merges, and
# this rerun of the failed tests used to be diagnostics only, "the failure stands"). When
# infra_rerun does not take a failed round, exactly its failed Class/method cases run once
# more on the same device. The round passes only if the first run's failure is nothing but
# those cases (no test-runner error outside a Class/method case, no issue that mentions a
# crash, no crash report of the app) and the retry exits 0, records every one of them as
# passed and no other case as anything else, and attaches no crash report of the app. Each
# such case is a flake: a `<label> <Class/method>` line in TestReceipts/FLAKES.txt and a
# ::warning::. Otherwise the first failure stands and the retry is its diagnostics. A round
# with no failed case recorded (it never ran a test, or its result bundle is unreadable)
# gets no retry, and a round that ran out of its budget never gets here.
# EVERY GATE IS A POSITIVE CHECK (review of #747): only a command that read its input and
# exited 0 clears it. A gate that cannot run, cannot read, or fails in any way keeps the
# failure; the first version read an unreadable bundle or a Python exception as clean.
# retry_failed_tests LABEL UDID FAILED APP: returns 0 when the retry passed.
retry_failed_tests() {
  local label="$1" udid="$2" failed="$3" app="$4" status=0 bundle_id="" verdict="" selector flaky
  local verdicts="TestReceipts/$label-retry-verdict.txt" selectors=()
  local first_tests="$SIM_TMP/$label-first-tests.json" retry_tests="$SIM_TMP/$label-retry-tests.json"
  if [ -z "$failed" ]; then
    echo "::error::$label first run failed with no failed test case recorded in its result bundle; the failure stands, no retry"
    return 1
  fi
  # One -only-testing:Bundle/Class/method per line, no spaces (failed_tests); no mapfile:
  # macOS's /bin/bash is 3.2.
  # shellcheck disable=SC2206
  selectors=($failed)
  echo "$label first run failed; running only its failed tests once more. If every one passes, the round passes and each is recorded as a flake"
  printf '%s\n' "${selectors[@]}" | tee "TestReceipts/$label-retry-selection.txt"
  # The failed tests usually rerun in 1-3 min. A short cap keeps a pathological retry from
  # eating the job budget that the receipt upload needs; a retry that runs out fails.
  watched_test_run "TestReceipts/$label-retry.log" 10m xcodebuild test-without-building "${PROJECT[@]}" \
      -destination "platform=iOS Simulator,id=$udid" \
      -parallel-testing-enabled NO \
      -collect-test-diagnostics never \
      -test-timeouts-enabled YES \
      -default-test-execution-time-allowance 300 \
      -maximum-test-execution-time-allowance 600 \
      -resultBundlePath "TestReceipts/$label-retry.xcresult" \
      "${selectors[@]}" || status=$?
  if ! : >"$verdicts"; then
    echo "::error::$label first run failed and its retry verdict cannot be written to $verdicts; the failure stands"
    return 1
  fi
  bundle_id=$(bundle_identifier "$app" 2>>"$verdicts") || bundle_id=""
  if accessibility_stopped "$label" "$udid" "TestReceipts/$label-retry.log"; then
    verdict="the simulator stopped answering accessibility during the retry"
  elif [ -n "$watcher_failed" ]; then
    verdict="the retry's $watcher_failed"
  elif ! bounded 300 xcrun xcresulttool get test-results tests --path "TestReceipts/$label-first.xcresult" \
      >"$first_tests" 2>>"$verdicts"; then
    verdict="cannot read the first run's result bundle"
  elif ! python3 "$XCRESULT_TESTS" no-runner-error "$first_tests" >>"$verdicts" 2>&1; then
    verdict="the first run's record does not show only test-case failures"
  elif ! python3 "$XCRESULT_TESTS" no-crash-issues "TestReceipts/$label-first.xcresult" >>"$verdicts" 2>&1; then
    verdict="the first run's issues mention a crash or cannot be read"
  elif [ -z "$bundle_id" ]; then
    verdict="no bundle identifier in $app/Info.plist to check for crash reports"
  elif ! no_app_crash_in "TestReceipts/$label-first.xcresult" "$bundle_id" >>"$verdicts" 2>&1; then
    verdict="the first run's attachments do not show that $bundle_id did not crash"
  elif [ "$status" -ne 0 ]; then
    verdict="the retry failed too (xcodebuild exit $status)"
  elif ! bounded 300 xcrun xcresulttool get test-results tests --path "TestReceipts/$label-retry.xcresult" \
      >"$retry_tests" 2>>"$verdicts"; then
    verdict="cannot read the retry's result bundle"
  elif ! python3 "$XCRESULT_TESTS" all-passed "$retry_tests" "${selectors[@]}" >>"$verdicts" 2>&1; then
    verdict="the retry's result bundle does not show every failed test passed"
  elif ! no_app_crash_in "TestReceipts/$label-retry.xcresult" "$bundle_id" >>"$verdicts" 2>&1; then
    verdict="the retry's attachments do not show that $bundle_id did not crash"
  fi
  if [ -n "$verdict" ]; then
    echo "::error::$label first run failed and $verdict; the failure stands. See TestReceipts/$label-first.* and $label-retry.* ($(paste -sd ';' "$verdicts" 2>/dev/null))"
    return 1
  fi
  for selector in "${selectors[@]}"; do
    flaky="${selector#-only-testing:}"
    flaky="${flaky#*/}"
    echo "$label $flaky" >>TestReceipts/FLAKES.txt
    echo "::warning::flaky (passed on retry): $label $flaky"
  done
  return 0
}

# no_app_crash_in BUNDLE BUNDLE_ID: succeeds only when BUNDLE's attachments were exported and
# hold no crash report of BUNDLE_ID. Each export goes to a new path; a successful export of a
# bundle without attachments may leave no directory, which then holds no crash report.
no_app_crash_in() {
  local bundle="$1" bundle_id="$2" out
  out=$(mktemp -u "$SIM_TMP/crash-check.XXXXXX") || return 1
  if ! bounded 600 xcrun xcresulttool export attachments --path "$bundle" --output-path "$out" >/dev/null 2>&1; then
    echo "cannot export the attachments of $bundle"
    return 1
  fi
  mkdir -p "$out" || return 1
  python3 "$XCRESULT_TESTS" no-app-crash "$out" "$bundle_id"
}

# A ROUND WHOSE EVERY FAILURE IS THE SIMULATOR'S. When every issue of every failed case was
# raised by XCTest's UI automation (the bundle's issue type, never an assertion's) with one of
# xcresult-tests.py's INFRASTRUCTURE descriptions (a simulator system process crashed, the app
# never got a process, XCTest could not terminate it) and the app left no crash report, only
# those cases run once more on a rebooted device, and their result is the round's. That uses
# the round's one recovery (recover_simulator). Any other issue, an assertion above all, even
# one whose text reads like infrastructure, keeps the whole round failed with no rerun.
# Run 42770272602's iPad shard failed iPadResize on "Critical process SpringBoard crashed"
# (SpringBoard SIGBUS in NSXPCEncoder) and its follow-on "pid 0", and iPadGramColumn on an
# app.launch() that got no process in 153 s; the diagnostic reruns of all three passed.
# infra_rerun LABEL UDID FAILED APP [SETUP]: APP and SETUP as for prepare_round.
# Returns 0 when the rerun passed, 1 when it ran and failed, 2 when the round does not qualify.
infra_rerun() {
  local label="$1" udid="$2" failed="$3" app="$4" setup="${5:-}" status=0 bundle_id part
  local kinds="TestReceipts/$label-failure-kinds.txt"
  python3 "$XCRESULT_TESTS" infra-only "TestReceipts/$label-first.xcresult" >"$kinds" 2>&1 || return 2
  bundle_id=$(bundle_identifier "$app") || return 2
  # Without the attachments there is no proof the app did not crash: no rerun then.
  no_app_crash_in "TestReceipts/$label-first.xcresult" "$bundle_id" >>"$kinds" 2>&1 || return 2
  case "$recovered_rounds" in *" $label "*) return 2 ;; esac
  recovered_rounds="$recovered_rounds$label "
  echo "::warning::infrastructure, not a test result: every failure of $label is the simulator's ($(paste -sd ';' "$kinds")). Rebooting $udid and running only those cases again once; their result stands. The first run is TestReceipts/$label-first.*, the rerun TestReceipts/$label-infra-rerun.*"
  bounded 120 xcrun simctl shutdown "$udid" >"TestReceipts/$label-infra-shutdown.log" 2>&1 || true
  ready_devices="${ready_devices/ $udid / }"
  for part in boot.log install.log; do
    mv "TestReceipts/$label-$part" "TestReceipts/$label-${part%%.*}-before-infra-rerun.${part#*.}" 2>/dev/null || true
  done
  reprepare_round "$label" "$udid" "$app" "$setup" || return 1
  # shellcheck disable=SC2086 # one -only-testing argument per line
  watched_test_run "TestReceipts/$label-infra-rerun.log" 15m xcodebuild test-without-building "${PROJECT[@]}" \
      -destination "platform=iOS Simulator,id=$udid" \
      -parallel-testing-enabled NO \
      -collect-test-diagnostics never \
      -test-timeouts-enabled YES \
      -default-test-execution-time-allowance 300 \
      -maximum-test-execution-time-allowance 600 \
      -resultBundlePath "TestReceipts/$label-infra-rerun.xcresult" \
      $failed || status=$?
  accessibility_stopped "$label" "$udid" "TestReceipts/$label-infra-rerun.log" && return 1
  watcher_stopped "$label" && return 1
  if [ "$status" -eq 0 ]; then
    echo "$label: the rerun of its infrastructure failures passed"
    return 0
  fi
  echo "::error::$label failed, and the rerun of its infrastructure failures failed too (xcodebuild exit $status); the failure stands; see TestReceipts/$label-infra-rerun.log"
  return 1
}

# Fails unless every class named after the bundle executed at least one test in it. Only a
# round that ran tests and still skipped a listed class shows a stale name; a round that never
# started, or ran out of its budget, says so instead. Before this distinction, every round
# lost to the simulator (41775711449, 41616977089, 41619260120) or to its budget (40754394287)
# also reported its classes as "no longer matches a class", although all of them existed.
check_classes_ran() {
  local bundle="$1"
  shift
  bounded 300 xcrun xcresulttool get test-results tests --path "$bundle" 2>/dev/null |
    python3 "$XCRESULT_TESTS" check-classes "$bundle" "${last_round_result:-unknown}" "$@"
}

# Herdrup Desktop's agent-list, Gram and Settings reference screenshots on one iPad.
# Each class keeps its own bounded round as the reference set grows. The app starts from a
# fresh install (no UserDefaults left by earlier rounds), the device is dark, and the status
# bar is pinned: 9:41, full battery, charged, no cellular, three Wi-Fi bars. simctl takes
# only a plain time here: it rejected both ISO date-times (`…Z` and `…+00:00`) as "non-ISO"
# on this image (runs 40681584968, 40685403456). The override is listed into the receipts,
# which design/reference/agent-list/manifest.json records, and cleared afterwards so later
# rounds on the device see the real status bar.
DESKTOP_REFERENCE_STATUS_BAR=(--time 9:41 --batteryLevel 100 --batteryState charged
  --cellularMode notSupported --wifiBars 3)
DESKTOP_REFERENCE_CLASSES=(DesktopReferenceShots DesktopGramReferenceShots DesktopSettingsReferenceShots DesktopDetailReferenceShots)
# The desktop references' device settings. Each class's round applies them before its
# install (run_suite --setup), so they hold even after a recovery rebooted or erased the device.
# BOUNDED, with each step stamped: in herdrup #674's ipad-script job j_1b3bd71b, after two
# rounds lost to a simulator whose accessibility stopped answering, the third round's setup
# logged nothing after its boot check (16:09:14Z) until macserve's 2 h cap killed the job
# at 17:07Z. These two simctl calls were the unbounded steps between that check and the
# bounded install, which logs a time-out; earlier rounds went from the check to "installed"
# in 5-6 s.
desktop_reference_device_setup() {
  echo "$(date -u +%FT%TZ) $1: simctl ui appearance dark"
  if ! bounded 60 xcrun simctl ui "$1" appearance dark; then
    echo "::error::simulator $1: simctl ui appearance dark failed or did not answer in 60 s"
    return 1
  fi
  echo "$(date -u +%FT%TZ) $1: simctl status_bar override"
  if ! bounded 60 xcrun simctl status_bar "$1" override "${DESKTOP_REFERENCE_STATUS_BAR[@]}"; then
    echo "::error::simulator $1: simctl status_bar override failed or did not answer in 60 s"
    return 1
  fi
}
desktop_reference_round() {
  local label="$1" udid="$2" bundle_id class round budget status=0
  shift 2
  local classes=("${DESKTOP_REFERENCE_CLASSES[@]}")
  if [ "$#" -gt 0 ]; then classes=("$@"); fi
  ensure_simulator "$udid" "$label" || return 1
  bundle_id=$(bundle_identifier "$APP_UNDER_TEST") || return 1
  bounded 120 xcrun simctl uninstall "$udid" "$bundle_id" >/dev/null 2>&1 || true
  desktop_reference_device_setup "$udid" || return 1
  {
    echo "xcrun simctl status_bar <udid> override ${DESKTOP_REFERENCE_STATUS_BAR[*]}"
    bounded 60 xcrun simctl status_bar "$udid" list
  } | tee "TestReceipts/$label-status-bar.txt"
  # Match focused iPad runs: record before installation, including simulator failures
  # that happen before XCTest can attach its own recording. The recorder runs until
  # stop_recording, which bounds its exit.
  xcrun simctl io "$udid" recordVideo "TestReceipts/$label-reference.mp4" \
    > "TestReceipts/$label-reference-video.log" 2>&1 &
  recorder=$!
  for class in "${classes[@]}"; do
    round="$label-${class//\//-}"
    # 20m for the Gram references (p95 11.9 min, slowest pass 12.4 min over 306 passes on
    # both iPads), 15m for the others (p95 at most 9.9 min, slowest 11.3).
    case "$class" in
      DesktopGramReferenceShots*) budget=20m ;;
      *) budget=15m ;;
    esac
    run_suite --setup desktop_reference_device_setup "$round" "$udid" "$budget" \
      "-only-testing:HerdrUITests/$class" || status=1
    check_classes_ran "TestReceipts/$round-first.xcresult" "${class%%/*}" || status=1
  done
  stop_recording
  bounded 60 xcrun simctl status_bar "$udid" clear || true
  bounded 60 xcrun simctl ui "$udid" appearance light || true
  return "$status"
}

swiftterm_api() {
  local device="$1" udid="$2" label="SwiftTermUIKit-$1"
  # The build resolves its destination by UDID, so it needs the device's runtime: "SwiftTerm
  # test build failed" in 41841861442 and 42319983254 was "Unable to find a device matching
  # the provided destination specifier" after the runtime was unmounted. Boot (with the one
  # recovery) first; no install_app_under_test: these are package unit tests, and no
  # XCUIApplication launches an app, so the cold-boot install race (#418) does not apply.
  ensure_simulator "$udid" "$label" || return 1
  (
    cd Vendor/SwiftTerm || exit 1
    bounded 120 xcodebuild -list -json > ../../TestReceipts/SwiftTermSchemes.json
    scheme=$(python3 - <<'PY'
import json
with open("../../TestReceipts/SwiftTermSchemes.json") as source:
    result = json.load(source)
schemes = next((result[key]["schemes"] for key in ("workspace", "project") if key in result), [])
for candidate in ("SwiftTerm", "SwiftTerm-Package"):
    if candidate in schemes:
        print(candidate)
        break
else:
    raise SystemExit("::error::SwiftTerm package test scheme unavailable")
PY
    ) || exit 1
    # Build outside the timed test window.
    if ! "$TIMEOUT_BIN" --signal=INT --kill-after=60s 10m xcodebuild build-for-testing -scheme "$scheme" \
        -destination "platform=iOS Simulator,id=$udid" \
        -derivedDataPath ../../.build-dd-swiftterm \
        CODE_SIGNING_ALLOWED=NO 2>&1 | tee "../../TestReceipts/SwiftTermUIKit-$device-build.log" | beautify; then
      echo "::error::SwiftTerm test build failed; see TestReceipts/SwiftTermUIKit-$device-build.log"
      exit 1
    fi
    if ! "$TIMEOUT_BIN" --signal=INT --kill-after=60s 15m xcodebuild test-without-building -scheme "$scheme" \
        -destination "platform=iOS Simulator,id=$udid" \
        -parallel-testing-enabled NO \
        -collect-test-diagnostics never \
        -test-timeouts-enabled YES \
        -only-testing:SwiftTermTests/TerminalViewGeometryTests \
        -derivedDataPath ../../.build-dd-swiftterm \
        -resultBundlePath "../../TestReceipts/$label-first.xcresult" \
        CODE_SIGNING_ALLOWED=NO 2>&1 | tee "../../TestReceipts/$label-first.log" | beautify; then
      echo "::error::$label first run failed; collecting raw diagnostics without erasing failure"
      boot_simulator "$udid" "../../TestReceipts/$label-diagnostic-boot.log" || exit 1
      "$TIMEOUT_BIN" --signal=INT --kill-after=60s 15m xcodebuild test-without-building -scheme "$scheme" \
          -destination "platform=iOS Simulator,id=$udid" \
          -parallel-testing-enabled NO \
          -collect-test-diagnostics never \
          -test-timeouts-enabled YES \
          -only-testing:SwiftTermTests/TerminalViewGeometryTests \
          -derivedDataPath ../../.build-dd-swiftterm \
          -resultBundlePath "../../TestReceipts/$label-diagnostic.xcresult" \
          CODE_SIGNING_ALLOWED=NO 2>&1 | tee "../../TestReceipts/$label-diagnostic.log" >/dev/null || true
      exit 1
    fi
  )
}

failed=0
# ROUND BUDGETS, FROM MEASURED DURATIONS. Each round's budget is the larger of 1.3 x the p95
# and the slowest pass + 2 min, rounded up to 5 min, over the passing first runs of hosted CI
# jobs created 2026-10-31..2026-11-10 (Xcode 27.1 image; duration = install done to result
# bundle written, so it includes xcodebuild's start-up). Measured with
# fleet-tools/state/herdrup-ci-flakes-20261110; "pass" means the round neither failed nor ran
# out. In that window 54 rounds ran out of their budget, e.g. iPadChatUX 16 times at 20m,
# iPadResize 5 times at 25m and iPhoneChat 5 times at 10m. A round that hangs
# still fails: the 300 s per-test allowance fails the stuck case either way.
case "$shard" in
  iphone-terminal)
    only=()
    for class in "${TERMINAL_CLASSES[@]}"; do only+=("-only-testing:HerdrUITests/$class"); done
    # 50m: p95 36.4 min, slowest pass 37.9 (n=138). 40m cut 42273527812 (one case hung for
    # its 300 s allowance, then the runner restarted) and 42200270228 short.
    run_suite iPhoneTerminal "$IPHONE_UDID" 50m "${only[@]}" || failed=1
    check_classes_ran TestReceipts/iPhoneTerminal-first.xcresult "${TERMINAL_CLASSES[@]}" || failed=1
    # HerdrFontTests (unit tests, seconds) run here; ChatViewTests moved to iphone-app.
    # Measured on #694's macserve run: iphone-terminal 60.7 min of tests, iphone-app 39.0;
    # ChatViewTests (11.6 min) moving across makes them 49.1 and 50.6.
    run_suite font-contract "$IPHONE_UDID" 10m -only-testing:HerdrFontTests || failed=1
    # PagingTests (~4.3 min) run here too: every class in the app round slowed together
    # from run to run (23.7, 26.9 and 29.0 min of tests in runs 39938860577, 39954390114
    # and 39966934030), and 39966934030 ran out of the 30 m on the last class. This shard
    # had ~26 min of tests in its slowest recent run (39944992620) against 40 m + 10 m.
    run_suite iPhonePaging "$IPHONE_UDID" 10m -only-testing:HerdrUITests/PagingTests || failed=1
    check_classes_ran TestReceipts/iPhonePaging-first.xcresult PagingTests || failed=1
    # 45m: p95 33.3 min, slowest pass 34.8 (n=151); 35m cut 41841861442, 41642629325 and
    # 41523127667 short.
    run_suite iPhoneGram "$IPHONE_UDID" 45m -only-testing:HerdrUITests/GramTests || failed=1
    check_classes_ran TestReceipts/iPhoneGram-first.xcresult GramTests || failed=1
    # The cold-start cache (#674): the kept roster and the kept terminal screen, each behind
    # a mock that answers 8 s late. Here because iphone-app is the longer iPhone shard since
    # ChatViewTests moved there (50.6 against 49.1 min above).
    run_suite iPhoneCachedHome "$IPHONE_UDID" 10m -only-testing:HerdrUITests/CachedHomeTests || failed=1
    check_classes_ran TestReceipts/iPhoneCachedHome-first.xcresult CachedHomeTests || failed=1
    ;;
  iphone-app)
    # ChatViewTests (#485) run in a round of their own: in the catch-all round they pushed
    # iPhoneApp to 29 min of tests against its 30 m budget, which run 39930335960 exceeded.
    # 20m since the form-ask stepper tests (#650) added nine walk-throughs of omp's HTML
    # form: its two passing hosted rounds took 14.3 and 10.7 min (runs 42880218168 and
    # 42907183978), so slowest pass + 2 min = 16.3 and 1.3 x 14.3 = 18.5 round up to 20m.
    run_suite iPhoneChat "$IPHONE_UDID" 20m -only-testing:HerdrUITests/ChatViewTests || failed=1
    check_classes_ran TestReceipts/iPhoneChat-first.xcresult ChatViewTests || failed=1
    # StatusMotionTests photograph shapes over time and wait out tab switches: with them in
    # the app round, #433's run 38703928881 ran out of its 30 m on the last class.
    # 15m: p95 7.3 min, slowest pass 8.4 (n=150).
    run_suite iPhoneStatusMotion "$IPHONE_UDID" 15m -only-testing:HerdrUITests/StatusMotionTests || failed=1
    # 15m: p95 7.7 min, slowest pass 9.0 (n=144); 10m cut 42599598427 and 41332029469 short.
    run_suite iPhoneAgentFolders "$IPHONE_UDID" 15m -only-testing:HerdrUITests/AgentFoldersTests || failed=1
    check_classes_ran TestReceipts/iPhoneAgentFolders-first.xcresult AgentFoldersTests || failed=1
    run_suite iPhoneNeedsYouPill "$IPHONE_UDID" 10m -only-testing:HerdrUITests/NeedsYouPillTests || failed=1
    check_classes_ran TestReceipts/iPhoneNeedsYouPill-first.xcresult NeedsYouPillTests || failed=1
    # Update-card scenarios: keeping them in iPhoneApp repeatedly exhausted its cap before
    # the last classes. 15m: p95 6.3 min, slowest pass 8.3 (n=153).
    run_suite iPhoneServerUpdate "$IPHONE_UDID" 15m -only-testing:HerdrUITests/ServerUpdateUITests || failed=1
    check_classes_ran TestReceipts/iPhoneServerUpdate-first.xcresult ServerUpdateUITests || failed=1
    # Chat UX owns a separate round so its keyboard/history checks cannot consume
    # the general app suite's deadline. 25m: p95 15.8 min, slowest pass 17.4 (n=142).
    run_suite iPhoneChatUX "$IPHONE_UDID" 25m -only-testing:HerdrUITests/ChatUXSmokeTests || failed=1
    check_classes_ran TestReceipts/iPhoneChatUX-first.xcresult ChatUXSmokeTests || failed=1
    # The guest classes (#312) took ~18 min of the app round in run 42599598427, which with
    # two new GuestShellTests cases exceeded its 40m twice. 30m: only 3 passes on their own
    # round yet, all 21.0 min; 1.3 x that.
    GUEST_CLASSES=(GuestPaneTests GuestGramPaneTests GuestPushTests GuestShareTests GuestShellTests)
    guest=()
    for class in "${GUEST_CLASSES[@]}"; do guest+=("-only-testing:HerdrUITests/$class"); done
    run_suite iPhoneGuest "$IPHONE_UDID" 30m "${guest[@]}" || failed=1
    check_classes_ran TestReceipts/iPhoneGuest-first.xcresult "${GUEST_CLASSES[@]}" || failed=1
    skip=(-skip-testing:HerdrUITests/GramTests -skip-testing:HerdrUITests/StatusMotionTests
      -skip-testing:HerdrUITests/ChatViewTests -skip-testing:HerdrUITests/ChatUXSmokeTests -skip-testing:HerdrUITests/PagingTests
      -skip-testing:HerdrUITests/AgentFoldersTests -skip-testing:HerdrUITests/NeedsYouPillTests
      -skip-testing:HerdrUITests/ServerUpdateUITests -skip-testing:HerdrUITests/CachedHomeTests)
    for class in "${GUEST_CLASSES[@]}"; do skip+=("-skip-testing:HerdrUITests/$class"); done
    for class in "${DESKTOP_REFERENCE_CLASSES[@]}"; do skip+=("-skip-testing:HerdrUITests/$class"); done
    for class in "${TERMINAL_CLASSES[@]}"; do skip+=("-skip-testing:HerdrUITests/$class"); done
    # 40m: p95 37.5 min, slowest pass 39.6 (n=136) while the guest classes ran here; without
    # them (their case times subtracted) p95 22.1, slowest 22.9, so 40m keeps that margin.
    run_suite iPhoneApp "$IPHONE_UDID" 40m -only-testing:HerdrUITests "${skip[@]}" || failed=1
    ;;
  ipad)
    ensure_simulator "$IPAD_UDID" iPadRecording || exit 1
    # Parallel test clones are disabled, so the video records the tested device.
    xcrun simctl io "$IPAD_UDID" recordVideo TestReceipts/terminal-resize-iPad.mp4 \
      > TestReceipts/terminal-resize-iPad-video.log 2>&1 &
    recorder=$!
    # 35m: p95 23.9 min, slowest pass 24.7 (n=130); 25m cut 5 runs short (42599598427,
    # 42376372751, 42319983254, 41370868124, 41352170375).
    run_suite iPadResize "$IPAD_UDID" 35m \
      -only-testing:HerdrUITests/TerminalResizeTests \
      -only-testing:HerdrUITests/DuoTransitionTests || failed=1
    stop_recording
    if [ ! -s TestReceipts/terminal-resize-iPad.mp4 ]; then
      echo "::warning::iPad video unavailable; consult recording log and xcresult screenshots"
    fi
    # The iPhone shards keep their coordinate/keyboard receipts; these rounds cover
    # iPad's hardware-keyboard prerequisite and the iPad-only detail column.
    # 25m: p95 17.3 min, slowest pass 19.5 (n=144); 20m cut 5 runs short (42632930170,
    # 41860358507, 41432817977, 41275806275, ...). Individual test limits are unchanged.
    run_suite iPadControl "$IPAD_UDID" 25m -only-testing:HerdrUITests/TerminalControlTests || failed=1
    run_suite iPadSelectAgent "$IPAD_UDID" 5m -only-testing:HerdrUITests/SelectAgentFieldTests || failed=1
    # Files dropped on the terminal attach to the composer (#575): iPad and Mac are where
    # a file is dragged in from Files or Finder.
    run_suite iPadTerminalDrop "$IPAD_UDID" 5m -only-testing:HerdrUITests/TerminalDropTests || failed=1
    # The needs-you pill pinned at the top of the sidebar (#551). 10m: p95 3.3 min, slowest
    # pass 3.8 (n=151).
    run_suite iPadNeedsYouPill "$IPAD_UDID" 10m -only-testing:HerdrUITests/NeedsYouPillTests || failed=1
    # Agent folders in the sidebar (#552): a closed folder's counts, open in place, kept open.
    run_suite iPadAgentFolders "$IPAD_UDID" 5m \
      -only-testing:HerdrUITests/AgentFoldersTests/testClosedFolderShowsWaitingCountAndOpensOnTap || failed=1
    # 30m: p95 19.9 min, slowest pass 20.6 (n=133); the old 20m cut 16 runs short, e.g.
    # 41169998628, 41177678247, 41402649405, 41402663682 and 41801268261.
    run_suite iPadChatUX "$IPAD_UDID" 30m -only-testing:HerdrUITests/ChatUXSmokeTests || failed=1
    check_classes_ran TestReceipts/iPadChatUX-first.xcresult ChatUXSmokeTests || failed=1
    # Gram's column width (#541): handles, drag, snap, reset and relaunch on the iPad. The
    # iPhone half (no handles) runs in the iPhone app round.
    run_suite iPadGramColumn "$IPAD_UDID" 10m -only-testing:HerdrUITests/GramColumnTests || failed=1
    check_classes_ran TestReceipts/iPadGramColumn-first.xcresult GramColumnTests || failed=1
    # The Chat's corner up arrow over the column's right resize band (#638 review F1): a tap
    # on the arrow must jump. The rest of ChatViewTests runs on the iPhone.
    run_suite iPadChatUpArrow "$IPAD_UDID" 5m \
      -only-testing:HerdrUITests/ChatViewTests/testUpArrowOverTheIPadColumnEdgeStillJumps || failed=1
    check_classes_ran TestReceipts/iPadChatUpArrow-first.xcresult ChatViewTests || failed=1
    # The GitHub star bar in the 320 pt sidebar (#602): compact layout, title on one line.
    run_suite iPadStarPrompt "$IPAD_UDID" 10m \
      -only-testing:HerdrUITests/GitHubStarPromptTests/testBarFitsTheIPadSidebar || failed=1
    check_classes_ran TestReceipts/iPadStarPrompt-first.xcresult GitHubStarPromptTests || failed=1
    # Shared access's people and a person's page (account-linked shares, frames o1-o3), whose
    # screenshots the design compares on both devices; the iPhone half runs in iPhoneGuest.
    run_suite iPadGuestPeople "$IPAD_UDID" 10m \
      -only-testing:HerdrUITests/GuestShareTests/testPeopleListOneRowPerPersonWithTheirDevices \
      -only-testing:HerdrUITests/GuestShareTests/testPersonPageListsAgentsAndDevicesAndRemovesADevice \
      -only-testing:HerdrUITests/GuestShareTests/testHiddenSidebarLeavesThePersonPagesBackReachable \
      -only-testing:HerdrUITests/GuestShareTests/testRemovingAPersonAsksThenRemovesEveryShare || failed=1
    check_classes_ran TestReceipts/iPadGuestPeople-first.xcresult GuestShareTests || failed=1
    # AgentListChromeTests shrinks the app into a window on purpose, and iPadOS keeps that
    # window for later launches, even across a reinstall: run 40537708095 ran NeedsYouPill
    # and the first ChatUX cases in a 715-722 pt window afterwards and failed four ChatUX
    # cases that pass full screen. So it used to run last, in the ipad-script shard. Since
    # 2026-11-19 its window tests return the app to full screen in their tear-down, and every
    # launch returns a window left behind to full screen (HerdrUITests/Support/FullScreen.swift),
    # so it runs in this shard, in any position (macserve's `ipad` shard runs it in one run with
    # the classes above). 10m: p95 2.9 min, slowest pass 4.2 (n=151).
    run_suite iPadAgentListChrome "$IPAD_UDID" 10m -only-testing:HerdrUITests/AgentListChromeTests || failed=1
    check_classes_ran TestReceipts/iPadAgentListChrome-first.xcresult AgentListChromeTests || failed=1
    # Account shares (#700): the guest's accept, SHARED WITH YOU and the opened share, kept as
    # ipad-shares-* screenshots. The iPhone runs the whole class in the catch-all.
    run_suite iPadAccountShares "$IPAD_UDID" 10m \
      -only-testing:HerdrUITests/AccountSharesTests/testSignedOutTheInviteOffersTheAccountOrThisDeviceOnly \
      -only-testing:HerdrUITests/AccountSharesTests/testSignedInAddToMyAccountOpensTheShareInTheAccount \
      -only-testing:HerdrUITests/AccountSharesTests/testAnAccountShareOpensWithNothingToAccept \
      -only-testing:HerdrUITests/AccountSharesTests/testSeveralSharesStayOneRowPerMachine || failed=1
    check_classes_ran TestReceipts/iPadAccountShares-first.xcresult AccountSharesTests || failed=1
    ;;
  settings-stack)
    # Four things in one short script shard. The built bundle version (below, after the
    # optimized build). The iPad Settings resize/resume regression on an optimized Distribution
    # build with the device-sized 1008 KiB main stack (herdrup#416), and its attached-crash
    # check: macserve's UI-test template builds only the scheme's Debug configuration. Then
    # the SwiftTerm UIKit API tests, below.
    # The optimized build first, before the simulator boots: compiler and simulator compete
    # for the Mac's CPUs. Whole-module SwiftCompile of target Herdr can run silently for
    # 4-10+ min on a busy host and trip macserve's 10m stall watchdog (j_99824224,
    # j_7d74484e); build-progress.py emits a line every 2m only while CPU time advances.
    "$TIMEOUT_BIN" --signal=INT --kill-after=15s 40m \
        python3 "$BUILD_PROGRESS" --label settings-device-stack-build --interval 120 \
        --match .build-dd-settings-stack -- \
        xcodebuild build-for-testing "${SETTINGS_PROJECT[@]}" \
        -destination "platform=iOS Simulator,id=$IPAD_UDID" \
        -only-testing:HerdrUITests/SettingsTests/testCompactSettingsSurviveResizeAndResume \
        2>&1 | tee TestReceipts/settings-device-stack-build.log | beautify || failed=1
    # THE BUILT BUNDLE VERSION, read from the built product, not the generated source plist:
    # xcodegen writes the literal "$(MARKETING_VERSION)" into App/Info.plist and Xcode
    # substitutes it during the build. Nothing set CFBundleShortVersionString for months, so
    # xcodegen's default "1.0" shipped while project.yml said 0.1, and it surfaced only when
    # Apple closed the 1.0 train (altool 90186). It reads the Distribution Herdr.app just built
    # (not the UI-test runner .app) against this job's own checkout, once per head. Until
    # 2026-12 it read the template's Debug app; reading this build's lets the shard skip the
    # template's Debug prebuild ("prebuild": false in .macserve.json, macserve v0.1.79). A
    # hosted test in a UI shard cannot: those run relocated,
    # prebuilt products in another workspace, where the build's checkout may be gone (#750).
    # The app this shard installs for the Settings regression ($SETTINGS_APP_UNDER_TEST), so
    # the check and the install can never read two different bundles.
    BUILT=$(bundle_short_version "$SETTINGS_APP_UNDER_TEST" 2>/dev/null)
    EXPECTED=$(grep -m1 'MARKETING_VERSION:' project.yml | sed 's/.*MARKETING_VERSION:[[:space:]]*//' | tr -d '" ')
    echo "built CFBundleShortVersionString=${BUILT:-<none>}  project.yml MARKETING_VERSION=$EXPECTED"
    if [ -z "$BUILT" ] || [ "$BUILT" != "$EXPECTED" ]; then
      echo "::error::built version (${BUILT:-none}) does not match project.yml MARKETING_VERSION ($EXPECTED)"
      failed=1
    fi
    # Distribution, so the optimizer produces the frame sizes that overflowed a
    # device's 1008 KiB main stack; project.yml gives simulator builds that stack.
    # DEBUG keeps the screenshot fixtures; testability lets the UI tests attach.
    # The test-run file uses __TESTROOT__ paths, so Build/Products is self-contained.
    # Never fall back to a different configuration. A missing prerequisite fails the shard
    # but still lets the SwiftTerm tests below run: they need no Distribution products.
    settings_runs=(.build-dd-settings-stack/Build/Products/Herdr_*.xctestrun)
    if [ "${#settings_runs[@]}" -ne 1 ] || [ ! -f "${settings_runs[0]}" ]; then
      echo "::error::expected one optimized Settings .xctestrun in Build/Products"
      failed=1
    elif ! prepare_round settings-device-stack "$IPAD_UDID" "$SETTINGS_APP_UNDER_TEST" settings_device_setup; then
      failed=1
    else
      # The simulator can refuse to launch the test runner ("prevent launch", j_11e57538,
      # j_db422e63: zero tests run). As in run_suite, such a round gets the one recovery and
      # one more attempt, and so does one whose app launch the simulator lost. A round in
      # which the test got past its launch, and a timeout, never do.
      settings_status=0 settings_reason=
      settings_device_run "${settings_runs[0]}" || settings_status=$?
      if [ "$settings_status" -ne 0 ] && [ "$settings_status" -ne 124 ] && [ "$settings_status" -ne 130 ] \
          && [ -z "$watcher_failed" ]; then
        if ran_no_test_case TestReceipts/settings-device-stack-first.log TestReceipts/settings-device-stack-first.xcresult; then
          settings_reason="executed no test case (xcodebuild exit $settings_status)"
        elif lost_app_launch TestReceipts/settings-device-stack-first.log TestReceipts/settings-device-stack-first.xcresult \
            TestReceipts/settings-device-stack-launch-check; then
          settings_reason="the simulator lost the app's launch (no process handle nor launch error)"
        fi
      fi
      if [ -n "$settings_reason" ] \
          && recover_simulator "$IPAD_UDID" settings-device-stack "$settings_reason" reboot \
          && reprepare_round settings-device-stack "$IPAD_UDID" "$SETTINGS_APP_UNDER_TEST" settings_device_setup; then
        settings_status=0
        settings_device_run "${settings_runs[0]}" || settings_status=$?
      fi
      [ "$settings_status" -eq 0 ] || failed=1
      accessibility_stopped settings-device-stack "$IPAD_UDID" TestReceipts/settings-device-stack-first.log && failed=1
      # XCTest activation can restart a crashed app and still report a pass.
      # Without a readable export the guard cannot tell, so that fails the shard too.
      if ! bounded 600 xcrun xcresulttool export attachments \
          --path TestReceipts/settings-device-stack-first.xcresult \
          --output-path TestReceipts/settings-device-stack-crash-check >/dev/null; then
        echo "::error::could not export the Settings regression's attachments to check for crashes"
        failed=1
      else
        crashes=$(find TestReceipts/settings-device-stack-crash-check -name '*.ips')
        if [ -n "$crashes" ]; then
          echo "::error::Crashes attached to the Settings regression: $crashes"
          failed=1
        else
          echo "Settings device-stack regression: no crash reports attached"
        fi
      fi
    fi
    # The vendored SwiftTerm's UIKit API tests, on the iPad and then the iPhone, from their
    # own package scheme and this job's checkout. They were macserve unit_test shards for a
    # day, through SwiftTermTests in the Herdr scheme's test action: that put a hostless
    # TestHostPath (__PLATFORMS__/…/Xcode/Agents/xctest) into the shared .xctestrun, which
    # macserve's product import refuses as outside the products, so every UI shard failed
    # with no test run (review of #750). The iPad is shut down before the iPhone boots: a
    # second booted simulator adds to the memory pressure measured during launch stalls
    # (herdrup#418).
    swiftterm_api iPad "$IPAD_UDID" || failed=1
    bounded 120 xcrun simctl shutdown "$IPAD_UDID" >/dev/null 2>&1 || true
    ready_devices="${ready_devices/ $IPAD_UDID / }"
    swiftterm_api iPhone "$IPHONE_UDID" || failed=1
    ;;
  desktop-refs)
    # Herdrup Desktop's references at both sizes, full screen, dark, with the status bar
    # pinned: the 13-inch iPad, then the 1180x820 pt one. Their own script shard since
    # 2026-11-19: their 58 tests, about 19 min, were most of ipad-script's 35-60 min, and
    # macserve runs script shards one at a time. Each iPad is shut down after its round: a
    # second booted simulator adds to the memory pressure measured during launch stalls
    # (herdrup#418). No windowed round (AgentListChromeTests) runs on these fresh iPads, so
    # every round here is full screen.
    desktop_reference_round iPadDesktopReference "$IPAD_UDID" || failed=1
    bounded 120 xcrun simctl shutdown "$IPAD_UDID" >/dev/null 2>&1 || true
    ready_devices="${ready_devices/ $IPAD_UDID / }"
    desktop_reference_round iPad11DesktopReference "$IPAD11_UDID" || failed=1
    bounded 120 xcrun simctl shutdown "$IPAD11_UDID" >/dev/null 2>&1 || true
    ready_devices="${ready_devices/ $IPAD11_UDID / }"
    ;;
  focused)
    case "${ONLY_DEVICE:-iphone}" in
      ipad|ipad-pro-13) label=iPad; udid="$IPAD_UDID" ;;
      *)    label=iPhone; udid="$IPHONE_UDID" ;;
    esac
    if [[ "$ONLY_SUITE" = DesktopReferenceShots || "$ONLY_SUITE" = DesktopGramAndSettingsReferences || "$ONLY_SUITE" = DesktopGramReferenceShots || "$ONLY_SUITE" = DesktopSettingsReferenceShots || "$ONLY_SUITE" = DesktopDetailReferenceShots || "$ONLY_SUITE" = DesktopGramReferenceShots/* || "$ONLY_SUITE" = DesktopSettingsReferenceShots/* || "$ONLY_SUITE" = DesktopDetailReferenceShots/* ]]; then
      if [ "$label" != iPad ]; then
        echo "::error::desktop reference groups require only_device=ipad or ipad-pro-13"
        exit 1
      fi
      # Default to both references; a failed primary-device capture can be replaced alone.
      reference_classes=("${DESKTOP_REFERENCE_CLASSES[@]}")
      if [ "$ONLY_SUITE" = DesktopGramAndSettingsReferences ]; then
        reference_classes=(DesktopGramReferenceShots DesktopSettingsReferenceShots)
      elif [[ "$ONLY_SUITE" != DesktopReferenceShots ]]; then
        reference_classes=("$ONLY_SUITE")
      fi
      echo "::notice::focused dispatch: $ONLY_SUITE on ${ONLY_DEVICE:-ipad}"
      desktop_reference_round iPadDesktopReference "$IPAD_UDID" "${reference_classes[@]}" || failed=1
      bounded 120 xcrun simctl shutdown "$IPAD_UDID" >/dev/null 2>&1 || true
      # A shut-down device must be booted and checked again by any later round.
      ready_devices="${ready_devices/ $IPAD_UDID / }"
      if [ "${ONLY_DEVICE:-ipad}" != ipad-pro-13 ]; then
        desktop_reference_round iPad11DesktopReference "$IPAD11_UDID" "${reference_classes[@]}" || failed=1
      fi
    else
      # The iPad as the ipad shard prepares it: boot, then the screen recorder, then the
      # rounds. Focused iPad runs that went straight to the install (40822219713,
      # 40823615938) hung in `simctl install` for its whole 5m on Xcode 27; the ipad shard,
      # which starts the recorder first, installed the same build on the same device in
      # 17 s (40794761077). The video is also the receipt a focused iPad run lacked.
      if [ "$label" = iPad ]; then
        ensure_simulator "$udid" iPad-focused-recording || exit 1
        xcrun simctl io "$udid" recordVideo TestReceipts/focused-iPad.mp4 \
          > TestReceipts/focused-iPad-video.log 2>&1 &
        recorder=$!
      fi
      echo "::notice::focused dispatch: HerdrUITests/$ONLY_SUITE on $label only"
      run_suite "$label-${ONLY_SUITE//\//-}" "$udid" 25m "-only-testing:HerdrUITests/$ONLY_SUITE" || failed=1
      stop_recording
    fi
    ;;
  *)
    echo "::error::unknown shard $shard"
    exit 1
    ;;
esac
exit "$failed"
