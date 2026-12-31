#!/usr/bin/env python3
"""Selftests for CI plan freeze, test-history, legacy plan and shard summary."""
from __future__ import annotations

import importlib.util
import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
CI = HERE.parent
REPO = CI.parent


def load(name: str, path: Path):
    spec = importlib.util.spec_from_file_location(name, str(path))
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


plan_freeze = load("ci_plan_freeze", CI / "plan_freeze.py")
history = load("ci_test_history", CI / "test_history.py")
summary = load("ci_summary", CI / "summary.py")
select_artifacts = load("ci_select_artifacts", CI / "select_artifacts.py")
sys.path.insert(0, str(REPO / "tests/shell"))
from runner import aggregate as agg  # noqa: E402


class PlanFreezeCase(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix="vb-freeze-")
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        self.static = agg.make_plan([
            {"id": "x/unit/a", "file": "a", "profiles": ["headless", "all"],
             "initial_estimate_s": 5},
            {"id": "x/unit/b", "file": "b", "profiles": ["headless", "all"],
             "initial_estimate_s": 7},
        ], schema=1, interface_version=plan_freeze.CI_INTERFACE_VERSION)
        self.static_path = self.root / "static.json"
        self.static_path.write_text(json.dumps(self.static), encoding="utf-8")
        self.provenance = {
            "gate_kind": "merge_group",
            "base_sha": "a" * 40,
            "head_sha": "b" * 40,
            "merge_group_sha": "c" * 40,
            "source_sha": "b" * 40,
            "image_digest": "sha256:" + "1" * 64,
            "bundle_digest": "2" * 64,
            "packages_digest": "3" * 64,
            "manifest_digest": "4" * 64,
            "dependency_digest": "5" * 64,
        }

    def prov_args(self, **overrides):
        prov = dict(self.provenance, **overrides)
        out = []
        for key, value in prov.items():
            out += ["--provenance", f"{key}={value}"]
        return out

    def test_freeze_rejects_empty_profiles(self):
        static = json.loads(json.dumps(self.static))
        static["targets"][0]["profiles"] = []
        bad_path = self.root / "empty-profiles.json"
        bad_path.write_text(json.dumps(static), encoding="utf-8")
        out = self.root / "frozen.json"
        self.assertEqual(plan_freeze.main(
            ["--static-plan", str(bad_path), "--out", str(out),
             *self.prov_args()]), 2)
        self.assertFalse(out.exists())

    def test_freeze_matches_aggregate_digest(self):
        out = self.root / "frozen.json"
        rc = plan_freeze.main(["--static-plan", str(self.static_path), "--out", str(out),
                               *self.prov_args()])
        self.assertEqual(rc, 0)
        frozen, errs = agg.load_plan(out)
        self.assertEqual(errs, [])
        self.assertEqual(frozen["provenance"]["gate_kind"], "merge_group")
        self.assertEqual(len(frozen["targets"]), 2)

    def test_provenance_missing_or_invalid_rejected(self):
        out = self.root / "frozen.json"
        missing = self.prov_args()
        for i in range(0, len(missing), 2):
            if missing[i + 1].startswith("packages_digest="):
                del missing[i:i + 2]
                break
        self.assertEqual(plan_freeze.main(["--static-plan", str(self.static_path),
                                           "--out", str(out), *missing]), 2)
        self.assertFalse(out.exists())
        self.assertEqual(plan_freeze.main([
            "--static-plan", str(self.static_path), "--out", str(out),
            *self.prov_args(bundle_digest="not-hex")]), 2)
        self.assertFalse(out.exists())
        self.assertEqual(plan_freeze.main([
            "--static-plan", str(self.static_path), "--out", str(out),
            *self.prov_args(gate_kind="unknown")]), 2)

    def test_case_manifest_cannot_alter_target_set(self):
        cases = self.root / "cases.json"
        cases.write_text(json.dumps({"schema": 1, "interface_version": 1, "cases": {
            "x/unit/a": ["case-1", "case-2"],
            "x/unit/evil": ["case-x"],
        }}), encoding="utf-8")
        out = self.root / "frozen.json"
        rc = plan_freeze.main(["--static-plan", str(self.static_path),
                               "--case-manifest", str(cases), "--out", str(out),
                               *self.prov_args()])
        self.assertEqual(rc, 2)
        self.assertFalse(out.exists())

    def test_case_manifest_attaches_declared_cases(self):
        cases = self.root / "cases.json"
        cases.write_text(json.dumps({"schema": 1, "interface_version": 1,
                                    "cases": {"x/unit/a": ["c2", "c1"]}}),
                         encoding="utf-8")
        out = self.root / "frozen.json"
        rc = plan_freeze.main(["--static-plan", str(self.static_path),
                               "--case-manifest", str(cases), "--out", str(out),
                               *self.prov_args()])
        self.assertEqual(rc, 0)
        frozen, _ = agg.load_plan(out)
        by_id = {t["id"]: t for t in frozen["targets"]}
        self.assertEqual(by_id["x/unit/a"]["cases"], ["c1", "c2"])
        self.assertEqual(by_id["x/unit/b"]["cases"], [])

    def test_empty_static_plan_rejected(self):
        p = self.root / "empty.json"
        p.write_text(json.dumps(agg.make_plan(
            [], schema=1, interface_version=plan_freeze.CI_INTERFACE_VERSION)),
            encoding="utf-8")
        out = self.root / "frozen.json"
        self.assertEqual(plan_freeze.main(["--static-plan", str(p), "--out", str(out),
                                           *self.prov_args()]), 2)

    def test_interface_version_missing_or_mismatched_rejected(self):
        bad = self.root / "bad.json"
        plan = dict(self.static)
        plan.pop("interface_version")
        plan["digest"] = agg.canonical_plan_digest(plan)
        bad.write_text(json.dumps(plan), encoding="utf-8")
        out = self.root / "frozen.json"
        self.assertEqual(plan_freeze.main(["--static-plan", str(bad), "--out", str(out),
                                           *self.prov_args()]), 2)
        self.assertFalse(out.exists())

        plan["interface_version"] = plan_freeze.CI_INTERFACE_VERSION + 1
        plan["digest"] = agg.canonical_plan_digest(plan)
        bad.write_text(json.dumps(plan), encoding="utf-8")
        self.assertEqual(plan_freeze.main(["--static-plan", str(bad), "--out", str(out),
                                           *self.prov_args()]), 2)

        cases = self.root / "cases-bad.json"
        cases.write_text(json.dumps({"schema": 1, "cases": {}}), encoding="utf-8")
        self.assertEqual(plan_freeze.main([
            "--static-plan", str(self.static_path), "--case-manifest", str(cases),
            "--out", str(out), *self.prov_args()]), 2)


