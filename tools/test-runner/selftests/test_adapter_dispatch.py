#!/usr/bin/env python3
"""Pilot tests for frozen-plan adapter dispatch and case-set equality."""
from __future__ import annotations

import json
import sys
import tempfile
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
REPO = HERE.parents[2]
sys.path.insert(0, str(REPO / "tests/shell"))

from runner import adapter_exec  # noqa: E402
from runner import aggregate as agg  # noqa: E402
from runner import catalog as catalog_mod  # noqa: E402
from runner import scheduler as scheduler_mod  # noqa: E402

PILOT_ID = "shell-composition/contract/migration-kinds"
PILOT_CASES = [
    "bash-parses-1798900000.sh",
    "checker-allows-systemd-enablement-.wants-links",
    "checker-flags-a-fresh-applications-install",
    "checker-flags-a-fresh-dbus-1/services-install",
    "checker-flags-a-fresh-systemd/user-unit-install",
    "migration-filenames-are-Unix-timestamps-only",
    "no-migration-writes-generation-activation-files",
    "the-migrations-directory-exists",
]


class AdapterDispatchTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix="vb-adapter-dispatch-")
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        self.catalog, errors = catalog_mod.load_catalog(
            str(REPO / "tests/shell/catalog.toml"), str(REPO))
        self.assertEqual(errors, [])

    def test_target_argv_uses_declared_adapter_and_frozen_cases(self):
        target = self.catalog.targets[PILOT_ID]
        task = scheduler_mod.Task("target", PILOT_ID, target=target)
        task.private_root = str(self.root)
        plan_meta = {PILOT_ID: {"adapter": "bash-contract", "cases": PILOT_CASES}}
        sched = scheduler_mod.Scheduler(
            self.catalog, [PILOT_ID], profile="headless",
            results_dir=str(self.root / "results"), cache_mode="off",
            prepare_only=True, plan_meta=plan_meta)
        argv = adapter_exec.target_argv(
            sched, target, task, str(self.root / "results.tsv"))
        self.assertIn("tools/test-runner/adapters/bash_contract.py", argv[1])
        self.assertEqual(argv[argv.index("--target-id") + 1], PILOT_ID)
        self.assertEqual(argv[argv.index("--result-tsv") + 1],
                         str(self.root / "results.tsv"))
        self.assertEqual(argv[argv.index("--result-manifest") + 1],
                         task.adapter_manifest)
        cases = []
        for idx, flag in enumerate(argv):
            if flag == "--expected-cases":
                cases.append(argv[idx + 1])
        self.assertEqual(sorted(cases), PILOT_CASES)

        # A target without plan-level adapter/cases stays on legacy dispatch.
        legacy_task = scheduler_mod.Task("target", PILOT_ID, target=target)
        legacy_task.private_root = str(self.root)
        legacy_sched = scheduler_mod.Scheduler(
            self.catalog, [PILOT_ID], profile="headless",
            results_dir=str(self.root / "results"), cache_mode="off",
            prepare_only=True)
        legacy = adapter_exec.target_argv(
            legacy_sched, target, legacy_task, str(self.root / "legacy.tsv"))
        self.assertNotIn("bash_contract.py", legacy[1])
        self.assertEqual(legacy[0], "bash")

        # Plan/catalog adapter disagreement fails closed.
        bad_meta = {PILOT_ID: {"adapter": "node-vm", "cases": PILOT_CASES}}
        sched.plan_meta = bad_meta
        with self.assertRaises(ValueError):
            adapter_exec.target_argv(sched, target, task, str(self.root / "x.tsv"))

    def test_verify_binds_manifest_case_set_and_counts(self):
        task = scheduler_mod.Task("target", PILOT_ID)
        task.adapter_manifest = str(self.root / "manifest.json")
        task.adapter_id = "bash-contract"
        task.adapter_cases = PILOT_CASES
        log_path = str(self.root / "target.log")
        info = {"passed": 8, "failed": 0, "skipped": 0, "notes": 0,
                "assertions": 8, "reason": ""}
        manifest = {
            "schema": 1, "adapter": "bash-contract", "target_id": PILOT_ID,
            "status": "OK", "reason": "",
            "cases": {"expected": sorted(PILOT_CASES),
                      "executed": list(reversed(PILOT_CASES)),
                      "missing": [], "unexpected": [], "duplicates": [],
                      "ok": True},
            "counts": {"PASS": 8, "FAIL": 0, "SKIP": 0, "NOTE": 0,
                       "BLOCKED": 0},
        }
        Path(task.adapter_manifest).write_text(json.dumps(manifest),
                                               encoding="utf-8")
        status, out = adapter_exec.verify(task, "OK", info, log_path)
        self.assertEqual(status, "OK")
        self.assertTrue((Path(log_path + ".adapter.json")).is_file())

        # A case-set mismatch turns an otherwise passing TSV into ERROR.
        manifest["cases"]["expected"] = sorted(PILOT_CASES) + ["extra/case"]
        manifest["cases"]["ok"] = False
        manifest["cases"]["missing"] = ["extra/case"]
        manifest["status"] = "ERROR"
        manifest["reason"] = "case set mismatch"
        Path(task.adapter_manifest).write_text(json.dumps(manifest),
                                               encoding="utf-8")
        status, out = adapter_exec.verify(task, "OK", info, log_path)
        self.assertEqual(status, "ERROR")
        self.assertIn("case set", out["reason"])

        # A blocked suite reports only the cases reached before the block.
        blocked_manifest = {
            "schema": 1, "adapter": "bash-contract", "target_id": PILOT_ID,
            "status": "BLOCK", "reason": "missing fixture support",
            "cases": {"expected": sorted(PILOT_CASES),
                      "executed": ["bash-parses-1798900000.sh"],
                      "missing": sorted(PILOT_CASES)[1:], "unexpected": [],
                      "duplicates": [], "ok": False},
            "counts": {"PASS": 1, "FAIL": 0, "SKIP": 0, "NOTE": 0,
                       "BLOCKED": 1},
        }
        Path(task.adapter_manifest).write_text(json.dumps(blocked_manifest),
                                               encoding="utf-8")
        blocked_info = {"passed": 1, "failed": 0, "skipped": 0, "notes": 0,
                        "assertions": 1, "reason": "missing fixture support"}
        status, out = adapter_exec.verify(task, "BLOCK", blocked_info, log_path)
        self.assertEqual(status, "BLOCK")
        self.assertEqual(out["reason"], "missing fixture support")

        # BLOCKED rows without a BLOCK manifest status remain an error.
        bad_block = dict(blocked_manifest)
        bad_block["status"] = "OK"
        bad_block["cases"] = {"expected": sorted(PILOT_CASES),
                              "executed": sorted(PILOT_CASES),
                              "missing": [], "unexpected": [],
                              "duplicates": [], "ok": True}
        bad_block["counts"] = {"PASS": 1, "FAIL": 0, "SKIP": 0, "NOTE": 0,
                               "BLOCKED": 1}
        Path(task.adapter_manifest).write_text(json.dumps(bad_block),
                                               encoding="utf-8")
        status, out = adapter_exec.verify(task, "OK", blocked_info, log_path)
        self.assertEqual(status, "ERROR")
        self.assertIn("BLOCKED rows", out["reason"])

        # A missing manifest is a malformed result, never a pass.
        Path(task.adapter_manifest).unlink()
        status, _out = adapter_exec.verify(task, "OK", info, log_path)
        self.assertEqual(status, "MALFORMED")

    def test_pilot_frozen_plan_runner_and_aggregate(self):
        """End-to-end pilot: plan -> adapter -> TSV/cases -> aggregate verdict."""
        plan = agg.make_plan([
            {**self.catalog.targets[PILOT_ID].provenance(),
             "id": PILOT_ID,
             "profiles": ["headless", "all"],
             "adapter": "bash-contract",
             "cases": PILOT_CASES,
             "initial_estimate_s": 5},
        ])
        plan_path = self.root / "frozen-plan.json"
        plan_path.write_text(json.dumps(plan), encoding="utf-8")
        results_dir = self.root / "results"
        prov = {**plan["provenance"], "plan_digest": plan["digest"]}
        sched = scheduler_mod.Scheduler(
            self.catalog, [PILOT_ID], profile="headless",
            results_dir=str(results_dir), cache_mode="off",
            provenance=prov,
            plan_meta={PILOT_ID: plan["targets"][0]})
        self.assertEqual(sched.run(), 0)
        jsonl = results_dir / "results.jsonl"
        lines = [json.loads(ln) for ln in jsonl.read_text().splitlines() if ln]
        records = [r for r in lines if r.get("type") == "result"]
        self.assertEqual(len(records), 1)
        self.assertEqual(records[0]["status"], "OK")
        self.assertEqual(records[0]["assertions"], 8)
        self.assertEqual(records[0]["adapter"], "bash-contract")
        self.assertEqual(records[0]["plan_digest"], plan["digest"])
        adapter_manifest = list((results_dir / "logs").glob("*.adapter.json"))
        self.assertEqual(len(adapter_manifest), 1)
        cases = json.loads(adapter_manifest[0].read_text())["cases"]
        self.assertTrue(cases["ok"])
        self.assertEqual(cases["expected"], PILOT_CASES)
        self.assertEqual(sorted(cases["executed"]), PILOT_CASES)

        # Feed the same plan + runner result set to the canonical aggregate.
        # The CLI normally supplies merge_group_sha="" alongside the plan's
        # provenance; apply that binding to the emitted result record.
        jsonl.write_text(
            json.dumps({"profile": "headless", "run_id": "pilot", "schema": 1,
                        "started": "2026-01-01T00:00:00Z", "type": "run"}) + "\n"
            + json.dumps({**records[0], "merge_group_sha": ""}) + "\n",
            encoding="utf-8")
        code, summary, errs = agg.aggregate(plan, [jsonl])
        self.assertEqual(errs, [])
        self.assertEqual(code, 0)
        self.assertEqual(summary["verdict"], "PASS")
        self.assertEqual(summary["status_counts"], {"OK": 1})


if __name__ == "__main__":
    unittest.main()
