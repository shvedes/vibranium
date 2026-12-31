"""Acceptance 2: shard/aggregate flow and affected selection rules."""
from __future__ import annotations

import json
import subprocess
import sys
import unittest
from pathlib import Path

ACCEPTANCE = Path(__file__).resolve().parents[1]
REPO = ACCEPTANCE.parents[1]
sys.path.insert(0, str(ACCEPTANCE))
sys.path.insert(0, str(REPO / "tools/test-runner"))
sys.path.insert(0, str(REPO / "tests/shell"))

import affected as aff  # noqa: E402
import manifest as mf  # noqa: E402
from runner import aggregate as agg  # noqa: E402
from lib.fixtures import SyntheticRepo  # noqa: E402
from lib.helpers import Scratch, run_cli, run_runner_cli, write_result  # noqa: E402

ALL_IDS = ["alpha/component/surface", "alpha/unit/main", "beta/unit/core"]


def frozen_plan(repo: SyntheticRepo) -> dict:
    """Build the canonical frozen plan digest from the synthetic manifest."""
    _, _, plan, errors = mf.validate_repo(repo.root)
    assert not errors, errors
    # The manifest generator and runner aggregate must compute the same digest.
    assert plan["digest"] == agg.canonical_plan_digest(plan)
    plan = dict(plan)
    plan["provenance"] = dict(agg.DEFAULT_PROVENANCE)
    plan["digest"] = agg.canonical_plan_digest(plan)
    return plan


def write_plan(path: Path, plan: dict) -> Path:
    path.write_text(json.dumps(plan, indent=2, sort_keys=True), encoding="utf-8")
    return path


