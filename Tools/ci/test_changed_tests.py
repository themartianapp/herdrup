#!/usr/bin/env python3
import json
import os
import re
import subprocess
import sys
import tempfile
import unittest
import unittest.mock
from pathlib import Path

import changed_tests as c

ALL = {"ChatTests", "GramTests", "ScrollTests"}
CHAT = ["App/Chat.swift", "HerdrUITests/ChatTests.swift"]


class Pick(unittest.TestCase):
    def test_a_file_picks_the_classes_it_usually_changes_with(self):
        self.assertEqual(c.pick(["App/Chat.swift"], [CHAT, CHAT, ["App/Chat.swift"]], ALL), (["ChatTests"], None))

    def test_one_shared_commit_or_a_small_share_is_not_enough(self):
        unclear = "App/Chat.swift changed with no class often enough"
        self.assertEqual(c.pick(["App/Chat.swift"], [CHAT, ["App/Chat.swift"]], ALL), ([], unclear))
        self.assertEqual(c.pick(["App/Chat.swift"], [CHAT] * 3 + [["App/Chat.swift"]] * 7, ALL)[0], ["ChatTests"])
        self.assertEqual(c.pick(["App/Chat.swift"], [CHAT] * 2 + [["App/Chat.swift"]] * 5, ALL), ([], unclear))
        # Another file that does pick a class still gives a list.
        self.assertEqual(c.pick(["App/Chat.swift", "HerdrUITests/GramTests.swift"], [["App/Chat.swift"]] * 2, ALL),
                         (["GramTests"], None))

    def test_a_file_close_only_to_a_class_that_cannot_be_picked_is_unclear(self):
        self.assertEqual(c.pick(["App/Chat.swift"], [CHAT] * 3, ALL - {"ChatTests"}),
                         ([], "App/Chat.swift changed with no class often enough"))

    def test_a_class_split_off_another_keeps_its_history(self):
        history = [["App/TopicsView.swift", "HerdrUITests/TopicsTests.swift"]] * 2
        both = {"TopicsTests", "TopicsWideTests"}
        self.assertEqual(c.pick(["App/TopicsView.swift"], history, both), (sorted(both), None))
        # Editing the old class's own tests is no reason to run the new one.
        self.assertEqual(c.pick(["HerdrUITests/TopicsTests.swift"], history, both), (["TopicsTests"], None))

    def test_an_edited_test_class_is_picked_and_a_deleted_one_is_not(self):
        self.assertEqual(c.pick(["HerdrUITests/GramTests.swift", "HerdrUITests/GoneTests.swift"], [], ALL),
                         (["GramTests"], None))

    def test_files_that_are_not_understood_can_affect_every_class(self):
        for path in ("HerdrUITests/Support/Tap.swift", "project.yml", ".macserve.json",
                     "Package.resolved", "Package.swift",
                     "Tests/HerdrKitTests/MockWireFixtures.swift", "Vendor/SwiftTerm/Sources/Terminal.swift", "App/Resources/a.html",
                     "App/Assets.xcassets/x.json", ".github/workflows/ci.yml", "HerdrUITests/Helper.swift",
                     "HerdrUITests/Fixtures/a.json", "unknown"):
            picked, why = c.pick(["HerdrUITests/GramTests.swift", path], [CHAT, CHAT, [path], [path]], ALL)
            self.assertEqual(picked, [], path)
            self.assertIn(path, why)

    def test_files_outside_the_app_pick_nothing(self):
        files = ["Tests/HerdrKitTests/ATests.swift", "docs/a.md", "HerdrFontTests/New.swift", "HerdrInAppTests/New.swift", "GuestRelay/src/relay.ts",
                 "HerdrUITests/DesktopGramReferenceShots.swift"]
        self.assertEqual(c.pick(files, [], ALL), ([], None))

    def test_a_file_with_one_past_commit_can_affect_every_class(self):
        self.assertEqual(c.pick(["App/Chat.swift"], [CHAT], ALL), ([], "App/Chat.swift has too little history"))

    def test_nothing_the_app_or_its_ui_tests_build_from_is_ignored(self):
        text = (Path(__file__).resolve().parents[2] / "project.yml").read_text()
        targets = re.split(r"^  (\w+):\n", text.split("\ntargets:\n")[1], flags=re.M)
        blocks = dict(zip(targets[1::2], targets[2::2]))
        paths = [p for name in ("Herdr", "HerdrUITests") for p in re.findall(r"^      - path: (\S+)", blocks[name], re.M)]
        self.assertIn("Tests/HerdrKitTests/MockWireFixtures.swift", paths)
        for path in paths:
            self.assertIsNone(c.NOT_UI.match(path if Path(path).suffix else path + "/"), path)

    def test_the_edited_class_comes_first_then_the_ones_changed_together_most(self):
        both = ["App/Chat.swift", "HerdrUITests/ChatTests.swift", "HerdrUITests/ScrollTests.swift"]
        history = [both, both, ["App/Chat.swift", "HerdrUITests/ScrollTests.swift"]]
        self.assertEqual(c.pick(["App/Chat.swift", "HerdrUITests/GramTests.swift"], history, ALL)[0],
                         ["GramTests", "ScrollTests", "ChatTests"])


