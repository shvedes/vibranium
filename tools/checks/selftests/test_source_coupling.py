#!/usr/bin/env python3
"""Tests for the permanent source-coupling policy checker."""
from __future__ import annotations

import sys
import tempfile
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent))

import source_coupling as sc  # noqa: E402


class FixtureRepo:
    def __init__(self):
        self.tmp = tempfile.TemporaryDirectory(prefix="vb-src-coupling-")
        self.root = Path(self.tmp.name)

    def add(self, rel: str, content: str) -> Path:
        p = self.root / rel
        p.parent.mkdir(parents=True, exist_ok=True)
        p.write_text(content, encoding="utf-8")
        return p

    def close(self):
        self.tmp.cleanup()


class ShellDetection(unittest.TestCase):
    def test_source_read_and_file_assert_detected_but_fixtures_allowed(self):
        repo = FixtureRepo()
        self.addCleanup(repo.close)
        repo.add(
            "tests/shell/fixtures/static/x-test.sh",
            """#!/bin/bash
source "$(dirname "$0")/../../lib/lib.sh"
WINDOW="$VIBRANIUM_DIR/src/apps/x/Window.qml"
SRC="$(<"$WINDOW")"
t_file_contains "declares" "module X" "$WINDOW"
FIX="$TMP/fixture.txt"
cat "$FIX" >/dev/null
""",
        )
        findings = sc.scan_repo(repo.root)
        kinds = sorted(f.kind for f in findings)
        self.assertEqual(kinds, ["shell-source-file-assert", "shell-source-read"])
        self.assertEqual(len(findings), 2)
        self.assertTrue(all(f.target == "tests/shell/fixtures/static/x-test.sh" for f in findings))

    def test_fingerprint_stable_under_indentation_and_line_moves(self):
        a = sc._make_finding(
            "shell-source-read", "t/a", "f.sh", 3,
            'grep -Fq "x" "$WINDOW"', {},
        )
        b = sc._make_finding(
            "shell-source-read", "t/a", "f.sh", 10,
            '  grep  -Fq   "x"  "$WINDOW"  ', {},
        )
        # occurrence map resets per file scan; compare independently created
        self.assertEqual(a.site, b.site)


class NodeDetection(unittest.TestCase):
    def test_read_and_introspection(self):
        repo = FixtureRepo()
        self.addCleanup(repo.close)
        repo.add(
            "tests/shell/fixtures/js/x.test.mjs",
            """import fs from 'node:fs'
import path from 'node:path'
import { SHELL_DIR } from '../../lib/assert.mjs'
const src = fs.readFileSync(path.join(SHELL_DIR, 'features/x/X.qml'), 'utf8')
const evil = productFn.toString()
""",
        )
        findings = sc.scan_repo(repo.root)
        self.assertEqual(sorted(f.kind for f in findings),
                         ["node-introspection", "node-source-read"])


class QmlDetection(unittest.TestCase):
    def test_xhr_read_helper_and_source_calls(self):
        repo = FixtureRepo()
        self.addCleanup(repo.close)
        repo.add(
            "tests/shell/fixtures/qml/probes/x.qml",
            """function read(path) {
  const xhr = new XMLHttpRequest()
  xhr.open("GET", path, false)
}
function done() {
  const src = read("features/x/X.qml")
}
""",
        )
        findings = sc.scan_repo(repo.root)
        kinds = sorted(f.kind for f in findings)
        self.assertIn("qml-source-read", kinds)
        self.assertIn("qml-source-xhr", kinds)


class PythonDetection(unittest.TestCase):
    def test_open_source_path(self):
        repo = FixtureRepo()
        self.addCleanup(repo.close)
        repo.add(
            "tests/shell/fixtures/static/x-test.py",
            """REPO = object()
with open(REPO / "shell/features/x/X.qml") as fh:
    fh.read()
""",
        )
        findings = sc.scan_repo(repo.root)
        self.assertEqual([f.kind for f in findings], ["python-source-read"])


class LedgerGate(unittest.TestCase):
    def setUp(self):
        self.repo = FixtureRepo()
        self.addCleanup(self.repo.close)
        self.repo.add(
            "tests/shell/fixtures/static/x-test.sh",
            'SRC="$(<"$VIBRANIUM_DIR/src/apps/x/Window.qml")"\n',
        )
        self.findings = sc.scan_repo(self.repo.root)
        self.assertEqual(len(self.findings), 1)
        self.tmp = tempfile.TemporaryDirectory(prefix="vb-ledger-")
        self.addCleanup(self.tmp.cleanup)
        self.ledger_path = Path(self.tmp.name) / "ledger.toml"

    def write_ledger(self, findings, expires="2099-01-01", extra="", owner="team"):
        lines = ["schema = 1", ""]
        for f in findings:
            lines += [
                "[[exemption]]",
                f'target = "{f.target}"',
                f'file = "{f.file}"',
                f'kind = "{f.kind}"',
                f'site = "{f.site}"',
                f'owner = "{owner}"',
                'reason = "legacy"',
                f'expires = "{expires}"',
                "",
            ]
        self.ledger_path.write_text("\n".join(lines) + extra, encoding="utf-8")
        return sc.load_ledger(self.ledger_path)

    def test_matching_ledger_passes(self):
        ledger = self.write_ledger(self.findings)
        self.assertEqual(sc.check_findings(self.findings, ledger, "2026-12-28"), [])

    def test_new_finding_fails(self):
        ledger = self.write_ledger(self.findings)
        extra = sc.Finding("t", "f", "shell-source-read", "shell-source-read:deadbeef")
        errors = sc.check_findings(self.findings + [extra], ledger, "2026-12-28")
        self.assertTrue(any("new source-coupling" in e for e in errors), errors)

    def test_stale_and_expired_fail(self):
        ledger = self.write_ledger(self.findings, expires="2020-01-01")
        errors = sc.check_findings([], ledger, "2026-12-28")
        self.assertTrue(any("stale source-coupling" in e for e in errors), errors)
        self.assertTrue(any("expired source-coupling" in e for e in errors), errors)

    def test_duplicate_unknown_and_missing_fields(self):
        self.write_ledger(self.findings)
        text = self.ledger_path.read_text(encoding="utf-8")
        self.ledger_path.write_text(text + text.split("schema = 1\n\n", 1)[1], encoding="utf-8")
        dup = sc.load_ledger(self.ledger_path)
        self.assertTrue(any("duplicate exemption" in e for e in dup.errors), dup.errors)
        self.ledger_path.write_text(text.replace('reason = "legacy"', 'bogus = "x"'),
                                    encoding="utf-8")
        bad = sc.load_ledger(self.ledger_path)
        self.assertTrue(any("unknown fields" in e for e in bad.errors), bad.errors)