class HistoryCase(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix="vb-history-")
        self.addCleanup(self.tmp.cleanup)
        self.dir = Path(self.tmp.name) / "history"
        self.res = Path(self.tmp.name) / "results.jsonl"
        rows = [
            {"type": "result", "id": "x/unit/a", "status": "OK", "duration_ms": 10},
            {"type": "result", "id": "x/unit/a", "status": "OK", "duration_ms": 30},
            {"type": "result", "id": "x/unit/b", "status": "FAIL", "duration_ms": 50},
        ]
        self.res.write_text("".join(json.dumps(r) + "\n" for r in rows), encoding="utf-8")

    def base_args(self):
        return ["--history-dir", str(self.dir), "--results", str(self.res),
                "--image-digest", "sha256:abc", "--source-sha", "deadbeef",
                "--run-id", "run-1", "--gate-result", "success"]

    def test_pr_update_rejected(self):
        rc = history.main(["update", *self.base_args(), "--gate-kind", "pr",
                           "--github-ref", "refs/heads/master"])
        self.assertEqual(rc, 2)
        rc = history.main(["update", *self.base_args(), "--gate-kind", "master",
                           "--github-ref", "refs/heads/master"])
        self.assertEqual(rc, 2)

    def test_non_master_ref_write_rejected(self):
        args = self.base_args() + ["--trusted", "--gate-kind", "master"]
        self.assertEqual(history.main(["update", *args,
                                       "--github-ref", "refs/pull/123/merge"]), 2)
        self.assertEqual(history.main(["update", *args,
                                       "--github-ref", "refs/heads/feature"]), 2)
        self.assertEqual(history.main(["update", *args]), 2)

    def test_master_update_aggregates_and_recovers(self):
        args = self.base_args() + ["--trusted", "--gate-kind", "master",
                                   "--github-ref", "refs/heads/master",
                                   "--today", "2026-12-28"]
        self.assertEqual(history.main(["update", *args]), 0)
        self.assertEqual(history.main(["check", "--history-dir", str(self.dir),
                                       "--today", "2026-12-28"]), 0)
        aggs = history.read_jsonl(self.dir / "aggregates.jsonl")
        by_target = {a["target"]: a for a in aggs}
        self.assertEqual(by_target["x/unit/a"]["p50_ms"], 20.0)
        self.assertEqual(by_target["x/unit/a"]["passes"], 2)
        self.assertEqual(by_target["x/unit/b"]["fails"], 1)
        rec = json.loads((self.dir / "recovery.json").read_text(encoding="utf-8"))
        self.assertEqual(rec["schema"], 1)
        self.assertEqual(history.main(["read", "--history-dir", str(self.dir),
                                       "--target", "x/unit/a"]), 0)

    def test_failed_gate_run_records_and_breaks_recovery(self):
        res = Path(self.tmp.name) / "q.jsonl"
        res.write_text(json.dumps({"type": "result", "id": "x/unit/q",
                                   "status": "OK", "duration_ms": 5}) + "\n",
                       encoding="utf-8")
        base = ["--history-dir", str(self.dir), "--results", str(res),
                "--image-digest", "sha256:abc", "--source-sha", "deadbeef",
                "--trusted", "--gate-kind", "master",
                "--github-ref", "refs/heads/master"]
        self.assertEqual(history.main([
            "update", *base, "--run-id", "run-ok",
            "--gate-result", "success", "--today", "2026-12-27"]), 0)
        self.assertEqual(history.main([
            "update", *base, "--run-id", "run-fail",
            "--gate-result", "failure", "--today", "2026-12-28"]), 0)
        raw = history.read_jsonl(self.dir / "raw.jsonl")
        self.assertEqual({r["gate_result"] for r in raw}, {"success", "failure"})
        rec = json.loads((self.dir / "recovery.json").read_text(encoding="utf-8"))
        key = history.recovery_key("x/unit/q", "linux-x86_64")
        self.assertEqual(rec["keys"][key]["consecutive_passes"], 0)
        self.assertFalse(rec["keys"][key]["recovery_eligible"])

    def test_n5_quarantine_recovery_streak(self):
        rows = []
        for i in range(1, 6):
            rows.append({"schema": 1, "day": f"2026-12-{20 + i:02d}",
                         "target": "x/unit/q", "platform": "linux-x86_64",
                         "image": "sha256:abc", "key": "q", "status": "OK",
                         "duration_ms": 10, "gate_kind": "master",
                         "source_sha": "0", "run_id": f"r{i}", "shard": ""})
        rec = history.update_recovery(rows, {}, full_gate=True)
        self.assertEqual(rec[history.recovery_key("x/unit/q", "linux-x86_64")]["consecutive_passes"], 5)
        self.assertTrue(rec[history.recovery_key("x/unit/q", "linux-x86_64")]["recovery_eligible"])
        # A failing run or PR run breaks the streak.
        rows[4]["status"] = "FAIL"
        rec2 = history.update_recovery(rows, {}, full_gate=True)
        self.assertEqual(rec2[history.recovery_key("x/unit/q", "linux-x86_64")]["consecutive_passes"], 0)
        self.assertFalse(rec2[history.recovery_key("x/unit/q", "linux-x86_64")]["recovery_eligible"])

    def test_failed_full_gate_breaks_recovery_streak(self):
        rows = []
        for i in range(1, 6):
            rows.append({"schema": 1, "day": f"2026-12-{20 + i:02d}",
                         "target": "x/unit/q", "platform": "linux-x86_64",
                         "image": "sha256:abc", "key": "q", "status": "OK",
                         "duration_ms": 10, "gate_kind": "master",
                         "source_sha": "0", "run_id": f"r{i}", "shard": "",
                         "gate_result": "failure" if i == 5 else "success"})
        rec = history.update_recovery(rows, {}, full_gate=True)
        self.assertEqual(rec[history.recovery_key("x/unit/q", "linux-x86_64")]["consecutive_passes"], 0)
        self.assertFalse(rec[history.recovery_key("x/unit/q", "linux-x86_64")]["recovery_eligible"])

    def test_quarantine_statuses_and_recovery(self):
        rows = []
        for i in range(1, 6):
            rows.append({"schema": 1, "day": f"2026-12-{20 + i:02d}",
                         "target": "x/unit/q", "platform": "linux-x86_64",
                         "image": "sha256:abc", "key": "q",
                         "status": "QUARANTINED_PASS", "duration_ms": 10,
                         "gate_kind": "master", "source_sha": "0",
                         "run_id": f"r{i}", "shard": ""})
        rec = history.update_recovery(rows, {}, full_gate=True)
        self.assertEqual(rec[history.recovery_key("x/unit/q", "linux-x86_64")]["consecutive_passes"], 5)
        self.assertTrue(rec[history.recovery_key("x/unit/q", "linux-x86_64")]["recovery_eligible"])
        rows[4]["status"] = "QUARANTINED_FAIL"
        rec2 = history.update_recovery(rows, {}, full_gate=True)
        self.assertEqual(rec2[history.recovery_key("x/unit/q", "linux-x86_64")]["consecutive_passes"], 0)
        tmp = Path(self.tmp.name) / "q-results.jsonl"
        tmp.write_text(json.dumps({"type": "result", "id": "x/unit/q",
                                   "status": "QUARANTINED_FAIL",
                                   "duration_ms": 1}) + "\n", encoding="utf-8")
        rows2 = history.parse_results(tmp, platform="linux-x86_64",
                                      image_digest="sha256:abc", gate_kind="master",
                                      source_sha="0", run_id="rq", day=history.utc_day("2026-12-28"))
        self.assertEqual(rows2[0]["status"], "QUARANTINED_FAIL")

    def test_recovery_preserves_absent_keys_and_image_churn(self):
        rows = []
        for i in range(1, 6):
            rows.append({"schema": 1, "day": f"2026-12-{20 + i:02d}",
                         "target": "x/unit/q", "platform": "linux-x86_64",
                         "image": "sha256:abc", "key": "q", "status": "OK",
                         "duration_ms": 10, "gate_kind": "master",
                         "source_sha": "0", "run_id": f"r{i}", "shard": ""})
        key = history.recovery_key("x/unit/q", "linux-x86_64")
        rec = history.update_recovery(rows, {}, full_gate=True)
        self.assertEqual(rec[key]["consecutive_passes"], 5)
        self.assertEqual(rec[key]["last_run_id"], "r5")
        # A new image digest on the same target/platform keeps the streak.
        rows.append({"schema": 1, "day": "2026-12-28",
                     "target": "x/unit/q", "platform": "linux-x86_64",
                     "image": "sha256:new", "key": "q", "status": "OK",
                     "duration_ms": 10, "gate_kind": "master",
                     "source_sha": "0", "run_id": "r6", "shard": ""})
        rec2 = history.update_recovery(rows, rec, full_gate=True)
        self.assertEqual(rec2[key]["consecutive_passes"], 6)
        self.assertEqual(rec2[key]["last_run_id"], "r6")
        # Keys absent from the current raw records are preserved.
        other = [{"schema": 1, "day": "2026-12-28",
                  "target": "x/unit/other", "platform": "linux-x86_64",
                  "image": "sha256:new", "key": "o", "status": "OK",
                  "duration_ms": 10, "gate_kind": "master",
                  "source_sha": "0", "run_id": "r7", "shard": ""}]
        rec3 = history.update_recovery(other, rec2, full_gate=True)
        self.assertIn(key, rec3)
        self.assertEqual(rec3[key]["consecutive_passes"], 6)
        self.assertEqual(rec3[key]["last_run_id"], "r6")
        self.assertEqual(rec3[history.recovery_key("x/unit/other", "linux-x86_64")]["consecutive_passes"], 1)

    def test_repair_drops_corrupt_records_and_resets_recovery(self):
        self.dir.mkdir(parents=True)
        (self.dir / "raw.jsonl").write_text(
            json.dumps({"schema": 1, "day": "2026-12-01", "target": "x/unit/a",
                        "platform": "linux-x86_64", "key": "k", "status": "OK"})
            + '\n{"schema": 1, "day": "2026-12-01"}\nnot-json\n', encoding="utf-8")
        (self.dir / "aggregates.jsonl").write_text(
            json.dumps({"schema": 1, "target": "x/unit/a",
                        "platform": "linux-x86_64", "image": "sha256:abc",
                        "key": "k", "window_end": "2026-12-01"})
            + '\n{"schema": 1, "target": "x"}\n{"schema": 99}\n', encoding="utf-8")
        (self.dir / "recovery.json").write_text("{broken", encoding="utf-8")
        # Repair rewrites history, so it is gated like update.
        self.assertEqual(history.main(["repair", "--history-dir", str(self.dir)]), 2)
        self.assertEqual(history.main(
            ["repair", "--history-dir", str(self.dir), "--trusted"]), 0)
        self.assertEqual(len(history.read_jsonl(self.dir / "raw.jsonl")), 1)
        self.assertEqual(len(history.read_jsonl(self.dir / "aggregates.jsonl")), 1)
        rec = json.loads((self.dir / "recovery.json").read_text(encoding="utf-8"))
        self.assertEqual(rec, {"schema": 1, "keys": {}})

    def test_trim_oldest_rows_fits_bound(self):
        rows = [{"schema": 1, "day": "2026-12-01", "target": f"x/unit/t{i}",
                 "platform": "linux-x86_64", "key": "k", "status": "OK"}
                for i in range(10)]
        kept, dropped = history._trim_oldest_rows(rows, max_bytes=400)
        self.assertEqual(dropped, len(rows) - len(kept))
        self.assertTrue(kept)
        # Newest rows survive; oldest are dropped first.
        self.assertEqual(kept[-1]["target"], "x/unit/t9")
        size = sum(len((json.dumps(r, sort_keys=True) + "\n").encode("utf-8"))
                   for r in kept)
        self.assertLessEqual(size, 400)

    def test_repair_trims_oversize_history(self):
        from unittest import mock
        self.dir.mkdir(parents=True)
        lines = [json.dumps({"schema": 1, "day": "2026-12-01",
                             "target": f"x/unit/t{i}", "platform": "linux-x86_64",
                             "key": "k", "status": "OK"}) for i in range(20)]
        (self.dir / "raw.jsonl").write_text("\n".join(lines) + "\n", encoding="utf-8")
        (self.dir / "aggregates.jsonl").write_text("", encoding="utf-8")
        with mock.patch.object(history, "MAX_RESULTS_BYTES", 400):
            rc = history.main(["repair", "--history-dir", str(self.dir), "--trusted"])
        self.assertEqual(rc, 0)
        kept = history.read_jsonl(self.dir / "raw.jsonl")
        self.assertTrue(kept)
        self.assertEqual(kept[-1]["target"], "x/unit/t19")
        self.assertLessEqual((self.dir / "raw.jsonl").stat().st_size, 400)

    def test_update_self_heals_bad_recovery_json(self):
        args = self.base_args() + ["--trusted", "--gate-kind", "master",
                                    "--github-ref", "refs/heads/master",
                                    "--today", "2026-12-28"]
        self.dir.mkdir(parents=True)
        (self.dir / "recovery.json").write_text("{broken", encoding="utf-8")
        self.assertEqual(history.main(["update", *args]), 0)
        (self.dir / "recovery.json").write_text("[]", encoding="utf-8")
        self.assertEqual(history.main(["update", *args]), 0)
        rec = json.loads((self.dir / "recovery.json").read_text(encoding="utf-8"))
        self.assertEqual(rec["schema"], 1)

    def test_recovery_run_order_is_numeric(self):
        def row(run, status):
            return {"schema": 1, "day": "2026-12-28", "target": "x/unit/q",
                    "platform": "linux-x86_64", "image": "sha256:abc",
                    "key": "q", "status": status, "duration_ms": 10,
                    "gate_kind": "master", "source_sha": "0",
                    "run_id": f"{run}-1", "shard": ""}
        key = history.recovery_key("x/unit/q", "linux-x86_64")
        # Chronologically last run (10) fails: streak is 0, not 5.
        rows = [row(n, "OK") for n in range(2, 7)] + [row(10, "FAIL")]
        rec = history.update_recovery(rows, {}, full_gate=True)
        self.assertEqual(rec[key]["consecutive_passes"], 0)
        self.assertEqual(rec[key]["last_run_id"], "10-1")
        # A run-9 failure followed by five passes (10-14) is eligible.
        rows = [row(9, "FAIL")] + [row(n, "OK") for n in range(10, 15)]
        rec = history.update_recovery(rows, {}, full_gate=True)
        self.assertEqual(rec[key]["consecutive_passes"], 5)
        self.assertTrue(rec[key]["recovery_eligible"])

    def test_recovery_prunes_legacy_image_scoped_keys(self):
        rows = [{"schema": 1, "day": "2026-12-28", "target": "x/unit/q",
                 "platform": "linux-x86_64", "image": "sha256:abc", "key": "q",
                 "status": "OK", "duration_ms": 10, "gate_kind": "master",
                 "source_sha": "0", "run_id": "99-1", "shard": ""}]
        legacy = {"deadbeefcafebabe": {
            "target": "x/unit/q", "platform": "linux-x86_64",
            "image": "sha256:abc", "consecutive_passes": 99,
            "required_passes": 5, "recovery_eligible": True,
            "last_run_id": "1-1"}}
        rec = history.update_recovery(rows, legacy, full_gate=True)
        self.assertNotIn("deadbeefcafebabe", rec)
        key = history.recovery_key("x/unit/q", "linux-x86_64")
        self.assertEqual(rec[key]["consecutive_passes"], 1)

    def test_update_tolerates_corrupt_existing_history(self):
        self.dir.mkdir(parents=True)
        (self.dir / "raw.jsonl").write_text("not-json\n", encoding="utf-8")
        (self.dir / "aggregates.jsonl").write_text("{broken\n", encoding="utf-8")
        args = self.base_args() + ["--trusted", "--gate-kind", "master",
                                    "--github-ref", "refs/heads/master",
                                    "--today", "2026-12-28"]
        self.assertEqual(history.main(["update", *args]), 0)
        self.assertEqual(history.main(["check", "--history-dir", str(self.dir),
                                        "--today", "2026-12-28"]), 0)

    def test_multiple_shard_results_are_all_recorded(self):
        shard2 = Path(self.tmp.name) / "results-2.jsonl"
        shard2.write_text(
            json.dumps({"type": "result", "id": "x/unit/c", "status": "OK",
                        "duration_ms": 7}) + "\n", encoding="utf-8")
        rc = history.main([
            "update", "--history-dir", str(self.dir),
            "--results", str(self.res), "--results", str(shard2),
            "--image-digest", "sha256:abc", "--source-sha", "deadbeef",
            "--run-id", "run-2", "--gate-result", "success",
            "--trusted", "--gate-kind", "master",
            "--github-ref", "refs/heads/master",
            "--today", "2026-12-28",
        ])
        self.assertEqual(rc, 0)
        raw = history.read_jsonl(self.dir / "raw.jsonl")
        self.assertEqual({r["target"] for r in raw},
                         {"x/unit/a", "x/unit/b", "x/unit/c"})
        self.assertEqual(len([r for r in raw if r["run_id"] == "run-2"]), 4)

    def test_retention_prunes_expired_raw_records(self):
        args = self.base_args() + ["--trusted", "--gate-kind", "nightly",
                                   "--github-ref", "refs/heads/master",
                                   "--today", "2026-12-28"]
        self.assertEqual(history.main(["update", *args]), 0)
        # Add a 91-day-old raw record and re-run pruning.
        raw = self.dir / "raw.jsonl"
        old = {"schema": 1, "day": "2025-12-01", "target": "x/old", "platform": "linux-x86_64",
               "image": "sha256:abc", "key": "old", "status": "OK", "duration_ms": 1,
               "gate_kind": "nightly", "source_sha": "0", "run_id": "old", "shard": ""}
        lines = [json.dumps(old) + "\n"] + raw.read_text(encoding="utf-8").splitlines(True)
        raw.write_text("".join(lines), encoding="utf-8")
        self.assertEqual(history.main(["update", *args]), 0)
        self.assertNotIn("2025-12-01", raw.read_text(encoding="utf-8"))


