"""Tests for the shared adapter result protocol."""
from __future__ import annotations

import io
import json
import os
import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[2]))
from adapters import protocol  # noqa: E402


class ProtocolTest(unittest.TestCase):
    def setUp(self):
        import tempfile
        self.tmp = tempfile.TemporaryDirectory(prefix="vb-protocol-")
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        self.tsv = self.root / "r.tsv"
        self.manifest = self.root / "m.json"

    def test_escape_and_bound_one_row_per_assertion(self):
        w = protocol.ResultWriter("test", "t/unit/x", str(self.tsv))
        w.set_case("case/one")
        w.record("FAIL", "bad label\nwith tab\t", "x" * 9000 + "\n" + "y" * 100)
        lines = self.tsv.read_text(encoding="utf-8").splitlines()
        self.assertEqual(len(lines), 1)
        parts = lines[0].split("\t")
        self.assertEqual(parts[0], "FAIL")
        self.assertEqual(parts[1], "case/one")
        self.assertEqual(parts[2], "bad label\\nwith tab\\t")
        self.assertIn("more line(s) omitted", parts[3])
        self.assertNotIn("\n", parts[3])

    def test_kv_manifest_and_expected_cases(self):
        stream = io.StringIO()
        w = protocol.ResultWriter("test", "t/unit/x", str(self.tsv),
                                  manifest_path=str(self.manifest),
                                  expected_cases=["a/one", "b/two"], stream=stream)
        w.add_case("a/one")
        w.set_case("a/one")
        w.record("PASS", "ok")
        w.add_case("b/two")
        w.set_case("b/two")
        w.record("PASS", "ok2")
        code = w.finish(status="OK")
        self.assertEqual(code, 0)
        self.assertIn("PASS=2", stream.getvalue())
        self.assertIn("##DONE##", stream.getvalue())
        data = json.loads(self.manifest.read_text(encoding="utf-8"))
        self.assertEqual(data["cases"]["executed"], ["a/one", "b/two"])
        self.assertTrue(data["cases"]["ok"])

    def test_missing_expected_case_turns_ok_into_error(self):
        stream = io.StringIO()
        w = protocol.ResultWriter("test", "t/unit/x", str(self.tsv),
                                  expected_cases=["a/one", "a/two"], stream=stream)
        w.add_case("a/one")
        w.record("PASS", "ok", case="a/one")
        code = w.finish(status="OK")
        self.assertEqual(code, 2)
        self.assertIn("STATUS=ERROR", stream.getvalue())

    def test_case_id_validation_and_duplicates(self):
        with self.assertRaises(ValueError):
            protocol.validate_case_ids(["a/one", "a/one"])
        with self.assertRaises(ValueError):
            protocol.validate_case_ids(["bad id!"])
        check = protocol.check_expected_cases(["a", "a", "b"], None)
        self.assertEqual(check["duplicates"], ["a"])

    def test_parse_tsv_flags_malformed(self):
        self.tsv.write_text("PASS\ta\tlabel\t\nGARBAGE\nFAIL\tb\tbad\tdetail\n",
                            encoding="utf-8")
        rows, bad = protocol.parse_tsv(str(self.tsv))
        self.assertEqual(len(rows), 2)
        self.assertEqual(len(bad), 1)

    def test_internal_counts_sidecar(self):
        w = protocol.ResultWriter("test", "t/unit/x", str(self.tsv))
        path = w.write_internal_counts(kind="native", checks=5, failed=1,
                                       skipped=0, wrapper_rows=2,
                                       wrapper_failed_rows=1)
        self.assertEqual(path, str(self.tsv) + ".internal.json")
        data = json.loads(Path(path).read_text(encoding="utf-8"))
        self.assertEqual(data["checks"], 5)
        self.assertEqual(data["wrapper_rows"], 2)

    def test_emit_list(self):
        import io
        stream = io.StringIO()
        protocol.emit_list("node-vm", "t/unit/x", ["a/one"], stream=stream)
        self.assertEqual(json.loads(stream.getvalue())["cases"], ["a/one"])


if __name__ == "__main__":
    unittest.main()
