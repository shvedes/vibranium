#!/usr/bin/env python3
"""Tests for canonical plan validation, sharding and aggregate status."""
from __future__ import annotations

import json
import sys
import tempfile
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
REPO = HERE.parents[2]
sys.path.insert(0, str(REPO / "tests/shell"))

from runner import aggregate as agg  # noqa: E402


class AggregateCase(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix="vb-agg-")
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        self.plan = agg.make_plan([
            {"id": "x/unit/a", "file": "a", "profiles": ["headless", "all"],
             "initial_estimate_s": 5},
            {"id": "x/unit/b", "file": "b", "profiles": ["headless", "all"],
             "initial_estimate_s": 10},
            {"id": "x/unit/c", "file": "c", "profiles": ["headless", "all"],
             "initial_estimate_s": 1},
            {"id": "x/unit/d", "file": "d", "profiles": ["headless", "all"],
             "initial_estimate_s": 10},
        ])
        self.plan_path = self.root / "plan.json"
        self.plan_path.write_text(json.dumps(self.plan), encoding="utf-8")

    def results(self, records, name="results.jsonl"):
        p = self.root / name
        prov = dict(self.plan["provenance"])
        prov["plan_digest"] = self.plan["digest"]
        with p.open("w", encoding="utf-8") as fh:
            for r in records:
                merged = {**prov, **r, "type": "result"}
                fh.write(json.dumps(merged) + "\n")
        return p

    def test_plan_digest_and_shard_exact_once(self):
        plan, errors = agg.load_plan(self.plan_path)
        self.assertEqual(errors, [])
        buckets = agg.shard_targets(plan, 2)
        flat = [tid for b in buckets for tid in b]
        self.assertEqual(sorted(flat), sorted(t["id"] for t in plan["targets"]))
        self.assertEqual(len(flat), len(set(flat)))
        # deterministic
        self.assertEqual(buckets, agg.shard_targets(plan, 2))
        # append tampering breaks digest
        bad = self.root / "bad.json"
        p = dict(plan)
        p["targets"] = plan["targets"][:1]
        bad.write_text(json.dumps(p), encoding="utf-8")
        _, errs = agg.load_plan(bad)
        self.assertTrue(any("digest" in e for e in errs), errs)

    def test_empty_plan_rejected(self):
        p = agg.make_plan([])
        path = self.root / "empty.json"
        path.write_text(json.dumps(p), encoding="utf-8")
        _, errs = agg.load_plan(path)
        self.assertTrue(any("no targets" in e for e in errs), errs)

    def test_interface_version_provenance_and_headless_skip_rejected(self):
        bad = dict(self.plan)
        bad["interface_version"] = agg.CI_INTERFACE_VERSION + 1
        bad["digest"] = agg.canonical_plan_digest(bad)
        path = self.root / "bad-interface.json"
        path.write_text(json.dumps(bad), encoding="utf-8")
        _, errs = agg.load_plan(path)
        self.assertTrue(any("interface_version" in e for e in errs), errs)

        # A versionless digest-valid plan is the legacy shape emitted by a
        # pre-interface trusted base, so shard loading stays compatible while
        # the producer rolls out.
        legacy = dict(self.plan)
        legacy.pop("interface_version")
        legacy["digest"] = agg.canonical_plan_digest(legacy)
        path = self.root / "no-interface.json"
        path.write_text(json.dumps(legacy), encoding="utf-8")
        _, errs = agg.load_plan(path)
        self.assertEqual(errs, [])

        missing = dict(self.plan)
        missing["provenance"] = dict(self.plan["provenance"])
        missing["provenance"].pop("bundle_digest")
        missing["digest"] = agg.canonical_plan_digest(missing)
        path = self.root / "no-provenance.json"
        path.write_text(json.dumps(missing), encoding="utf-8")
        _, errs = agg.load_plan(path)
        self.assertTrue(any("bundle_digest" in e for e in errs), errs)

        ids = [t["id"] for t in self.plan["targets"]]
        recs = [{"id": tid, "status": "SKIP" if i == 0 else "OK"}
                for i, tid in enumerate(ids)]
        code, summary, errors = agg.aggregate(self.plan, [self.results(recs)])
        self.assertEqual(code, 2)
        self.assertTrue(any("headless target" in e for e in errors), errors)

    def test_exact_once_and_status_precedence(self):
        ids = [t["id"] for t in self.plan["targets"]]
        recs = [{"id": ids[0], "status": "OK"}, {"id": ids[1], "status": "XFAIL"},
                {"id": ids[2], "status": "OK"}, {"id": ids[3], "status": "OK"}]
        rp = self.results(recs)
        code, summary, errors = agg.aggregate(self.plan, [rp])
        self.assertEqual((code, errors), (0, []))
        self.assertEqual(summary["verdict"], "PASS")
        # FAIL/XPASS -> 1
        recs[0]["status"] = "FAIL"
        code, summary, _ = agg.aggregate(self.plan, [self.results(recs, "r2.jsonl")])
        self.assertEqual(code, 1)
        # infrastructure beats failure
        recs[1]["status"] = "TIMEOUT"
        code, summary, _ = agg.aggregate(self.plan, [self.results(recs, "r3.jsonl")])
        self.assertEqual(code, 2)

    def test_cli_aggregate_mode(self):
        ids = [t["id"] for t in self.plan["targets"]]
        rp = self.results([{"id": tid, "status": "OK"} for tid in ids])
        sys.path.insert(0, str(REPO / "tests/shell"))
        from runner import cli
        rc = cli.main(["--aggregate", "--plan", str(self.plan_path),
                       "--result-file", str(rp), "--aggregate-json"])
        self.assertEqual(rc, 0)

    def test_missing_duplicate_extra_unknown_rejected(self):
        ids = [t["id"] for t in self.plan["targets"]]
        base = [{"id": tid, "status": "OK"} for tid in ids]
        # duplicate across files
        p1 = self.results(base[:2], "a.jsonl")
        p2 = self.results(base[1:], "b.jsonl")
        code, summary, errors = agg.aggregate(self.plan, [p1, p2])
        self.assertEqual(code, 2)
        self.assertTrue(any("duplicate result record" in e for e in errors), errors)
        # missing
        p3 = self.results(base[:-1], "c.jsonl")
        code, _, errors = agg.aggregate(self.plan, [p3])
        self.assertEqual(code, 2)
        self.assertTrue(any("missing result record" in e for e in errors), errors)
        # extra
        p4 = self.results(base + [{"id": "x/unit/extra", "status": "OK"}], "d.jsonl")
        code, _, errors = agg.aggregate(self.plan, [p4])
        self.assertEqual(code, 2)
        self.assertTrue(any("unexpected target" in e for e in errors), errors)
        # unknown status
        bad = list(base)
        bad[0] = {"id": ids[0], "status": "WAT"}
        p5 = self.results(bad, "e.jsonl")
        code, _, errors = agg.aggregate(self.plan, [p5])
        self.assertEqual(code, 2)
        self.assertTrue(any("unknown status" in e for e in errors), errors)


if __name__ == "__main__":
    unittest.main()