class ShardAggregateCase(unittest.TestCase):
    def setUp(self):
        self.repo = SyntheticRepo()
        self.addCleanup(self.repo.close)
        self.plan = frozen_plan(self.repo)
        self.tmp = Scratch(prefix="vb-acceptance-agg-")
        self.addCleanup(self.tmp.close)
        self.plan_path = write_plan(self.tmp.root / "plan.json", self.plan)

    def aggregate_cli(self, *result_files: Path) -> tuple[int, dict | None, str, str]:
        args = ["--aggregate", "--plan", self.plan_path, "--aggregate-json"]
        for f in result_files:
            args += ["--result-file", f]
        p = run_runner_cli(*args)
        try:
            summary = json.loads(p.stdout)
        except ValueError:
            summary = None
        return p.returncode, summary, p.stdout, p.stderr

    def make_shards(self, statuses: dict[str, str]) -> list[Path]:
        """Write one JSONL result file per shard from a deterministic split."""
        buckets = agg.shard_targets(self.plan, 2)
        prov = {**self.plan["provenance"], "plan_digest": self.plan["digest"]}
        files = []
        for i, bucket in enumerate(buckets, 1):
            path = self.tmp.root / f"shard-{i}.jsonl"
            path.unlink(missing_ok=True)
            for tid in bucket:
                write_result(path, tid, statuses.get(tid, "OK"),
                             shard=f"{i}/2", **prov)
            files.append(path)
        return files

    def test_shard_assignment_is_exact_once_and_deterministic(self):
        first = agg.shard_targets(self.plan, 3)
        second = agg.shard_targets(self.plan, 3)
        self.assertEqual(first, second)
        flat = [tid for bucket in first for tid in bucket]
        self.assertEqual(sorted(flat), sorted(t["id"] for t in self.plan["targets"]))
        self.assertEqual(len(flat), len(set(flat)))
        with self.assertRaises(ValueError):
            agg.shard_targets(self.plan, 0)

    def test_all_ok_passes_and_covers_plan(self):
        files = self.make_shards({})
        code, summary, out, err = self.aggregate_cli(*files)
        self.assertEqual(code, 0, (out, err))
        self.assertEqual(summary["verdict"], "PASS")
        self.assertEqual(summary["targets_expected"], 4)
        self.assertEqual(summary["targets_recorded"], 4)
        self.assertEqual(summary["status_counts"], {"OK": 4})

    def test_failure_statuses_and_infra_precedence(self):
        # A single assertion FAIL exits 1.
        files = self.make_shards({"alpha/unit/main": "FAIL"})
        code, summary, out, err = self.aggregate_cli(*files)
        self.assertEqual(code, 1, (out, err))
        self.assertEqual(summary["verdict"], "FAIL")
        self.assertEqual(summary["status_counts"], {"OK": 3, "FAIL": 1})

        # XPASS is a failure status.
        files = self.make_shards({"beta/unit/core": "XPASS"})
        code, summary, _, _ = self.aggregate_cli(*files)
        self.assertEqual(code, 1)
        self.assertEqual(summary["verdict"], "FAIL")

        # XFAIL is non-fatal; a headless target skipped by the gate is an
        # infrastructure failure (coverage gap), not a passing result.
        files = self.make_shards({"beta/unit/core": "XFAIL"})
        code, summary, _, _ = self.aggregate_cli(*files)
        self.assertEqual(code, 0)
        self.assertEqual(summary["status_counts"], {"OK": 3, "XFAIL": 1})
        files = self.make_shards({"beta/unit/core": "SKIP"})
        code, summary, _, _ = self.aggregate_cli(*files)
        self.assertEqual(code, 2)
        self.assertTrue(any("headless target" in e for e in summary["errors"]), summary)

        # Every infrastructure status exits 2, and infra beats FAIL.
        for st in ("BLOCK", "TIMEOUT", "ERROR", "EMPTY", "MALFORMED", "CRASH"):
            files = self.make_shards({"alpha/component/surface": "FAIL",
                                      "beta/unit/core": st})
            code, summary, out, err = self.aggregate_cli(*files)
            self.assertEqual(code, 2, (st, out, err))
            self.assertEqual(summary["verdict"], "INFRA", st)

    def test_missing_duplicate_unexpected_unknown_and_bad_plan(self):
        files = self.make_shards({})
        # Missing target
        truncated = self.tmp.root / "missing.jsonl"
        lines = files[0].read_text(encoding="utf-8").splitlines()
        truncated.write_text("\n".join(lines[:-1]) + "\n", encoding="utf-8")
        others = [f for f in files if f != files[0]]
        code, summary, out, err = self.aggregate_cli(truncated, *others)
        self.assertEqual(code, 2)
        self.assertEqual(summary["verdict"], "INCOMPLETE")
        self.assertTrue(any("missing result record" in e for e in summary["errors"]))

        # Duplicate target across shards
        dup = self.tmp.root / "dup.jsonl"
        dup.write_text(lines[-1] + "\n", encoding="utf-8")
        code, summary, _, _ = self.aggregate_cli(*files, dup)
        self.assertEqual(code, 2)
        self.assertTrue(any("duplicate result record" in e for e in summary["errors"]))

        # Unexpected target not in frozen plan
        extra = self.tmp.root / "extra.jsonl"
        write_result(extra, "ghost/unit/not-in-plan", "OK")
        code, summary, _, _ = self.aggregate_cli(*files, extra)
        self.assertEqual(code, 2)
        self.assertTrue(any("unexpected target" in e for e in summary["errors"]))

        # Unknown status
        clean = self.make_shards({})
        bad = clean[1]
        bad.unlink()
        write_result(bad, "beta/unit/core", "NOT_A_STATUS")
        code, summary, _, _ = self.aggregate_cli(clean[0], bad)
        self.assertEqual(code, 2)
        self.assertTrue(any("unknown status" in e for e in summary["errors"]))

        # Tampered plan digest
        tampered = dict(self.plan)
        tampered["digest"] = "0" * 64
        write_plan(self.tmp.root / "tampered.json", tampered)
        p = run_runner_cli("--aggregate", "--plan", self.tmp.root / "tampered.json",
                           "--result-file", files[0])
        self.assertEqual(p.returncode, 2)
        self.assertIn("plan digest", p.stderr)

        # Empty plan
        empty = agg.make_plan([])
        write_plan(self.tmp.root / "empty.json", empty)
        p = run_runner_cli("--aggregate", "--plan", self.tmp.root / "empty.json",
                           "--result-file", files[0])
        self.assertEqual(p.returncode, 2)
        self.assertIn("no targets", p.stderr)


