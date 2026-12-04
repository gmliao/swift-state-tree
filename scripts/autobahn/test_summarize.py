#!/usr/bin/env python3
"""Self-test of the Autobahn gate: `summarize.py --check-expected` against fixture indexes.

Run: python3 -m unittest discover -s scripts/autobahn -p 'test_*.py'
The workflow runs it before the suite.
"""
import json
import os
import subprocess
import sys
import tempfile
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
SUMMARIZE = os.path.join(HERE, "summarize.py")
REAL_EXPECTED = os.path.join(HERE, "expected-failures.txt")
GATE_EXIT = 10

# summarize.py validates the index: one agent and exactly this many cases.
AGENT = "SwiftStateTreeNIO"
CASE_COUNT = 247
CASE_IDS = [f"1.1.{n}" for n in range(1, CASE_COUNT + 1)]


class GateTests(unittest.TestCase):
    def setUp(self):
        self._dir = tempfile.TemporaryDirectory()
        self.addCleanup(self._dir.cleanup)
        self.dir = self._dir.name

    def index(self, overrides=None):
        """An index of OK cases, with `overrides` ({id: (behavior, behaviorClose)}) applied."""
        cases = {cid: {"behavior": "OK", "behaviorClose": "OK", "reportfile": f"{cid}.json"}
                 for cid in CASE_IDS}
        for cid, (behavior, close) in (overrides or {}).items():
            cases[cid]["behavior"] = behavior
            cases[cid]["behaviorClose"] = close
        path = os.path.join(self.dir, "index.json")
        with open(path, "w", encoding="utf-8") as f:
            json.dump({AGENT: cases}, f)
        return path

    def expected(self, text):
        path = os.path.join(self.dir, "expected-failures.txt")
        with open(path, "w", encoding="utf-8") as f:
            f.write(text)
        return path

    def check(self, index, expected):
        return subprocess.run(
            [sys.executable, SUMMARIZE, index, "--check-expected", expected],
            capture_output=True, text=True, encoding="utf-8")

    def test_unlisted_failed_case_fails_the_gate(self):
        result = self.check(self.index({"1.1.5": ("FAILED", "OK")}), self.expected(""))
        self.assertEqual(result.returncode, GATE_EXIT, result.stderr)
        self.assertIn("1.1.5", result.stderr)

    def test_unlisted_failed_close_verdict_fails_the_gate(self):
        # `UNCLEAN` in behaviorClose counts as FAILED.
        result = self.check(self.index({"1.1.6": ("OK", "UNCLEAN")}), self.expected(""))
        self.assertEqual(result.returncode, GATE_EXIT, result.stderr)
        self.assertIn("1.1.6", result.stderr)

    def test_listed_failed_case_passes_the_gate(self):
        result = self.check(self.index({"1.1.5": ("FAILED", "OK")}),
                            self.expected("1.1.5 text-as-binary\n"))
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_one_unlisted_among_listed_fails_and_names_only_it(self):
        index = self.index({"1.1.5": ("FAILED", "OK"), "1.1.7": ("FAILED", "OK")})
        result = self.check(index, self.expected("1.1.5 other\n"))
        self.assertEqual(result.returncode, GATE_EXIT, result.stderr)
        self.assertIn("1.1.7", result.stderr)
        self.assertNotIn("1.1.5", result.stderr)

    def test_no_failed_case_passes_the_gate(self):
        result = self.check(self.index(), self.expected(""))
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_listed_case_that_passes_is_a_warning_not_a_failure(self):
        result = self.check(self.index(), self.expected("1.1.5 other\n"))
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("warning", result.stderr)
        self.assertIn("1.1.5", result.stderr)

    def test_non_strict_and_informational_never_fail_the_gate(self):
        index = self.index({"1.1.5": ("NON-STRICT", "OK"), "1.1.6": ("INFORMATIONAL", "OK"),
                            "1.1.7": ("OK", "WRONG CODE"), "1.1.8": ("UNIMPLEMENTED", "OK")})
        result = self.check(index, self.expected(""))
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_comments_blank_lines_and_causes_in_the_list_are_ignored(self):
        text = "# a comment\n\n1.1.5 guess:close-code\n   \n# 1.1.9 other\n"
        result = self.check(self.index({"1.1.5": ("FAILED", "OK"), "1.1.9": ("FAILED", "OK")}),
                            self.expected(text))
        self.assertEqual(result.returncode, GATE_EXIT, result.stderr)
        self.assertIn("1.1.9", result.stderr)
        self.assertNotIn("1.1.5", result.stderr)

    def test_comments_and_blank_lines_are_not_cases(self):
        # A comment is not a listed id: no warning that something "listed" isn't FAILED.
        result = self.check(self.index({"1.1.5": ("FAILED", "OK")}),
                            self.expected("# a comment\n\n1.1.5 other\n   \n"))
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stderr, "")

    def test_a_partial_index_is_not_a_pass(self):
        path = self.index()
        with open(path, encoding="utf-8") as f:
            data = json.load(f)
        del data[AGENT][CASE_IDS[0]]
        with open(path, "w", encoding="utf-8") as f:
            json.dump(data, f)
        result = self.check(path, self.expected(""))
        self.assertNotEqual(result.returncode, 0)
        self.assertNotEqual(result.returncode, GATE_EXIT, "validation fails with its own code")

    def test_the_committed_list_is_well_formed(self):
        # An all-OK run against the repository's own file: it parses, and nothing is unlisted.
        result = self.check(self.index(), REAL_EXPECTED)
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_a_missing_list_file_is_an_error(self):
        result = self.check(self.index(), os.path.join(self.dir, "missing.txt"))
        self.assertNotEqual(result.returncode, 0)
        self.assertNotEqual(result.returncode, GATE_EXIT)

    # #1021: `timing` lines list cases that pass on most runs; they stay in the list.
    def test_a_timing_case_that_passes_is_a_note_not_a_drop_warning(self):
        result = self.check(self.index(), self.expected("1.1.5 timing\n"))
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertNotIn("warning", result.stderr)
        self.assertNotIn("drop", result.stderr)
        self.assertIn("note", result.stderr)
        self.assertIn("1.1.5", result.stderr)
        self.assertIn("timing", result.stderr)

    def test_a_timing_case_that_fails_is_accepted_silently(self):
        result = self.check(self.index({"1.1.5": ("FAILED", "OK")}), self.expected("1.1.5 timing\n"))
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stderr, "")

    def test_the_drop_warning_names_only_the_non_timing_lines(self):
        result = self.check(self.index(), self.expected("1.1.5 timing\n1.1.6 other\n"))
        self.assertEqual(result.returncode, 0, result.stderr)
        warning = [line for line in result.stderr.splitlines() if "warning" in line]
        self.assertEqual(len(warning), 1, result.stderr)
        self.assertIn("1.1.6", warning[0])
        self.assertNotIn("1.1.5", warning[0])

    def regenerate(self, index, *extra):
        return subprocess.run(
            [sys.executable, SUMMARIZE, index, "--expected-failures", *extra],
            capture_output=True, text=True, encoding="utf-8")

    def test_regeneration_keeps_a_timing_line_whose_case_passed(self):
        current = self.expected("# header\n1.1.5 timing\n1.1.6 other\n")
        result = self.regenerate(self.index({"1.1.7": ("FAILED", "OK")}), "--current", current)
        self.assertEqual(result.returncode, 0, result.stderr)
        # The timing line stays; 1.1.6, a fixed non-timing case, is dropped.
        self.assertEqual(result.stdout, "1.1.5 timing\n1.1.7 other\n")

    def test_regeneration_keeps_the_timing_cause_of_a_timing_case_that_failed(self):
        current = self.expected("1.1.5 timing\n")
        result = self.regenerate(self.index({"1.1.5": ("FAILED", "OK")}), "--current", current)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout, "1.1.5 timing\n")

    def test_regeneration_reads_the_committed_list_by_default(self):
        result = self.regenerate(self.index())
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("6.4.3 timing", result.stdout.splitlines())

    def test_regeneration_with_a_missing_current_file_is_an_error(self):
        result = self.regenerate(self.index(), "--current", os.path.join(self.dir, "missing.txt"))
        self.assertEqual(result.returncode, 2, result.stderr)

    # #1054 round 1 (review 6181714726).
    def test_output_regenerates_the_list_in_place_keeping_timing_lines_and_header(self):
        # `> expected-failures.txt` would truncate the list before it is read; --output reads it
        # first and replaces it whole.
        path = self.expected("# header\n# more\n\n1.1.5 timing\n1.1.6 other\n")
        result = self.regenerate(self.index({"1.1.7": ("FAILED", "OK")}),
                                 "--current", path, "--output", path)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout, "")
        with open(path, encoding="utf-8") as f:
            self.assertEqual(f.read(), "# header\n# more\n\n1.1.5 timing\n1.1.7 other\n")
        self.assertEqual(sorted(os.listdir(self.dir)), ["expected-failures.txt", "index.json"],
                         "no temporary file is left behind")

    def test_an_empty_current_list_is_an_error_not_an_empty_list(self):
        # What `summarize.py ... --expected-failures > expected-failures.txt` leaves to read.
        result = self.regenerate(self.index(), "--current", self.expected(""))
        self.assertEqual(result.returncode, 2, result.stderr)
        self.assertIn("--output", result.stderr)
        self.assertEqual(result.stdout, "")

    def test_current_and_output_go_with_expected_failures_only(self):
        for option in ("--current", "--output"):
            result = subprocess.run(
                [sys.executable, SUMMARIZE, self.index(), "--check-expected", self.expected(""),
                 option, os.path.join(self.dir, "x.txt")],
                capture_output=True, text=True, encoding="utf-8")
            self.assertEqual(result.returncode, 2, f"{option}: {result.stderr}")

    def test_a_case_listed_twice_is_a_warning(self):
        result = self.check(self.index({"1.1.5": ("FAILED", "OK")}),
                            self.expected("1.1.5 timing\n1.1.5 other\n"))
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("1.1.5 twice", result.stderr)

    def test_a_timing_line_whose_case_isnt_in_the_run_gets_its_own_note(self):
        result = self.check(self.index(), self.expected("1.1.5 timing\n9.9.9 timing\n"))
        self.assertEqual(result.returncode, 0, result.stderr)
        absent = [line for line in result.stderr.splitlines() if "isn't in this run" in line]
        self.assertEqual(len(absent), 1, result.stderr)
        self.assertIn("9.9.9", absent[0])
        self.assertNotIn("1.1.5", absent[0])


if __name__ == "__main__":
    unittest.main()
