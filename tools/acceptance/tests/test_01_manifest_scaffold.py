"""Acceptance 1: synthetic repo scaffold, manifest CLI, catalog, CODEOWNERS, digest."""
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

import manifest as mf  # noqa: E402
import ownership as own  # noqa: E402
from runner import catalog as runner_catalog  # noqa: E402
from lib.fixtures import SyntheticRepo  # noqa: E402
from lib.helpers import run_cli  # noqa: E402

EXPECTED_TARGETS = [
    "alpha/component/surface",
    "alpha/policy/inventory",
    "alpha/unit/main",
    "beta/unit/core",
]


class ManifestScaffoldCase(unittest.TestCase):
    def setUp(self):
        self.repo = SyntheticRepo()
        self.addCleanup(self.repo.close)

    def test_validate_json_plan_and_digest(self):
        p = self.repo.manifest_cli("--check", "--json")
        self.assertEqual(p.returncode, 0, p.stderr)
        plan = json.loads(p.stdout)
        self.assertEqual(plan["schema"], 1)
        self.assertEqual([t["id"] for t in plan["targets"]], EXPECTED_TARGETS)
        self.assertEqual(len(plan["module_targets"]), 2)
        # Derived fields from proposal-v5 §1.4
        by_id = {t["id"]: t for t in plan["targets"]}
        self.assertEqual(by_id["alpha/unit/main"]["category"], "native-unit")
        self.assertEqual(by_id["alpha/unit/main"]["owner_handles"], ["@acceptance-maintainer"])
        self.assertEqual(by_id["alpha/unit/main"]["artifacts"], ["alpha"])
        self.assertEqual(by_id["alpha/policy/inventory"]["profiles"], ["checks", "all"])
        self.assertIn("headless", by_id["alpha/component/surface"]["profiles"])
        self.assertEqual(by_id["beta/unit/core"]["owner_handles"], ["@acceptance-reviewer"])
        # Digest must match canonical content and be stable across invocations.
        body = {k: v for k, v in plan.items() if k != "digest"}
        canonical = json.dumps(body, sort_keys=True, separators=(",", ":"))
        import hashlib
        self.assertEqual(plan["digest"], hashlib.sha256(canonical.encode()).hexdigest())
        d1 = self.repo.manifest_cli("--digest")
        d2 = self.repo.manifest_cli("--digest")
        self.assertEqual(d1.returncode, 0, d1.stderr)
        self.assertEqual(d1.stdout.strip(), d2.stdout.strip(), plan["digest"])
        # In-process validation agrees with the CLI plan.
        mods, gov, inproc, errors = mf.validate_repo(self.repo.root)
        self.assertEqual(errors, [])
        self.assertEqual(inproc, plan)

    def test_catalog_emission_load_and_drift(self):
        cat = self.repo.root / "generated-catalog.toml"
        p = self.repo.manifest_cli("--catalog", cat)
        self.assertEqual(p.returncode, 0, p.stderr)
        text = cat.read_text(encoding="utf-8")
        # Policy-plane targets are excluded from the legacy catalog (§3.1).
        self.assertIn("alpha/unit/main", text)
        self.assertNotIn("alpha/policy/inventory", text)
        catalog, errors = runner_catalog.load_catalog(str(cat), str(self.repo.root))
        self.assertEqual(errors, [])
        self.assertEqual(set(catalog.targets), set(EXPECTED_TARGETS) - {"alpha/policy/inventory"})
        self.assertEqual(catalog.targets["alpha/unit/main"].artifacts, ["alpha"])
        self.assertEqual(catalog.targets["alpha/unit/main"].mechanisms, ["native-unit"])
        self.assertIn("alpha", catalog.artifacts)
        self.assertEqual(self.repo.manifest_cli("--check-catalog", cat).returncode, 0)
        cat.write_text(text + "\n# drift\n", encoding="utf-8")
        self.assertEqual(self.repo.manifest_cli("--check-catalog", cat).returncode, 1)

    def test_codeowners_generation_and_drift(self):
        cat = self.repo.root / "generated-catalog.toml"
        cop = self.repo.manifest_cli("--catalog", cat)
        self.assertEqual(cop.returncode, 0, cop.stderr)
        self.repo.restage()
        co = self.repo.root / ".github/CODEOWNERS"
        p = self.repo.manifest_cli("--codeowners", co)
        self.assertEqual(p.returncode, 0, p.stderr)
        self.repo.restage()
        text = co.read_text(encoding="utf-8")
        self.assertIn("/src/apps/alpha/ @acceptance-maintainer", text)
        self.assertIn("/src/lib/beta/ @acceptance-reviewer", text)
        self.assertIn("/ci/ @acceptance-maintainer", text)
        self.assertIn("/governance.toml @acceptance-maintainer", text)
        self.assertIn("/generated-catalog.toml @acceptance-maintainer", text)
        # Every tracked path has exactly one owner (ownership partition invariant).
        res = own.validate_paths(own.tracked_files(str(self.repo.root)))
        self.assertEqual(res.errors, [])
        self.assertEqual(self.repo.manifest_cli("--check-codeowners", co).returncode, 0)
        co.write_text(text.replace("@acceptance-maintainer", "@someone-else"), encoding="utf-8")
        self.assertEqual(self.repo.manifest_cli("--check-codeowners", co).returncode, 1)

    def test_plan_digest_detects_manifest_mutation(self):
        p = self.repo.manifest_cli("--digest")
        self.assertEqual(p.returncode, 0, p.stderr)
        before = p.stdout.strip()
        self.repo.write_and_stage(
            "src/lib/beta/module.toml",
            (self.repo.root / "src/lib/beta/module.toml").read_text(encoding="utf-8")
            + '\n[[target]]\nid = "beta/unit/extra"\nfile = "src/lib/beta/tests/unit/core_test.cpp"\n'
            'level = "unit"\nplane = "behavior"\nadapter = "native-unit"\n',
        )
        after = self.repo.manifest_cli("--digest")
        self.assertEqual(after.returncode, 0, after.stderr)
        self.assertNotEqual(before, after.stdout.strip())

    def test_real_repo_manifest_check_and_ownership(self):
        p = run_cli([REPO / "tools/test-runner/manifest.py", "--root", REPO, "--check", "--digest"])
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertEqual(len(p.stdout.strip()), 64)
        op = run_cli([REPO / "tools/test-runner/ownership.py", "--root", REPO, "--json"])
        self.assertEqual(op.returncode, 0, op.stderr)
        report = json.loads(op.stdout)
        self.assertTrue(report["ok"], report["errors"])
        self.assertGreater(report["tracked"], 0)


if __name__ == "__main__":
    unittest.main()
