"""Tests for uitest_config_lint.py. Tools/ci/check.sh runs them, in CI's Linux job and locally."""
from __future__ import annotations

import textwrap
import unittest
from pathlib import Path

import uitest_config_lint as lint


def scan(source: str, path: str = "App/Example.swift"):
    return lint.scan(Path(path), textwrap.dedent(source))


class TreeTests(unittest.TestCase):
    def test_app_reads_its_configuration_only_through_uitestconfig_in_debug(self):
        errors, _ = lint.lint()
        self.assertEqual(errors, [])

    def test_cached_reads_are_exactly_the_allowlist(self):
        _, sites = lint.lint()
        allowed = lint.allowlist()
        self.assertEqual(len(allowed), len(set(allowed)), "the allowlist names a site twice")
        self.assertEqual(sorted(set(sites) - set(allowed)), [],
                         "a configuration read cached once per process keeps the first test's value "
                         "after a reconfigure: read it each time")
        self.assertEqual(sorted(set(allowed) - set(sites)), [],
                         "the allowlist only shrinks: drop the entries no longer in App/")


class ProcessReadTests(unittest.TestCase):
    def test_a_process_environment_read_outside_uitestconfig_fails(self):
        errors, _ = scan("""
            #if DEBUG
            func f() -> Bool { ProcessInfo.processInfo.environment["HERDR_X"] == "1" }
            #endif
            """)
        self.assertEqual(len(errors), 1)
        self.assertIn("through UITestConfig", errors[0])

    def test_arguments_and_getenv_count_as_process_reads(self):
        errors, _ = scan("""
            #if DEBUG
            let a = ProcessInfo.processInfo.arguments
            let b = getenv("HERDR_X")
            #endif
            """)
        self.assertEqual(len(errors), 2)

    def test_uitestconfig_itself_may_read_the_process_inside_debug(self):
        errors, _ = scan("""
            #if DEBUG
            enum UITestConfig { static var e = ProcessInfo.processInfo.environment }
            #endif
            """, lint.CONFIG_FILE)
        self.assertEqual(errors, [])

    def test_uitestconfig_outside_debug_fails(self):
        errors, _ = scan("""
            enum UITestConfig { static var e = ProcessInfo.processInfo.environment }
            """, lint.CONFIG_FILE)
        self.assertEqual(len(errors), 1)
        self.assertIn("wholly inside #if DEBUG", errors[0])


class DebugScopeTests(unittest.TestCase):
    def test_a_read_outside_debug_fails(self):
        errors, _ = scan("""
            func f() -> Bool { UITestConfig.environment["HERDR_X"] == "1" }
            """)
        self.assertEqual(len(errors), 1)
        self.assertIn("DEBUG-only", errors[0])

    def test_a_read_in_the_else_branch_fails(self):
        errors, _ = scan("""
            #if DEBUG
            func f() -> Bool { false }
            #else
            func f() -> Bool { UITestConfig.environment["HERDR_X"] == "1" }
            #endif
            """)
        self.assertEqual(len(errors), 1)

    def test_debug_and_another_condition_is_debug_only(self):
        errors, _ = scan("""
            #if DEBUG && canImport(UIKit)
            func f() -> Bool { UITestConfig.environment["HERDR_X"] == "1" }
            #endif
            """)
        self.assertEqual(errors, [])

    def test_debug_or_another_condition_is_not(self):
        errors, _ = scan("""
            #if DEBUG || targetEnvironment(simulator)
            func f() -> Bool { UITestConfig.environment["HERDR_X"] == "1" }
            #endif
            """)
        self.assertEqual(len(errors), 1)


class CachedReadTests(unittest.TestCase):
    def kinds(self, source: str) -> list[str]:
        errors, cached = scan("#if DEBUG\n" + textwrap.dedent(source) + "\n#endif\n")
        self.assertEqual(errors, [])
        return [kind for kind, _ in cached]

    def test_static_initializers_are_cached(self):
        self.assertEqual(self.kinds("""
            enum M {
                static let on = UITestConfig.environment["HERDR_X"] == "1"
                private static let reset: Void = {
                    if UITestConfig.environment["HERDR_Y"] == "reset" { clear() }
                }()
            }
            """), ["static", "static"])

    def test_lazy_and_file_scope_values_are_cached(self):
        self.assertEqual(self.kinds("""
            let globalFlag = UITestConfig.environment["HERDR_X"] == "1"
            final class C {
                lazy var mode = UITestConfig.environment["HERDR_Y"]
            }
            """), ["global", "lazy"])

    def test_a_singletons_stored_property_is_cached(self):
        self.assertEqual(self.kinds("""
            final class Store {
                static let shared = Store()
                private let env = UITestConfig.environment
            }
            """), ["singleton property"])

    def test_a_shared_made_per_configuration_is_not_a_singleton(self):
        self.assertEqual(self.kinds("""
            final class Store {
                static var shared: Store { UITestConfig.cached { Store() } }
                private let fails = UITestConfig.environment["HERDR_X"] == "1"
            }
            """), [])

    def test_a_one_line_type_still_shows_its_static(self):
        self.assertEqual(self.kinds("""
            enum M { static let on = UITestConfig.environment["HERDR_X"] == "1" }
            """), ["static"])

    def test_a_local_inside_a_static_initializer_is_cached(self):
        self.assertEqual(self.kinds("""
            enum M {
                static let mode: String = {
                    let raw = UITestConfig.environment["HERDR_X"] ?? ""
                    switch raw {
                    case "a":
                        let other = UITestConfig.environment["HERDR_Y"]
                        return other ?? raw
                    default:
                        return raw
                    }
                }()
            }
            """), ["static"])

    def test_a_cached_read_names_its_key_and_a_read_each_time_names_none(self):
        self.assertEqual(lint.cached_keys(textwrap.dedent("""
            enum M {
                static let on = UITestConfig.environment["HERDR_A"] == "1"
                static var each: Bool { UITestConfig.environment["HERDR_B"] == "1" }
            }
            """)), {"HERDR_A"})

    def test_a_cached_whole_environment_names_every_key_of_its_file(self):
        self.assertEqual(lint.cached_keys(textwrap.dedent("""
            final class Store {
                static let shared = Store()
                private let env = UITestConfig.environment
                var a: Bool { env["HERDR_A"] == "1" }
                var b: String? { env["HERDR_B"] }
            }
            """)), {"HERDR_A", "HERDR_B"})

    def test_a_singletons_init_is_cached(self):
        self.assertEqual(self.kinds("""
            final class Store {
                static let shared = Store()
                private var mode: String?
                private init() {
                    mode = UITestConfig.environment["HERDR_X"]
                }
            }
            """), ["singleton init"])

    def test_reads_each_time_are_not_cached(self):
        self.assertEqual(self.kinds("""
            enum M {
                static var on: Bool { UITestConfig.environment["HERDR_X"] == "1" }
                static func mode() -> String? {
                    let value = UITestConfig.environment["HERDR_Y"]
                    return value
                }
            }
            struct V {
                let made = Date()
                var body: Int {
                    UITestConfig.environment["HERDR_Z"] == nil ? 0 : 1
                }
                init() {
                    let label = "{" // a brace in a string or comment opens nothing
                    _ = UITestConfig.environment["HERDR_W"] ?? label
                }
                func later() {
                    Task {
                        if let v = UITestConfig.environment["HERDR_V"] { print(v) }
                    }
                }
            }
            """), [])


if __name__ == "__main__":
    unittest.main()
