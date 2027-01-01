#!/usr/bin/env python3
"""Tests for hardened expected-failure registry and exact-one collector semantics."""
from __future__ import annotations

import datetime
import os
import sys
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace

REPO = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(REPO / "tests/shell"))
from runner import catalog as catalog_mod  # noqa: E402
from runner import collector as collector_mod  # noqa: E402


CATALOG = SimpleNamespace(targets={"qml/ui": object()})


def _write(body: str) -> str:
    fd, path = tempfile.mkstemp(prefix="vb-xfail-test-", suffix=".toml")
    with os.fdopen(fd, "w", encoding="utf-8") as fh:
        fh.write(body)
    return path


TODAY = datetime.date.today()
CREATED = (TODAY - datetime.timedelta(days=1)).isoformat()
EXPIRES = (TODAY + datetime.timedelta(days=30)).isoformat()
GOOD = f'''[[xfail]]
target = "qml/ui"
assertion = "a"
signature = "expect: 1"
reason = "r"
owner = "@maintainer"
issue = "https://example.invalid/issue/1"
created = {CREATED}
expires = {EXPIRES}
environment = "image:abc/platform:linux"
'''


class RegistryCase(unittest.TestCase):
    def test_good_entry_passes(self):
        path = _write(GOOD)
        self.addCleanup(os.unlink, path)
        entries, errs = catalog_mod.load_expected_failures(path, CATALOG)
        self.assertEqual(errs, [])
        self.assertEqual(len(entries), 1)
        self.assertEqual(entries[0]["issue"], "https://example.invalid/issue/1")

    def test_missing_issue_required(self):
        path = _write(GOOD.replace('issue = "https://example.invalid/issue/1"\n', ""))
        self.addCleanup(os.unlink, path)
        _, errs = catalog_mod.load_expected_failures(path, CATALOG)
        self.assertTrue(any("missing 'issue'" in e for e in errs), errs)

    def test_bad_issue_url(self):
        path = _write(GOOD.replace("https://example.invalid/issue/1", "not-a-url"))
        self.addCleanup(os.unlink, path)
        _, errs = catalog_mod.load_expected_failures(path, CATALOG)
        self.assertTrue(any("issue must be an http" in e for e in errs), errs)

    def test_duplicate_entry_rejected(self):
        path = _write(GOOD + GOOD)
        self.addCleanup(os.unlink, path)
        _, errs = catalog_mod.load_expected_failures(path, CATALOG)
        self.assertTrue(any("duplicate entry" in e for e in errs), errs)

    def test_unknown_field_rejected(self):
        path = _write(GOOD + 'extra = 1\n')
        self.addCleanup(os.unlink, path)
        # appended after [[xfail]] belongs to the entry table
        _, errs = catalog_mod.load_expected_failures(path, CATALOG)
        self.assertTrue(any("unknown field 'extra'" in e for e in errs), errs)

    def test_expiry_bound(self):
        too_far = (TODAY + datetime.timedelta(days=200)).isoformat()
        path = _write(GOOD.replace(f"expires = {EXPIRES}", f"expires = {too_far}"))
        self.addCleanup(os.unlink, path)
        _, errs = catalog_mod.load_expected_failures(path, CATALOG)
        self.assertTrue(any("90-day maximum" in e for e in errs), errs)

    def test_unknown_top_level_field(self):
        path = _write("bogus = 1\n" + GOOD)
        self.addCleanup(os.unlink, path)
        _, errs = catalog_mod.load_expected_failures(path, CATALOG)
        self.assertTrue(any("unknown top-level" in e for e in errs), errs)


class CollectorCase(unittest.TestCase):
    XF = [{"target": "qml/ui", "assertion": "a",
           "signature": "expect: 1", "reason": "r", "owner": "o",
           "expires": "2999-01-01"}]
    OK_REC = {"worker_rc": 0, "cleanup_ok": True}

    def tsv(self, rows):
        fd, path = tempfile.mkstemp(prefix="vb-xfail-tsv-")
        with os.fdopen(fd, "w") as fh:
            for row in rows:
                fh.write("\t".join(row) + "\n")
        self.addCleanup(os.unlink, path)
        return path

    def test_exact_one_matching_row(self):
        p = self.tsv([("FAIL", "s", "a", "expect: 1"),
                      ("FAIL", "s", "a", "expect: 1")])
        status, info = collector_mod.classify(
            supervisor_record=self.OK_REC, tsv_path=p,
            xfails=self.XF, target_id="qml/ui")
        self.assertEqual(status, "FAIL")
        self.assertIn("matches multiple failure rows", info["reason"])

    def test_stale_assertion_absent(self):
        p = self.tsv([("PASS", "s", "other", "")])
        status, info = collector_mod.classify(
            supervisor_record=self.OK_REC, tsv_path=p,
            xfails=self.XF, target_id="qml/ui")
        self.assertEqual(status, "ERROR")
        self.assertIn("stale expected failure", info["reason"])

    def test_matching_failure_still_xfail(self):
        p = self.tsv([("FAIL", "s", "a", "expect: 1")])
        status, _ = collector_mod.classify(
            supervisor_record=self.OK_REC, tsv_path=p,
            xfails=self.XF, target_id="qml/ui")
        self.assertEqual(status, "XFAIL")


if __name__ == "__main__":
    unittest.main()