class AffectedSelectionCase(unittest.TestCase):
    def setUp(self):
        self.repo = SyntheticRepo()
        self.addCleanup(self.repo.close)
        self.tmp = Scratch(prefix="vb-acceptance-aff-")
        self.addCleanup(self.tmp.close)
        self.mods, _, self.plan, errors = mf.validate_repo(self.repo.root)
        self.assertEqual(errors, [])
        # Also exercise the representative QML/node-vm adapters not present in
        # the minimal scaffold without mutating the repo.
        self.plan = dict(self.plan)
        self.plan["targets"] = list(self.plan["targets"]) + [
            {"id": "alpha/unit/js-sample", "module": "alpha", "level": "unit",
             "plane": "behavior", "adapter": "node-vm", "profiles": ["headless", "all"]},
            {"id": "alpha/component/qml-sample", "module": "alpha", "level": "component",
             "plane": "behavior", "adapter": "qmltestrunner", "profiles": ["headless", "all"]},
        ]
        self.extended = self.plan

    def select(self, paths, *, base_plan=None, base_modules=None):
        return aff.affected_targets(self.extended, self.mods, paths,
                                    base_plan=base_plan, base_modules=base_modules)

    def test_docs_only_and_empty(self):
        ids, info = self.select(["docs/guide.md", "specs/test-architecture/proposal-v5.md"])
        self.assertEqual(ids, [])
        self.assertIn("NO_TESTS_AFFECTED", info["reason"])
        ids, info = self.select([])
        self.assertEqual(ids, [])
        self.assertEqual(info["reason"], "no changed files")

    def test_module_reverse_uses_closure_and_policy(self):
        # beta is used by alpha; changing beta must select alpha too.
        ids, info = self.select(["src/lib/beta/src/beta.h"])
        self.assertEqual(ids, sorted(t["id"] for t in self.extended["targets"]))
        self.assertTrue(info["affected_modules"] == ["alpha", "beta"])
        self.assertFalse(info["all_required"])
        # Changing alpha alone does not select beta's target.
        ids, _ = self.select(["src/apps/alpha/src/main.cpp"])
        self.assertIn("alpha/unit/main", ids)
        self.assertIn("alpha/policy/inventory", ids)  # conservative policy selection
        self.assertNotIn("beta/unit/core", ids)

    def test_coarse_language_buckets(self):
        ids, _ = self.select(["src/apps/alpha/qml/Alpha.qml"])
        self.assertIn("alpha/component/qml-sample", ids)
        ids, _ = self.select(["src/apps/alpha/assets/util.js"])
        self.assertIn("alpha/unit/js-sample", ids)
        ids, _ = self.select(["src/apps/alpha/src/shared.h"])
        native = {t["id"] for t in self.extended["targets"]
                  if t.get("adapter") in ("native-unit", "native-contract", "native-integration")}
        self.assertTrue(native <= set(ids), (native, ids))

    def test_global_unknown_and_base_conservatism(self):
        for path in (".github/workflows/test.yml", "tools/test-runner/manifest.py",
                     "Makefile", "unmapped/dir/file.xyz"):
            ids, info = self.select([path])
            self.assertEqual(ids, sorted(t["id"] for t in self.extended["targets"]), path)
            self.assertTrue(info["all_required"], path)
        # base_plan metadata drives exact base classification when present.
        ids, info = self.select(["docs/guide.md"], base_plan=self.extended)
        self.assertFalse(info["all_required"])
        self.assertEqual(ids, [])
        # A base_plan without module metadata remains conservatively full.
        bare = dict(self.extended)
        bare.pop("module_targets", None)
        ids, info = self.select(["docs/guide.md"], base_plan=bare)
        self.assertTrue(info["all_required"])
        self.assertEqual(len(ids), len(self.extended["targets"]))
        # Changed/removed target in base metadata stays selected.
        base = dict(self.extended)
        base["targets"] = list(self.extended["targets"]) + [
            {"id": "alpha/unit/removed-in-head", "module": "alpha", "level": "unit",
             "plane": "behavior", "adapter": "native-unit", "profiles": ["headless", "all"]},
        ]
        ids, _ = self.select(["src/apps/alpha/src/main.cpp"],
                             base_plan=base, base_modules=self.mods)
        self.assertIn("alpha/unit/removed-in-head", ids)

    def test_affected_cli_over_git_range(self):
        self.repo.link_tooling()
        self.repo.write_and_stage("src/lib/beta/src/beta.h", "#pragma once\n// base\n")
        git = ["git", "-C", str(self.repo.root),
               "-c", "user.name=Acceptance", "-c", "user.email=acc@example.invalid"]
        subprocess.run(git + ["commit", "-q", "-m", "base"], check=True, capture_output=True)
        base_sha = subprocess.run(git + ["rev-parse", "HEAD"], check=True,
                                  capture_output=True, text=True).stdout.strip()
        self.repo.write_and_stage("src/lib/beta/src/beta.h", "#pragma once\n// head\n")
        subprocess.run(git + ["commit", "-q", "-m", "head"], check=True, capture_output=True)
        head_sha = subprocess.run(git + ["rev-parse", "HEAD"], check=True,
                                  capture_output=True, text=True).stdout.strip()
        pfile = self.tmp.root / "plan.json"
        pfile.write_text(json.dumps(self.extended, sort_keys=True), encoding="utf-8")
        p = run_cli([self.repo.root / "tools/test-runner/affected.py",
                     "--root", self.repo.root, "--plan", pfile,
                     "--range", f"{base_sha}..{head_sha}", "--json"])
        self.assertEqual(p.returncode, 0, p.stderr)
        out = json.loads(p.stdout)
        self.assertEqual(out["changed"], ["src/lib/beta/src/beta.h"])
        self.assertEqual(out["selected"], sorted(t["id"] for t in self.extended["targets"]))
        self.assertEqual(out["info"]["affected_modules"], ["alpha", "beta"])


if __name__ == "__main__":
    unittest.main()
