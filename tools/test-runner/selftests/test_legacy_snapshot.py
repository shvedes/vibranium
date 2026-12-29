#!/usr/bin/env python3
"""Tests for legacy assertion identity snapshot."""
from __future__ import annotations

import json
import sys
import tempfile
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent))

import legacy_snapshot as ls  # noqa: E402


class SnapshotCase(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix="vb-snapshot-")
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        (self.root / "logs").mkdir()
        self.rec = {
            "type": "result", "id": "static/one",
            "log": "logs/static__one.log",
        }
        (self.root / "results.jsonl").write_text(json.dumps(self.rec) + "\n")
        tsv = self.root / "logs/static__one.log.results.tsv"
        tsv.write_text(
            "PASS\tsection a\tlabel x\t\n"
            "FAIL\tsection a\tlabel x\tdetail\n"
            "PASS\tsection b\tlabel x\t\n"
            "PASS\tsection a\tlabel y\t\n"
        )

    def test_identity_occurrence_and_cardinality(self):
        entries = ls.snapshot(self.root)
        self.assertEqual(len(entries), 1)
        self.assertEqual(entries[0]["id"], "static/one")
        asserts = entries[0]["assertions"]
        self.assertEqual(len(asserts), 4)
        self.assertEqual(asserts[0],
                         {"section": "section a", "label": "label x",
                          "occurrence": 1, "cardinality": 2})
        self.assertEqual(asserts[1],
                         {"section": "section a", "label": "label x",
                          "occurrence": 2, "cardinality": 2})
        self.assertEqual(asserts[2]["section"], "section b")
        self.assertEqual(asserts[2]["occurrence"], 1)
        self.assertEqual(asserts[2]["cardinality"], 1)

    def test_deterministic_and_check(self):
        out = self.root / "snapshot.toml"
        self.assertEqual(ls.main(["--results-dir", str(self.root),
                                  "--out", str(out)]), 0)
        text = out.read_text()
        self.assertEqual(text, ls.to_toml(ls.snapshot(self.root)))
        self.assertEqual(ls.main(["--results-dir", str(self.root),
                                  "--check", str(out)]), 0)
        out.write_text(text + "# drift\n")
        self.assertEqual(ls.main(["--results-dir", str(self.root),
                                  "--check", str(out)]), 1)

    def test_unreferenced_tsv_fallback(self):
        (self.root / "logs/static__orphan.log.results.tsv").write_text(
            "PASS\ts\tl\t\n"
        )
        entries = ls.snapshot(self.root)
        self.assertIn("static/orphan", [e["id"] for e in entries])


if __name__ == "__main__":
    unittest.main()
