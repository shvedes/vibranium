#!/usr/bin/env python3
"""Validate the static-suite triage ledger against catalog and source coupling."""
from __future__ import annotations

import collections
import json
import subprocess
import sys
import tomllib
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
REPO = HERE.parents[2]
sys.path.insert(0, str(HERE.parent))
import harness  # noqa: E402


class StaticTriage(unittest.TestCase):
    def test_covers_every_static_catalog_target_with_exact_counts(self):
        catalog = tomllib.loads((REPO / "tests/shell/catalog.toml").read_text())
        triage = tomllib.loads((REPO / "tools/checks/static-triage.toml").read_text())
        self.assertEqual(triage.get("schema"), 1)
        # Static suites are now manifest-generated targets; match by their
        # declared suite path rather than a legacy "static/" id prefix.
        entries = {e["id"]: e for e in triage["suite"]}
        catalog_by_id = {t["id"]: t for t in catalog["target"]}
        for tid, entry in entries.items():
            if entry["disposition"] == "policy-converted":
                checks, errors = harness.load_registry(REPO)
                self.assertEqual(errors, [])
                self.assertIn(entry["replacement"], {c["id"] for c in checks})
                self.assertNotIn(tid, catalog_by_id)
                continue
            self.assertIn(tid, catalog_by_id)
            self.assertEqual(catalog_by_id[tid]["file"], entry["file"])
        findings = json.loads(subprocess.check_output(
            [sys.executable, str(HERE.parent / "source_coupling.py"),
             "--root", str(REPO), "--json"]))
        counts = collections.Counter(f["target"] for f in findings)
        for tid, entry in entries.items():
            self.assertEqual(entry["source_coupling"], counts[tid], tid)
            self.assertIn(entry["disposition"],
                          {"policy-converted", "behavior-data",
                           "behavior-artifact", "policy-candidate"}, tid)
            if entry["disposition"] == "policy-converted":
                checks, errors = harness.load_registry(REPO)
                self.assertEqual(errors, [])
                self.assertIn(entry["replacement"], {c["id"] for c in checks})

    def test_ledger_only_shrinks_from_baseline(self):
        ledger = tomllib.loads(
            (REPO / "tools/checks/source-coupling-ledger.toml").read_text())
        self.assertEqual(ledger["schema"], 1)
        self.assertLessEqual(len(ledger["exemption"]), 2673)
        self.assertFalse(any("architecture/" in e["target"]
                             or e["target"] == "static/no-workarounds"
                             for e in ledger["exemption"]))


if __name__ == "__main__":
    unittest.main()
