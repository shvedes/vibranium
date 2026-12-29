#!/usr/bin/env python3
"""Tests for the tools/checks policy registry harness."""
from __future__ import annotations

import sys
import tempfile
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
REPO = HERE.parents[2]
sys.path.insert(0, str(HERE.parent))
sys.path.insert(0, str(REPO / "tools/test-runner"))

import harness  # noqa: E402


GOV = '''schema = 1
maintainers = ["@m"]
[owners]
"test-infrastructure" = "@m"
'''


class HarnessCase(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix="vb-policy-")
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        (self.root / "governance.toml").write_text(GOV)
        (self.root / "tools/checks").mkdir(parents=True)
        (self.root / "scripts").mkdir()
        (self.root / "scripts/pass.py").write_text("print('ok')\n")
        (self.root / "scripts/fail.py").write_text("import sys\nprint('bad', file=sys.stderr)\nsys.exit(1)\n")
        (self.root / "scripts/violate.py").write_text(
            "import json\n"
            "print('VB_POLICY_VIOLATION ' + json.dumps("
            "{'rule': 'demo', 'file': 'a.qml', 'detail': 'bad'}))\n"
            "raise SystemExit(1)\n"
        )
        (self.root / "fixture.py").write_text("x=1\n")
        (self.root / "selftest.py").write_text(
            "import unittest\n"
            "class T(unittest.TestCase):\n"
            "    def test_ok(self):\n"
            "        self.assertEqual(1, 1)\n"
        )
        self.registry = self.root / "tools/checks/registry.toml"
        self.write_registry([
            'id = "pass"', 'owner = "test-infrastructure"', 'scope = ["**"]',
            'entrypoint = "scripts/pass.py"', 'description = "passes"',
            'non_vacuity = "fixture.py"',
        ])

    def write_registry(self, block_lines):
        text = "schema = 1\n\n[[check]]\n" + "\n".join(block_lines) + "\n"
        self.registry.write_text(text)

    def test_pass_and_list(self):
        checks, errors = harness.load_registry(self.root)
        self.assertEqual(errors, [])
        self.assertEqual([c["id"] for c in checks], ["pass"])
        results = harness.run_checks(self.root, checks)
        self.assertEqual(results[0]["status"], "PASS")
        self.assertEqual(harness.main(["--root", str(self.root), "--json"]), 0)

    def test_fail_status_and_exit(self):
        self.write_registry([
            'id = "fail"', 'owner = "test-infrastructure"', 'scope = ["**"]',
            'entrypoint = "scripts/fail.py"', 'description = "fails"',
            'non_vacuity = "fixture.py"',
        ])
        checks, errors = harness.load_registry(self.root)
        self.assertEqual(errors, [])
        results = harness.run_checks(self.root, checks)
        self.assertEqual(results[0]["status"], "FAIL")
        self.assertEqual(harness.main(["--root", str(self.root)]), 1)

    def test_validation_errors(self):
        self.write_registry([
            'id = "pass"', 'owner = "unknown"', 'scope = ["**"]',
            'entrypoint = "scripts/missing.py"', 'description = "bad"',
            'non_vacuity = "missing-fixture"', 'bogus = 1',
        ])
        _, errors = harness.load_registry(self.root)
        self.assertTrue(any("unknown fields" in e for e in errors), errors)
        self.assertTrue(any("not in governance" in e for e in errors), errors)
        self.assertTrue(any("entrypoint missing" in e for e in errors), errors)
        self.assertTrue(any("non_vacuity fixture missing" in e for e in errors), errors)

    def test_duplicate_check_id(self):
        text = self.registry.read_text()
        self.registry.write_text(text + text.split("schema = 1\n\n", 1)[1])
        _, errors = harness.load_registry(self.root)
        self.assertTrue(any("duplicate check id" in e for e in errors), errors)

    def test_structured_violations_collected(self):
        self.write_registry([
            'id = "violate"', 'owner = "test-infrastructure"', 'scope = ["**"]',
            'entrypoint = "scripts/violate.py"', 'description = "violates"',
            'non_vacuity = "fixture.py"',
        ])
        checks, errors = harness.load_registry(self.root)
        self.assertEqual(errors, [])
        results = harness.run_checks(self.root, checks)
        self.assertEqual(results[0]["status"], "FAIL")
        self.assertEqual(results[0]["violations"], [
            {"check": "violate", "rule": "demo", "file": "a.qml", "detail": "bad"}
        ])
        self.assertEqual(harness.main(["--root", str(self.root), "--json"]), 1)

    def test_list_and_selftest(self):
        self.assertEqual(harness.main(["--root", str(self.root), "--list"]), 0)
        self.write_registry([
            'id = "pass"', 'owner = "test-infrastructure"', 'scope = ["**"]',
            'entrypoint = "scripts/pass.py"', 'description = "passes"',
            'non_vacuity = "selftest.py"',
        ])
        self.assertEqual(harness.main(["--root", str(self.root), "--selftest"]), 0)

    def test_invalid_id_and_scope(self):
        self.write_registry([
            'id = "Bad/ID"', 'owner = "test-infrastructure"', 'scope = ["../escape"]',
            'entrypoint = "scripts/pass.py"', 'description = "bad"',
            'non_vacuity = "fixture.py"',
        ])
        _, errors = harness.load_registry(self.root)
        self.assertTrue(any("invalid check id" in e for e in errors), errors)
        self.assertTrue(any("invalid scope path" in e for e in errors), errors)

    def test_real_repository_registry_runs(self):
        checks, errors = harness.load_registry(REPO)
        self.assertEqual(errors, [])
        ids = {c["id"] for c in checks}
        for expected in ("ownership-partition", "source-coupling",
                         "architecture/imports", "architecture/layers",
                         "architecture/qmldir", "architecture/common-tiers",
                         "architecture/harness"):
            self.assertIn(expected, ids)
        for c in checks:
            self.assertTrue(c["non_vacuity"].startswith(("tools/checks/selftests/",
                                                         "tools/test-runner/selftests/")), c)
        results = harness.run_checks(REPO, checks)
        # Live product checkout may have in-flight violations; every registered
        # check must still execute with a valid terminal status and structured rows.
        for r in results:
            self.assertIn(r["status"], ("PASS", "FAIL"), r)
            self.assertIsInstance(r["violations"], list)


if __name__ == "__main__":
    unittest.main()