class WrapperDelegation(unittest.TestCase):
    def test_wrapper_delegation_is_followed_and_content_addressed(self):
        repo = FixtureRepo()
        self.addCleanup(repo.close)
        wrapper = "tests/shell/fixtures/static/wrapper-test.sh"
        impl = "tools/checks/policy/legacy-suites/static/wrapper.sh"
        repo.add(
            wrapper,
            '#!/bin/bash\nexec bash "$VB_REPO_ROOT/'
            + impl + '" "$@"\n',
        )
        repo.add(impl, 'cat "$VIBRANIUM_DIR/src/apps/x/Window.qml"\n')
        findings = [f for f in sc.scan_repo(repo.root) if f.kind != "retired-test-home"]
        self.assertEqual([f.kind for f in findings], ["delegated-legacy-suite"])
        site = findings[0].site
        # A second source read in the delegated suite changes the site hash.
        repo.add(impl, 'cat "$VIBRANIUM_DIR/src/apps/x/Window.qml"\ncat "$VIBRANIUM_DIR/src/apps/x/Other.qml"\n')
        changed = [f for f in sc.scan_repo(repo.root) if f.kind != "retired-test-home"]
        self.assertEqual([f.kind for f in changed], ["delegated-legacy-suite"])
        self.assertNotEqual(changed[0].site, site)

    def test_transitive_delegation_is_followed(self):
        repo = FixtureRepo()
        self.addCleanup(repo.close)
        wrapper = "tests/shell/fixtures/static/wrapper-test.sh"
        impl = "tools/checks/policy/legacy-suites/static/wrapper.sh"
        probe = "tools/checks/policy/legacy-suites/static/probe.sh"
        repo.add(wrapper, '#!/bin/bash\nexec bash "$VB_REPO_ROOT/' + impl + '" "$@"\n')
        repo.add(impl, '#!/bin/bash\nexec bash "$VB_REPO_ROOT/' + probe + '" "$@"\n')
        repo.add(probe, 'cat "$VIBRANIUM_DIR/src/apps/x/Window.qml"\n')
        findings = [f for f in sc.scan_repo(repo.root) if f.kind != "retired-test-home"]
        self.assertTrue(findings, "transitive delegation produced no finding")
        self.assertTrue(all(f.kind == "delegated-legacy-suite" for f in findings), findings)
        self.assertTrue(any("transitive" in f.excerpt for f in findings), findings)

    def test_concatenated_delegation_is_followed(self):
        repo = FixtureRepo()
        self.addCleanup(repo.close)
        wrapper = "tests/shell/fixtures/static/wrapper-test.sh"
        impl = "tools/checks/policy/legacy-suites/static/wrapper.sh"
        repo.add(wrapper,
                 '#!/bin/bash\nexec bash "$VB_REPO_ROOT/tools/checks/policy/'
                 'legacy-suites/static/"wrapper.sh" "$@"\n')
        repo.add(impl, 'cat "$VIBRANIUM_DIR/src/apps/x/Window.qml"\n')
        findings = [f for f in sc.scan_repo(repo.root) if f.kind != "retired-test-home"]
        self.assertEqual([f.kind for f in findings], ["delegated-legacy-suite"])


class RetiredHomes(unittest.TestCase):
    def test_retired_legacy_homes_are_guarded(self):
        repo = FixtureRepo()
        self.addCleanup(repo.close)
        for home in sc.RETIRED_TEST_HOMES:
            repo.add(home + "returned-test.sh", "#!/bin/bash\ntrue\n")
        findings = sc.scan_repo(repo.root)
        self.assertEqual([f.kind for f in findings],
                         ["retired-test-home", "retired-test-home"])


class RepoScan(unittest.TestCase):
    def test_real_scan_is_deterministic_and_matches_ledger(self):
        root = Path(__file__).resolve().parents[3]
        a = sc.scan_repo(root)
        b = sc.scan_repo(root)
        self.assertEqual([f.as_dict() for f in a], [f.as_dict() for f in b])
        ledger = sc.load_ledger(root / "tools/checks/source-coupling-ledger.toml", root)
        self.assertEqual(sc.check_findings(a, ledger, "2026-12-30"), [])
        self.assertTrue(all(f.kind != "retired-test-home" for f in a))


if __name__ == "__main__":
    unittest.main()
