#!/usr/bin/env python3
"""ci/summary.py regressions: hostile or corrupt results files fail
closed (never a fabricated pass), legitimate ones aggregate exactly."""
import importlib.util
import json
import os
import sys
import tempfile
import unittest

REPO = os.path.normpath(os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                     "..", "..", ".."))
spec = importlib.util.spec_from_file_location(
    "ci_summary", os.path.join(REPO, "ci", "summary.py"))
summary = importlib.util.module_from_spec(spec)
spec.loader.exec_module(summary)


def rec(**kw):
    return json.dumps(kw)


RUN = rec(type="run", run_id="r1", profile="headless", schema=1)
OK = rec(type="result", id="a/b", status="OK", passed=3, failed=0,
         skipped=0, total_checks=3, total_failed=0, total_skipped=0)
FAIL = rec(type="result", id="a/b", status="FAIL", reason="boom",
           passed=0, failed=1, skipped=0, total_checks=1,
           total_failed=1, total_skipped=0)
SUM_OK = rec(type="summary", exit_code=0, elapsed_s=5)
SUM_FAIL = rec(type="summary", exit_code=1, elapsed_s=5)


class SummaryCase(unittest.TestCase):
    def run_summary(self, lines):
        with tempfile.TemporaryDirectory() as td:
            results = os.path.join(td, "results.jsonl")
            out = os.path.join(td, "summary.md")
            with open(results, "w") as fh:
                for line in lines:
                    fh.write(line + "\n")
            rc = summary.main(["--results", results, "--out", out])
            with open(out) as fh:
                return rc, fh.read()

    def test_clean_pass_and_fail(self):
        rc, body = self.run_summary([RUN, OK, SUM_OK])
        self.assertEqual(rc, 0)
        self.assertIn("**Result: pass** (runner exit 0)", body)
        self.assertIn("OK: 1 (1 records)", body)
        rc, body = self.run_summary([RUN, FAIL, SUM_FAIL])
        self.assertEqual(rc, 0)
        self.assertIn("**Result: fail** (runner exit 1)", body)
        self.assertIn("| a/b | FAIL | boom |", body)

    def test_missing_file_is_incomplete_never_pass(self):
        with tempfile.TemporaryDirectory() as td:
            out = os.path.join(td, "s.md")
            rc = summary.main(["--results", os.path.join(td, "nope.jsonl"),
                               "--out", out])
            self.assertEqual(rc, 1)
            self.assertNotIn("**Result: pass**", open(out).read())

    def test_no_summary_record_is_incomplete(self):
        rc, body = self.run_summary([RUN, OK])
        self.assertEqual(rc, 1)
        self.assertIn("no summary record", body)

    def test_truncated_last_line_is_incomplete(self):
        # A crash mid-write leaves a partial final record.
        rc, body = self.run_summary([RUN, OK, SUM_OK[:20]])
        self.assertEqual(rc, 1)
        self.assertNotIn("**Result: pass**", body)

    def test_duplicate_summary_records_fail_closed(self):
        for lines in ([RUN, OK, SUM_FAIL, SUM_OK],
                      [RUN, OK, SUM_OK, SUM_FAIL]):
            rc, body = self.run_summary(lines)
            self.assertEqual(rc, 1)
            self.assertIn("multiple summary records", body)
            self.assertNotIn("**Result: pass**", body)

    def test_duplicate_run_record_fails_closed(self):
        rc, body = self.run_summary([RUN, RUN, OK, SUM_OK])
        self.assertEqual(rc, 1)
        self.assertIn("multiple run records", body)

    def test_duplicate_result_id_fails_closed(self):
        rc, body = self.run_summary([RUN, OK, OK, SUM_OK])
        self.assertEqual(rc, 1)
        self.assertIn("duplicate result record", body)

    def test_xfail_is_known_and_visible(self):
        xf = rec(type="result", id="a/x", status="XFAIL",
                 reason="only precisely-authorized expected failures",
                 passed=0, failed=1, skipped=0, total_checks=1,
                 total_failed=1, total_skipped=0)
        rc, body = self.run_summary([RUN, OK, xf, SUM_OK])
        self.assertEqual(rc, 0)
        self.assertIn("XFAIL: 1", body)
        self.assertIn("### Expected failures (XFAIL)", body)
        self.assertIn("| a/x | only precisely-authorized expected failures |", body)
        self.assertNotIn("### Failed or blocked targets", body)

    def test_quarantined_statuses_are_known_and_visible(self):
        qf = rec(type="result", id="a/qf", status="QUARANTINED_FAIL",
                 reason="quarantined target: FAIL: boom", passed=0, failed=1,
                 skipped=0, total_checks=1, total_failed=1, total_skipped=0)
        qp = rec(type="result", id="a/qp", status="QUARANTINED_PASS",
                 reason="quarantined target: passed", passed=1, failed=0,
                 skipped=0, total_checks=1, total_failed=0, total_skipped=0)
        rc, body = self.run_summary([RUN, OK, qf, qp, SUM_OK])
        self.assertEqual(rc, 0)
        self.assertIn("QUARANTINED\\_FAIL: 1", body)
        self.assertIn("QUARANTINED\\_PASS: 1", body)
        self.assertIn("### Quarantined targets (non-blocking)", body)
        self.assertIn("| a/qf | QUARANTINED\\_FAIL | quarantined target: FAIL: boom |", body)
        self.assertNotIn("### Failed or blocked targets", body)

    def test_unknown_status_fails_closed(self):
        wat = rec(type="result", id="a/c", status="WAT", passed=0,
                  failed=0, skipped=0, total_checks=0, total_failed=0,
                  total_skipped=0)
        rc, body = self.run_summary([RUN, OK, wat, SUM_OK])
        self.assertEqual(rc, 1)
        self.assertIn("unknown status", body)

    def test_bool_exit_code_is_malformed(self):
        bad = rec(type="summary", exit_code=True)
        rc, body = self.run_summary([RUN, OK, bad])
        self.assertEqual(rc, 1)
        self.assertIn("summary record has no valid exit", body)

    def test_oversized_line_is_bounded(self):
        big = rec(type="result", id="a/b", status="FAIL",
                  reason="x" * (summary.MAX_LINE_BYTES + 1024),
                  passed=0, failed=1, skipped=0, total_checks=1,
                  total_failed=1, total_skipped=0)
        rc, body = self.run_summary([RUN, big, SUM_OK])
        self.assertEqual(rc, 1)
        self.assertIn("exceeds the intake bound", body)

    def test_result_strings_are_escaped(self):
        evil = rec(type="result", id="a/<script>|x", status="FAIL",
                   reason="<img onerror=alert(1)> | `code` [x](y) "
                          "\x1b[31mRED ::warning::sneaky",
                   passed=0, failed=1, skipped=0, total_checks=1,
                   total_failed=1, total_skipped=0)
        rc, body = self.run_summary([RUN, evil, SUM_FAIL])
        self.assertEqual(rc, 0)
        self.assertNotIn("<script>", body)
        self.assertNotIn("<img", body)
        self.assertIn("&lt;script&gt;", body)
        for line in body.splitlines():
            self.assertFalse(line.lstrip().startswith("::"), line)

    def test_profile_exclusion_and_artifact_failure(self):
        skip = rec(type="result", id="a/skip", status="SKIP",
                   reason="Excluded by execution profile: compositor",
                   passed=0, failed=0, skipped=0, total_checks=0,
                   total_failed=0, total_skipped=0)
        artf = rec(type="artifact", id="thing", artifact_status="failed",
                   status="failed", error="cc boom", compile_ms=10,
                   resolve_ms=12)
        rc, body = self.run_summary([RUN, OK, skip, artf, SUM_FAIL])
        self.assertEqual(rc, 0)
        self.assertIn("Profile exclusions (SKIP records): 1", body)
        self.assertIn("| artifact: thing | failed | cc boom |", body)


def main():
    suite = unittest.defaultTestLoader.loadTestsFromTestCase(SummaryCase)
    result = unittest.TextTestRunner(verbosity=2).run(suite)
    out = os.environ.get("SHELL_TEST_RESULTS", "")
    # Fail closed on a zero-case run: success with no cases
    # executed demonstrates nothing.
    ok = result.wasSuccessful() and result.testsRun > 0
    if out:
        status = "PASS" if ok else "FAIL"
        try:
            sys.path.insert(0, os.path.join(REPO, "tests/shell"))
            from runner.collector import write_internal_counts
            write_internal_counts(
                out, kind="selftest", checks=result.testsRun,
                failed=len(result.failures) + len(result.errors),
                skipped=len(result.skipped), wrapper_rows=1,
                wrapper_failed_rows=0 if ok else 1)
        except OSError:
            pass
        with open(out, "a") as fh:
            fh.write(f"{status}\tsummary\tci summary regressions\t{result.testsRun} cases\n")
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
