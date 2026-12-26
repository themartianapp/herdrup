"""Tests for uitest_hittable_lint.py. Tools/ci/check.sh runs them, in CI's Linux job and locally."""
from __future__ import annotations

import textwrap
import unittest
from pathlib import Path

import uitest_hittable_lint as lint


def scan(source: str, path: str = "HerdrUITests/ExampleTests.swift"):
    return lint.scan(Path(path), textwrap.dedent(source))


class TreeTests(unittest.TestCase):
    def test_herdr_ui_tests_have_no_unallowlisted_raw_is_hittable(self):
        hits = lint.lint()
        sites = [site for _, site in hits]
        allowed = lint.allowlist()
        self.assertEqual(len(allowed), len(set(allowed)), "the allowlist names a site twice")
        self.assertEqual(sorted(set(sites) - set(allowed)), [],
                         "raw `.isHittable` can raise on off-screen or clipped elements; "
                         "use `isHittableOnScreen`, `waitForHittable`, or `waitForNotHittable`")
        self.assertEqual(sorted(set(allowed) - set(sites)), [],
                         "drop stale entries from Tools/ci/uitest-hittable-allowlist.txt")


class RawHittableTests(unittest.TestCase):
    def test_raw_is_hittable_calls_fail(self):
        hits = scan("""
            func testExample() {
                XCTAssertTrue(button.isHittable)
                XCTAssertFalse(!row.isHittable)
                _ = items.first(where: \\.isHittable)
            }
            """)
        self.assertEqual(len(hits), 3)

    def test_hittable_predicates_fail(self):
        hits = scan("""
            func testExample() {
                let shown = NSPredicate(format: "hittable == true")
                let gone = NSPredicate(format: "exists == false OR hittable == false")
                let named = NSPredicate(format: "isHittable == %@", true)
                let bare = "hittable" // may be a key: always counts, the allowlist is for the rest
                // let old = NSPredicate(format: "hittable == true")
                let text = "NSPredicate(format: hittable)"
            }
            """)
        self.assertEqual([line for line, _ in hits], [3, 4, 5, 6])

    def test_hittable_predicates_in_other_spellings_fail(self):
        for source, line in (('NSPredicate(\n    format: "hittable == true")', 2),
                             ('NSPredicate.init(format: "hittable == true")', 1),
                             ('let p: NSPredicate = .init(format: "hittable == true")', 1),
                             ('let format = "enabled == 1 AND hittable==1"\nNSPredicate(format: format)', 1),
                             ('NSPredicate(format: #"hittable == true"#)', 1),
                             ('NSPredicate(format: #"label == "a" AND isHittable == true"#)', 1),
                             ('NSPredicate(format: "label == \\"a\\" AND hittable == true")', 1),
                             ('NSPredicate(format: "label == \'a\' AND " + "hittable " + "== true")', 1),
                             ('NSPredicate(format: "enabled == 1 AND hittable " + "== true")', 1),
                             ('NSPredicate(format: """\n    hittable == true\n    """)', 1),
                             ('NSPredicate(format: "1 == hittable")', 1),
                             ('NSPredicate(format: "%K == true", "hittable")', 1),
                             ('NSPredicate(\n    format: "%K == %@", key("a"),\n    "isHittable")', 3)):
            with self.subTest(source):
                self.assertEqual([hit for hit, _ in scan(source)], [line])

    def test_strings_that_only_mention_hittable_pass(self):
        for source in ("NSPredicate(format: \"label CONTAINS 'hittable'\")",
                       "NSPredicate(format: \"label == 'hittable' AND enabled == 1\")",
                       'NSPredicate(format: "label == %@", a) // was NSPredicate(format: "hittable == true")',
                       '/* "hittable == true" /* nested */ x.isHittable */ tap(row)',
                       'XCTAssertTrue(ok, "the oldest message is on screen and hittable")',
                       'XCTAssertTrue(ok, "bottom hittable before: \\(was)")'):
            with self.subTest(source):
                self.assertEqual(scan(source), [])

    def test_safe_helpers_pass(self):
        hits = scan("""
            func testExample() {
                XCTAssertTrue(button.isHittableOnScreen)
                XCTAssertTrue(button.waitForHittable(timeout: 5))
                XCTAssertTrue(button.waitForNotHittable(timeout: 5))
                _ = items.first(where: \\.isHittableOnScreen)
            }
            """)
        self.assertEqual(hits, [])

    def test_waiting_helper_file_is_allowed(self):
        hits = scan("""
            extension XCUIElement {
                var isHittableOnScreen: Bool { hasFrame(within: Self.screenBounds) && isHittable }
                var other: Bool { self.isHittable }
            }
            """, lint.HELPER_FILE)
        self.assertEqual(hits, [])

    def test_comments_and_strings_are_ignored(self):
        hits = scan("""
            // XCTAssertTrue(button.isHittable)
            /// Asking `element.isHittable` raises when off screen.
            /*
               button.isHittable
               /* nested comment with row.isHittable */
               still comment: x.isHittable
            */
            let msg = "button.isHittable should not be flagged"
            let ok = button.isHittableOnScreen // not raw button.isHittable
            """)
        self.assertEqual(hits, [])

    def test_code_alongside_comments_is_still_caught(self):
        hits = scan("""
            let a = button.isHittable // trailing comment
            let b = /* inline */ row.isHittable
            """)
        self.assertEqual(len(hits), 2)


if __name__ == "__main__":
    unittest.main()