class SelectArtifactsCase(unittest.TestCase):
    def test_highest_attempt_per_shard_and_provider(self):
        with tempfile.TemporaryDirectory(prefix="vb-select-") as tmp:
            raw = Path(tmp) / "raw"
            out = Path(tmp) / "out"
            entries = [
                ("shard-results-1-1", "old-1"),
                ("shard-results-1-2", "new-1"),
                ("shard-results-2-1", "only-2"),
                ("provider-results-package-1", "pkg-1"),
                ("provider-results-session-1", "sess-1"),
                ("frozen-plan", "plan"),
                ("unrelated", "ignored"),
            ]
            for name, marker in entries:
                d = raw / name
                d.mkdir(parents=True)
                (d / "marker.txt").write_text(marker, encoding="utf-8")
            rc = select_artifacts.main(["--raw", str(raw), "--out", str(out)])
            self.assertEqual(rc, 0)
            self.assertEqual((out / "shard-results-1" / "marker.txt").read_text(),
                             "new-1")
            self.assertEqual((out / "shard-results-2" / "marker.txt").read_text(),
                             "only-2")
            self.assertEqual((out / "provider-results-package" / "marker.txt").read_text(),
                             "pkg-1")
            self.assertEqual((out / "provider-results-session" / "marker.txt").read_text(),
                             "sess-1")
            self.assertEqual((out / "frozen-plan" / "marker.txt").read_text(), "plan")
            self.assertFalse((out / "shard-results-1-2").exists())
            self.assertFalse((out / "unrelated").exists())

    def test_missing_raw_fails(self):
        with tempfile.TemporaryDirectory(prefix="vb-select-") as tmp:
            rc = select_artifacts.main(["--raw", str(Path(tmp) / "missing"),
                                        "--out", str(Path(tmp) / "out")])
            self.assertEqual(rc, 2)


