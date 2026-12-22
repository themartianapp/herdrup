#!/usr/bin/env python3
import os
import subprocess
import tempfile
import unittest
from pathlib import Path

import changed_tests as c

ALL = {"ChatTests", "GramTests", "ScrollTests"}
CHAT = ["App/Chat.swift", "HerdrUITests/ChatTests.swift"]


class Pick(unittest.TestCase):
    def test_a_file_picks_the_classes_it_usually_changes_with(self):
        self.assertEqual(c.pick(["App/Chat.swift"], [CHAT, CHAT, ["App/Chat.swift"]], ALL), ({"ChatTests"}, None))

    def test_one_shared_commit_or_a_small_share_is_not_enough(self):
        self.assertEqual(c.pick(["App/Chat.swift"], [CHAT], ALL), (set(), None))
        self.assertEqual(c.pick(["App/Chat.swift"], [CHAT] * 3 + [["App/Chat.swift"]] * 7, ALL)[0], {"ChatTests"})
        self.assertEqual(c.pick(["App/Chat.swift"], [CHAT] * 2 + [["App/Chat.swift"]] * 5, ALL)[0], set())

    def test_an_edited_test_class_is_picked_and_a_deleted_one_is_not(self):
        self.assertEqual(c.pick(["HerdrUITests/GramTests.swift", "HerdrUITests/GoneTests.swift"], [], ALL),
                         ({"GramTests"}, None))

    def test_files_that_are_not_understood_pick_everything(self):
        for path in ("App/New.swift", "HerdrUITests/Support/Tap.swift", "project.yml", ".macserve.json",
                     "Package.resolved", "Vendor/SwiftTerm/Sources/Terminal.swift", "App/Resources/a.html",
                     "App/Assets.xcassets/x.json", ".github/workflows/ci.yml", "HerdrUITests/Helper.swift",
                     "HerdrUITests/Fixtures/a.json", "unknown"):
            picked, why = c.pick(["HerdrUITests/GramTests.swift", path], [CHAT, CHAT], ALL)
            self.assertEqual(picked, ALL, path)
            self.assertIn(path, why)

    def test_files_outside_the_app_pick_nothing(self):
        files = ["Tests/HerdrKitTests/ATests.swift", "docs/a.md", "GuestRelay/src/relay.ts",
                 "HerdrUITests/DesktopGramReferenceShots.swift"]
        self.assertEqual(c.pick(files, [], ALL), (set(), None))


class Select(unittest.TestCase):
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
                commit("1", *CHAT, "App/Gram.swift", "HerdrUITests/GramTests.swift")
                base = commit("2", *CHAT)
                git("switch", "-q", "-c", "pr")
                head = commit("3", "App/Chat.swift")
                self.assertEqual(c.select("main", head), ({"ChatTests"}, None))
                # Later main commits must not teach the answer for this change.
                git("switch", "-q", "main")
                for n in "456": commit(n, "App/Chat.swift", "HerdrUITests/GramTests.swift")
                self.assertEqual(c.select("main", head), ({"ChatTests"}, None))
                git("switch", "-q", "--detach", base)
                git("mv", "App/Chat.swift", "App/Talk.swift")
                git("commit", "-q", "-m", "rename")
                self.assertEqual(c.select("main", "HEAD")[1], "App/Talk.swift has no history")
            finally:
                os.chdir(cwd)


if __name__ == "__main__":
    unittest.main()
