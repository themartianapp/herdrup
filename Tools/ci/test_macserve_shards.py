#!/usr/bin/env python3
"""The device suite's macserve shards in .macserve.json cover every test class. Linux, seconds:
Tools/ci/check.sh runs it in CI's Linux job.

macserve's UI-test template runs exactly the -only-testing selectors a ui_test shard lists, so
a new test class that no shard names would run nowhere. Every class with test methods in
HerdrFontTests must therefore appear as a whole class in the `font` shard, and every one in
HerdrUITests in an iPhone shard (iphone-terminal or iphone-app, exactly one of them), or, for
an iPad-only class, as a whole class in the ipad shard, or be one of the classes the
`desktop-refs` script shard runs (Herdrup Desktop's references, ui-shard.sh
DESKTOP_REFERENCE_CLASSES). Every selector must
name an existing class or method, and every script shard's `run` an executable file. The
Herdr scheme's test action holds only hosted bundles: macserve's UI shards import one shared
.xctestrun, which a hostless package test target would break.

The `smoke` shard is the fast tier's: a few dozen tests run on every push, while the full
shards above still run before merge. It may overlap them, but only as a subset: each smoke
selector's class runs whole in an iPhone shard, so the full tier never misses what smoke runs.
Smoke does not count as a class's home. macserve refuses a shard with more than 32 selectors.

The `captures` shard is on demand (no PR runs it): it holds the capture-only classes, which
attach screenshots and assert little. A class there has no iPhone home, so the shard must name
exactly CAPTURE_CLASSES: moving an ordinary class into it would silently drop it from PRs.

`iphone-3` is STAGED: macserve's policy does not run it yet (phobos, gitmoot 599838). Until the
policy revision that adds mac-evidence/full/iphone-3 is live and has posted on a canary head, its
classes keep their homes in iphone-app/iphone-terminal, so it may only repeat whole classes
those shards run. The cutover then makes iphone-3 a home and removes the overlap.

A shard names classes of one bundle only. When HerdrFontTests (hosted in the app) and
HerdrUITests share a job, the simulator that ran the font tests often refuses to launch the UI
test runner ("prevent launch"), and the job fails with no failed test (2026-12-22: 17 of 85 jobs,
none in a shard with one bundle). `font` holds every HerdrFontTests class; its check,
mac-evidence/full/font, is required on main."""
import json
import os
import pathlib
import re
import subprocess
import tempfile
import textwrap
import unittest

from changed_tests import IPHONE_SHARDS

ROOT = pathlib.Path(__file__).resolve().parents[2]
SMOKE_SHARD = "smoke"
STAGED_IPHONE_SHARD = "iphone-3"
FONT_SHARD = "font"
IN_APP_SHARD = "in-app"
CAPTURES_SHARD = "captures"
# Capture-only classes: they exist to attach screenshots, not to catch regressions.
CAPTURE_CLASSES = {
    "HerdrUITests/ChatScreenshotTests",
    "HerdrUITests/StoreScreenshotTests",
    "HerdrUITests/WidgetGalleryTests",
}
MAX_SELECTORS = 32


def test_classes(target):
    """{class: {test method names}} for the classes with tests under ROOT/target: any
    top-level class, whatever it inherits from. An indented one is a helper inside a test class."""
    classes = {}
    for path in sorted((ROOT / target).rglob("*.swift")):
        source = path.read_text()
        heads = list(re.finditer(r"^(?:@\w+\s+)*(?:[a-z]\w*(?:\(\w+\))?\s+)*class\s+(\w+)\s*:", source, re.M))
        for index, head in enumerate(heads):
            end = heads[index + 1].start() if index + 1 < len(heads) else len(source)
            methods = set(re.findall(r"func\s+(test\w*)\s*\(", source[head.start():end]))
            if methods:
                classes.setdefault(head.group(1), set()).update(methods)
    return {"%s/%s" % (target, name): methods for name, methods in classes.items()}


class MacserveShardTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        config = json.loads((ROOT / ".macserve.json").read_text())
        cls.ui = config["ui_test"]["shards"]
        cls.script = config["script"]["shards"]
        cls.project = (ROOT / "project.yml").read_text()
        cls.classes = {**test_classes("HerdrUITests"), **test_classes("HerdrFontTests")}
        cls.in_app = test_classes("HerdrInAppTests")
        cls.ui_shard = (ROOT / "Tools/ci/ui-shard.sh").read_text()
        references = re.search(r"^DESKTOP_REFERENCE_CLASSES=\(([^)]*)\)", cls.ui_shard, re.M)
        cls.script_classes = {"HerdrUITests/" + name for name in references.group(1).split()}

    def test_selectors_name_existing_classes_and_methods(self):
        for shard, selectors in self.ui.items():
            for selector in selectors:
                target, name, *method = selector.split("/")
                key = "%s/%s" % (target, name)
                known = self.in_app if shard == IN_APP_SHARD else self.classes
                self.assertIn(key, known, "%s: %s is no test class" % (shard, selector))
                if method:
                    self.assertIn(method[0].removesuffix("()"), known[key], "%s: %s" % (shard, selector))

    def test_every_class_runs_in_one_iphone_shard_or_on_ipad(self):
        whole = {shard: {s for s in selectors if s.count("/") == 1} for shard, selectors in self.ui.items()}
        captures = whole.get(CAPTURES_SHARD, set())
        for key in sorted(self.classes):
            if key.startswith("HerdrFontTests/"):
                continue  # test_font_tests_never_share_a_shard_with_ui_tests
            homes = [shard for shard in IPHONE_SHARDS if key in whole[shard]]
            if key in self.script_classes:
                self.assertEqual(homes, [], "%s runs in desktop-refs; no iPhone shard needs it" % key)
                continue
            if key in captures:
                self.assertEqual(homes, [], "%s runs in on-demand %s; no iPhone shard needs it" % (key, CAPTURES_SHARD))
                continue
            self.assertLessEqual(len(homes), 1, "%s is in more than one iPhone shard: %s" % (key, homes))
            self.assertTrue(homes or key in whole["ipad"],
                            "%s is in no shard: add it to %s, or to ipad if it is iPad-only" % (key, IPHONE_SHARDS))
        self.assertTrue(self.script_classes <= set(self.classes), "DESKTOP_REFERENCE_CLASSES names a missing class")

    def test_the_in_app_shard_holds_every_in_app_class(self):
        self.assertEqual(sorted(self.ui[IN_APP_SHARD]), sorted(c for c, methods in self.in_app.items() if methods),
                         "every HerdrInAppTests class with tests runs in %s, once" % IN_APP_SHARD)

    def test_in_app_tests_do_not_replace_their_originals_yet(self):
        # Each in-app test names the UI test it copies. The originals stay until the group has
        # shown 20 clean full runs; then this test goes, together with them.
        named, copies = {}, []
        for path in sorted((ROOT / "HerdrInAppTests").rglob("*.swift")):
            above = []  # the comment and attribute lines right above the current line
            for line in path.read_text().splitlines():
                test = re.search(r"\bfunc\s+(test\w*)\s*\(", line)
                if test:
                    original = re.search(r"In-process version of `(HerdrUITests/\w+/\w+)`", "\n".join(above))
                    self.assertTrue(original, "%s: %s names no original" % (path.name, test.group(1)))
                    self.assertNotIn(original.group(1), named, "two in-app tests copy one original")
                    named[original.group(1)] = path.name
                    copies.append(test.group(1))
                above = above + [line] if re.match(r"\s*(///|@)", line) else []
        # A test in a class `test_classes` does not recognise would run in no shard.
        self.assertEqual(sorted(copies), sorted(m for methods in self.in_app.values() for m in methods),
                         "an in-app test is outside a recognised test class")
        for selector, source in named.items():
            key, method = selector.rsplit("/", 1)
            self.assertIn(method, self.classes.get(key, ()), "%s copies %s, which is gone" % (source, selector))

    def test_captures_holds_exactly_the_capture_only_classes(self):
        self.assertEqual(set(self.ui[CAPTURES_SHARD]), CAPTURE_CLASSES,
                         "%s is on demand: only CAPTURE_CLASSES may skip the PR shards" % CAPTURES_SHARD)

    def test_smoke_is_a_subset_of_the_iphone_shards(self):
        smoke = self.ui[SMOKE_SHARD]
        self.assertEqual(len(smoke), len(set(smoke)), "smoke names a selector twice")
        full = {selector for shard in IPHONE_SHARDS for selector in self.ui[shard]}
        for selector in smoke:
            key = "/".join(selector.split("/")[:2])
            self.assertTrue(key in full or selector in full,
                            "smoke: %s runs in no iPhone shard, so the full tier would skip it" % selector)

    def test_the_staged_iphone_shard_only_repeats_iphone_classes(self):
        staged = self.ui[STAGED_IPHONE_SHARD]
        self.assertEqual(len(staged), len(set(staged)), "iphone-3 names a selector twice")
        full = {selector for shard in IPHONE_SHARDS for selector in self.ui[shard]}
        for selector in staged:
            self.assertEqual(selector.count("/"), 1, "iphone-3: %s is not a whole class" % selector)
            self.assertIn(selector, full, "iphone-3: %s has no home in %s yet" % (selector, IPHONE_SHARDS))

    def test_font_tests_never_share_a_shard_with_ui_tests(self):
        self.assertEqual(set(self.ui[FONT_SHARD]), {key for key in self.classes if key.startswith("HerdrFontTests/")},
                         "font runs every HerdrFontTests class and nothing else")
        for shard, selectors in self.ui.items():
            self.assertEqual(len({s.split("/")[0] for s in selectors}), 1,
                             "%s mixes test bundles; font tests go in %s" % (shard, FONT_SHARD))

    def test_every_shard_fits_macserve(self):
        for shard, selectors in self.ui.items():
            self.assertLessEqual(len(selectors), MAX_SELECTORS, "%s has more than %d selectors" % (shard, MAX_SELECTORS))

    def test_every_script_shard_runs_an_executable_file(self):
        for shard, spec in self.script.items():
            run = ROOT / spec["run"]
            self.assertTrue(run.is_file() and os.access(run, os.X_OK), "%s: %s is no executable file" % (shard, run))
        for shard in ("desktop-refs", "settings-stack"):
            self.assertRegex(self.ui_shard, r"(?m)^  %s\)$" % re.escape(shard), "ui-shard.sh has no %s case" % shard)

    def test_ipad_script_moved_out_of_the_long_script_lane(self):
        # 2026-11-19: AgentListChromeTests runs in the ipad UI-test shard; the Settings
        # regression, SwiftTerm's UIKit API tests and the built-version check keep a short
        # script shard; no shard may quietly bring the long one back.
        self.assertNotIn("ipad-script", self.script)
        self.assertIn("HerdrUITests/AgentListChromeTests", self.ui["ipad"])
        self.assertEqual(self.script["settings-stack"]["run"], "Tools/ci/macserve-settings-stack.sh")
        case = re.search(r"(?ms)^  settings-stack\)$(.*?)^    ;;$", self.ui_shard)
        self.assertIsNotNone(case, "ui-shard.sh has no settings-stack case")
        for step in ("testCompactSettingsSurviveResizeAndResume", "swiftterm_api iPad", "swiftterm_api iPhone"):
            self.assertIn(step, case.group(1), "settings-stack no longer runs %s" % step)
        self.assertIn("CFBundleShortVersionString", case.group(1), "the built-version check is gone")

    def test_settings_stack_retries_once_only_when_nothing_was_tested(self):
        # The shard's own case and helpers over a fake test run. Its bundle never lists a test, so
        # the log alone has to stop the retry; "broken" is a run whose watcher failed.
        case = re.search(r"(?ms)^  settings-stack\)$(.*?)^    ;;$", self.ui_shard).group(1)
        helpers = "".join(re.search(r"(?ms)^%s\(\) \{\n.*?^\}\n" % name, self.ui_shard).group(0)
                          for name in ("settings_device_run", "recover_simulator", "ran_no_test_case", "lost_app_launch"))
        refused, ran, late = ("65", "none"), ("65", "failed"), ("124", "none")
        died, stopped, broken = ("65", "started"), ("130", "none"), ("65", "broken")
        # The simulator lost app.launch(): alone, with a second error, with a crash report,
        # with attachments that cannot be read, and as a timeout. `later` lost the app after
        # the launch, and `asserted` is one failed check.
        lost, more, crashed, unread = ("65", "lost"), ("65", "lost-more"), ("65", "lost-crash"), ("65", "lost-unread")
        later, asserted = ("65", "lost-later"), ("65", "asserted")
        for attempts, runs, passes in (
                ([("0", "passed")], 1, True), ([refused, ("0", "passed")], 2, True), ([refused, refused], 2, False),
                ([refused, ran], 2, False), ([ran, ("0", "passed")], 1, False), ([late, ("0", "passed")], 1, False),
                ([died, ("0", "passed")], 1, False), ([stopped, ("0", "passed")], 1, False),
                ([broken, ("0", "passed")], 1, False), ([lost, ("0", "passed")], 2, True), ([lost, lost], 2, False),
                ([lost, ran], 2, False), ([more, ("0", "passed")], 1, False), ([crashed, ("0", "passed")], 1, False),
                ([later, ("0", "passed")], 1, False), ([asserted, ("0", "passed")], 1, False),
                ([unread, ("0", "passed")], 1, False), (["124 lost".split(), ("0", "passed")], 1, False)):
            with self.subTest(attempts=attempts), tempfile.TemporaryDirectory() as work:
                work = pathlib.Path(work)
                (work / "TestReceipts").mkdir()
                products = work / ".build-dd-settings-stack/Build/Products"
                products.mkdir(parents=True)
                (products / "Herdr_iphonesimulator.xctestrun").write_text("")
                (work / "attempts").write_text("".join("%s %s\n" % tuple(a) for a in attempts))
                script = work / "case.sh"
                script.write_text(textwrap.dedent("""\
                    TIMEOUT_BIN=true XCRESULT_TESTS="$1" EXPECTED=1 SETTINGS_APP_UNDER_TEST=app watcher_failed= recovered_rounds=" "
                    failed=0 IPAD_UDID=ipad IPHONE_UDID=iphone ready_devices=" ipad iphone " cold_booted=" "
                    beautify() { cat >/dev/null; }
                    bounded() {
                      shift
                      case "$*" in
                        *"test-results tests"*) echo '{"testNodes":[]}' ;;
                        *xcresulttool*)
                          mkdir -p "${!#}"
                          case "$what" in lost-crash) : >"${!#}/Herdr.ips" ;; lost-unread) return 1 ;; esac ;;
                      esac
                    }
                    bundle_short_version() { sed -n 's/^ *MARKETING_VERSION: "\\(.*\\)"$/\\1/p' project.yml | head -1; }
                    prepare_round() { return 0; }
                    reprepare_round() { echo PREPARE >>calls; }
                    stop_recording() { :; }
                    check_device_runtime() { return 0; }
                    accessibility_stopped() { return 1; }
                    swiftterm_api() { return 0; }
                    watched_test_run() {
                      echo RUN >>calls
                      [ ! -e TestReceipts/settings-device-stack-first.xcresult ] || { echo STALE >>calls; return 70; }
                      read -r code what < <(sed -n "$(grep -c RUN calls)p" attempts)
                      line="Test Case '-[HerdrUITests.SettingsTests testCompactSettingsSurviveResizeAndResume]'"
                      case "$what" in
                        none) echo "encountered an error" ;;
                        broken) watcher_failed=1 ;;
                        started) echo "$line started." ;;
                        asserted)
                          echo "$line started."
                          echo "/w/SettingsTests.swift:84: error: -[HerdrUITests.SettingsTests testCompactSettingsSurviveResizeAndResume] : XCTAssertTrue failed"
                          echo "$line failed (6.553 seconds)." ;;
                        lost*)
                          at=Launch.swift:33; [ "$what" != lost-later ] || at=SettingsTests.swift:61
                          echo "$line started."
                          echo "/w/$at: error: -[HerdrUITests.SettingsTests testCompactSettingsSurviveResizeAndResume] : Failed to get launch progress for <XCUIApplicationImpl: 0x1 com.jerryfane.herdr at /w/Herdr.app>: Simulator device failed to launch com.jerryfane.herdr. No such process. (Underlying Error: Application launch for 'com.jerryfane.herdr' did not return a process handle nor launch error. No such process)"
                          [ "$what" != lost-more ] || echo "/w/SettingsTests.swift:84: error: -[HerdrUITests.SettingsTests testCompactSettingsSurviveResizeAndResume] : XCTAssertTrue failed"
                          echo "$line failed (6.553 seconds)." ;;
                        *) echo "$line started."; echo "$line $what (1.000 seconds)." ;;
                      esac >"$1"
                      : >TestReceipts/settings-device-stack-first.xcresult
                      return "$code"
                    }
                    """) + helpers + case + '\necho "failed=$failed"\n')
                (work / "project.yml").write_text(self.project)
                run = subprocess.run(["bash", str(script), str(ROOT / "Tools/ci/xcresult-tests.py")], cwd=work, capture_output=True, text=True, timeout=30)
                calls = (work / "calls").read_text().split()
                self.assertEqual((calls.count("RUN"), calls.count("PREPARE"), "STALE" in calls), (runs, runs - 1, False),
                                 run.stdout + run.stderr)
                self.assertIn("failed=%d" % (not passes), run.stdout, run.stdout + run.stderr)

    def test_settings_stack_checks_the_version_of_the_bundle_it_installs(self):
        # One source for the bundle (#1123 review): runs ui-shard.sh's settings-stack case with
        # the Debug and Distribution bundles at distinct versions, and requires the built-version
        # check to read the very bundle the Settings regression installs, whatever the variables
        # are called. The shard's own bundle_short_version, prepare_round and install steps run
        # (#1176 review): only the commands under them are fakes, PlistBuddy (which logs each
        # version read) and xcrun (which logs each simctl install, then fails it so the round
        # stops there), so a helper that reads or installs another bundle fails this too.
        case = re.search(r"(?ms)^  settings-stack\)$(.*?)^    ;;$", self.ui_shard)
        self.assertIsNotNone(case, "ui-shard.sh has no settings-stack case")
        apps = re.findall(r"(?m)^(?:SETTINGS_)?APP_UNDER_TEST=\S+$", self.ui_shard)
        self.assertEqual(len(apps), 2, "ui-shard.sh should set the Debug and the Settings app under test")
        version = re.search(r'(?m)^ +MARKETING_VERSION: "([^"]+)"$', self.project).group(1)
        helpers = []
        for name in ("bundle_identifier", "bundle_short_version", "simulator_is_dead",
                     "prepare_round", "reprepare_round", "install_app_under_test", "settings_device_setup"):
            body = re.search(r"(?ms)^%s\(\) \{\n.*?^\}\n" % name, self.ui_shard)
            self.assertIsNotNone(body, "ui-shard.sh has no %s()" % name)
            helpers.append(body.group(0))
        helpers = "".join(helpers)
        self.assertIn("/usr/libexec/PlistBuddy", helpers, "the bundle helpers no longer read with PlistBuddy")
        with tempfile.TemporaryDirectory() as work:
            work = pathlib.Path(work)
            bin_dir = work / "bin"
            bin_dir.mkdir()
            log = work / "log"
            fakes = {
                "PlistBuddy": textwrap.dedent("""\
                    #!/bin/bash
                    app="${3%%/Info.plist}"
                    case "$2" in
                      *CFBundleShortVersionString*)
                        echo "READ $app" >>"$FAKE_LOG"
                        case "$app" in *Debug-iphonesimulator*) echo 0.0.1-debug ;; *) echo "%s" ;; esac ;;
                      *CFBundleIdentifier*) echo com.jerryfane.herdr ;;
                      *) exit 1 ;;
                    esac
                    """) % version,
                "xcrun": textwrap.dedent("""\
                    #!/bin/bash
                    if [ "$1 $2" = "simctl install" ]; then echo "INSTALL $4" >>"$FAKE_LOG"; exit 1; fi
                    exit 0
                    """),
                "xcodebuild": "#!/bin/bash\nexit 0\n",
                # timeout's options and duration, then the command itself.
                "timeout": textwrap.dedent("""\
                    #!/bin/bash
                    while [ "${1#-}" != "$1" ]; do shift; done
                    shift
                    exec "$@"
                    """),
            }
            for name, text in fakes.items():
                (bin_dir / name).write_text(text)
                (bin_dir / name).chmod(0o755)
            prelude = textwrap.dedent("""\
                export FAKE_LOG="$1"
                TIMEOUT_BIN=timeout
                beautify() { cat >/dev/null; }
                bounded() { shift; "$@"; }
                boot_simulator() { return 0; }
                recover_simulator() { return 1; }
                watched_test_run() { return 0; }
                accessibility_stopped() { return 1; }
                swiftterm_api() { return 0; }
                failed=0 IPAD_UDID=ipad IPHONE_UDID=iphone ready_devices=" ipad iphone " dead_simulators=" "
                """)
            (work / "TestReceipts").mkdir()
            products = work / ".build-dd-settings-stack/Build/Products"
            products.mkdir(parents=True)
            (products / "Herdr_iphonesimulator.xctestrun").write_text("")
            for line in apps:
                (work / line.split("=", 1)[1]).mkdir(parents=True, exist_ok=True)
            (work / "project.yml").write_text(self.project)
            script = work / "case.sh"
            script.write_text(prelude + helpers.replace("/usr/libexec/PlistBuddy", str(bin_dir / "PlistBuddy"))
                              + "\n".join(apps) + "\n" + case.group(1))
            env = dict(os.environ, PATH="%s:%s" % (bin_dir, os.environ.get("PATH", "")))
            run = subprocess.run(["bash", str(script), str(log)], cwd=work, capture_output=True,
                                 text=True, timeout=30, env=env)
            lines = log.read_text().splitlines() if log.exists() else []
        reads = [line[len("READ "):] for line in lines if line.startswith("READ ")]
        installs = [line[len("INSTALL "):] for line in lines if line.startswith("INSTALL ")]
        self.assertEqual(len(installs), 1, "settings-stack should install one app: %s\n%s" % (lines, run.stderr))
        self.assertEqual(reads, installs, "the built-version check must read the app settings-stack installs")
        self.assertTrue(installs[0].endswith("/Distribution-iphonesimulator/Herdr.app"),
                        "settings-stack must install and check the Distribution app: %s" % installs[0])
        self.assertNotIn("::error::built version", run.stdout, run.stdout)

    def test_the_herdr_scheme_tests_only_hosted_bundles(self):
        # Review of #750: SwiftTerm's package test target in the Herdr scheme's test action
        # added TestHostPath="__PLATFORMS__/…/Xcode/Agents/xctest" to the shared .xctestrun,
        # which macserve's product import refuses as outside the products: every UI shard
        # failed with no test run. Hostless package tests run from their own scheme
        # (ui-shard.sh swiftterm_api, in settings-stack), and no unit_test shard selects them.
        scheme = re.search(r"^    scheme:\n      testTargets:\n((?:        - .*\n)+)", self.project, re.M)
        self.assertIsNotNone(scheme, "project.yml's Herdr target has no scheme testTargets")
        self.assertNotIn("package:", scheme.group(1))
        self.assertNotIn("unit_test", json.loads((ROOT / ".macserve.json").read_text()))


if __name__ == "__main__":
    unittest.main()