class Limit(unittest.TestCase):
    def test_classes_join_in_order_while_they_fit(self):
        self.assertEqual(c.limit(["ChatViewTests", "TopicsTests", "ChatUXSmokeTests", "PagingTests"]),
                         (["ChatViewTests", "TopicsTests"], ["ChatUXSmokeTests", "PagingTests"]))
        # A class that does not fit does not stop a shorter one behind it.
        self.assertEqual(c.limit(["TerminalControlTests", "ChatViewTests", "PagingTests"]),
                         (["TerminalControlTests", "PagingTests"], ["ChatViewTests"]))

    def test_the_closest_class_runs_even_when_it_is_over_the_limit_alone(self):
        self.assertEqual(c.limit(["GramTests", "PagingTests"]), (["GramTests"], ["PagingTests"]))
        self.assertEqual(c.limit([]), ([], []))

    def test_at_most_six_classes(self):
        with unittest.mock.patch.object(c, "DEFAULT_MINUTES", 0.1):
            run, left_out = c.limit(list("abcdefgh"))
        self.assertEqual((run, left_out), (list("abcdef"), ["g", "h"]))


class Select(unittest.TestCase):
    def test_warns_only_for_a_changed_original_with_an_unchanged_copy(self):
        with tempfile.TemporaryDirectory() as d:
            def git(*args):
                subprocess.run(["git", "-c", "user.name=t", "-c", "user.email=t@t", *args],
                               cwd=d, capture_output=True, check=True)

            git("init", "-q", "-b", "main")
            shards = {"iphone-terminal": [], "iphone-app": ["HerdrUITests/ChatTests"], "iphone-3": []}
            Path(d, ".macserve.json").write_text(json.dumps({"ui_test": {"shards": shards}}))
            original = Path(d, "HerdrUITests/ChatTests.swift")
            copy = Path(d, "HerdrInAppTests/InAppPhoneTests.swift")
            original.parent.mkdir()
            copy.parent.mkdir()
            pair = "    /// In-process version of `HerdrUITests/ChatTests/testBack`.\n    @MainActor\n"
            original.write_text("    func testBack() throws {\n        back()\n    }\n")
            copy.write_text(pair + "    func testClose() async throws {\n        tap()\n    }\n")
            other = "    func testOther() {\n        show()\n    }\n"
            for path in (original, copy):
                path.write_text(path.read_text() + other)
            git("add", ".")
            git("commit", "-qm", "base")
            git("switch", "-qc", "pr")

            def warnings():
                git("commit", "-qam", "edit")
                run = subprocess.run([sys.executable, c.__file__, "--base", "main", "--head", "HEAD"],
                                     cwd=d, text=True, capture_output=True, check=True)
                self.assertEqual(json.loads(run.stdout)["classes"], ["ChatTests"])
                return run.stderr

            original.write_text(original.read_text().replace("show()", "hide()"))
            self.assertEqual(warnings(), "")
            original.write_text(original.read_text().replace("back()", "closeSheet(); back()"))
            copy.write_text(copy.read_text().replace("show()", "hide()"))
            warning = warnings()
            self.assertIn("::warning file=HerdrUITests/ChatTests.swift::testBack", warning)
            self.assertIn("testClose", warning)
            self.assertIn("HerdrInAppTests/InAppPhoneTests.swift", warning)
            copy.write_text(copy.read_text().replace("tap()", "closeSheet(); tap()"))
            self.assertEqual(warnings(), "")

    def test_learns_only_from_history_before_the_change_and_sees_both_sides_of_a_rename(self):
        cwd = os.getcwd()
        with tempfile.TemporaryDirectory() as d:
            try:
                os.chdir(d)
                git = lambda *a: subprocess.run(["git", "-c", "user.name=t", "-c", "user.email=t@t", *a],
                                                check=True, capture_output=True, text=True).stdout.strip()
                def commit(text, *paths):
                    for p in paths:
                        Path(p).parent.mkdir(parents=True, exist_ok=True)
                        Path(p).write_text(text * 40)
                    git("add", "-A")
                    git("commit", "-q", "-m", text)
                    return git("rev-parse", "HEAD")
                git("init", "-q", "-b", "main")
                shards = {"iphone-terminal": ["HerdrUITests/GramTests"], "iphone-app": ["HerdrUITests/ChatTests"], "iphone-3": [],
                          "ipad": ["HerdrUITests/PadTests"]}
                Path(".macserve.json").write_text(json.dumps({"ui_test": {"shards": shards}}))
                commit("1", *CHAT, "App/Gram.swift", "HerdrUITests/GramTests.swift")
                base = commit("2", *CHAT)
                git("switch", "-q", "-c", "pr")
                head = commit("3", "App/Chat.swift")
                self.assertEqual(c.select("main", head), (["ChatTests"], None))
                self.assertEqual(c.answer("main", head), {"head_sha": head, "result": "list", "classes": ["ChatTests"],
                                                          "left_out": [], "reason": None})
                # Later main commits must not teach the answer for this change.
                git("switch", "-q", "main")
                for n in "456": commit(n, "App/Chat.swift", "HerdrUITests/GramTests.swift")
                self.assertEqual(c.select("main", head), (["ChatTests"], None))
                git("switch", "-q", "--detach", base)
                git("mv", "App/Chat.swift", "App/Talk.swift")
                git("commit", "-q", "-m", "rename")
                self.assertEqual(c.select("main", "HEAD")[1], "App/Talk.swift has too little history")
                self.assertEqual(c.answer("main", "HEAD")["result"], "everything")
                # An iPad-only class would skip itself on the iPhone and look passed.
                git("switch", "-q", "--detach", base)
                commit("7", "HerdrUITests/PadTests.swift")
                self.assertEqual(c.answer("main", "HEAD")["result"], "none")
            finally:
                os.chdir(cwd)


if __name__ == "__main__":
    unittest.main()