class ShardSummaryCase(unittest.TestCase):
    def test_renders_runner_verdict_without_second_authority(self):
        with tempfile.TemporaryDirectory() as td:
            agg_json = Path(td) / "aggregate.json"
            agg_json.write_text(json.dumps({
                "verdict": "PASS", "plan_digest": "abc123",
                "shards": 4, "gate_kind": "merge_group",
                "targets_expected": 10, "targets_recorded": 10,
            }), encoding="utf-8")
            out = Path(td) / "summary.md"
            rc = summary.main(["--aggregate-json", str(agg_json),
                               "--shard", "2/4", "--out", str(out)])
            self.assertEqual(rc, 0)
            body = out.read_text(encoding="utf-8")
            self.assertIn("**Runner aggregate verdict: PASS**", body)
            self.assertIn("shard 2/4", body)
            self.assertIn("abc123", body)
            agg_json.write_text(json.dumps({
                "verdict": "PASS", "plan_digest": "abc123",
                "shards": 4, "gate_kind": "merge_group",
                "targets_expected": 1, "targets_recorded": 1,
                "quarantined": [{"id": "x/unit/q", "status": "QUARANTINED_FAIL",
                                 "reason": "quarantined target: FAIL: boom"}],
            }), encoding="utf-8")
            rc = summary.main(["--aggregate-json", str(agg_json), "--out", str(out)])
            self.assertEqual(rc, 0)
            body = out.read_text(encoding="utf-8")
            self.assertIn("### Quarantined targets (non-blocking)", body)
            self.assertIn("x/unit/q", body)


if __name__ == "__main__":
    unittest.main()
