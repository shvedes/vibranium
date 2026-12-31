"""Acceptance 4: adversarial source-coupling ledger and manifest escape tests.

Verifies that the hardened detectors reject the enumerated evasion patterns
from proposal-v5 §2.2/§1.3/§5.2, plus ledger/CLI semantics. Where a deviation
from the spec still exists, the test is named ``test_gap_*`` and characterizes
the exact behavior; GAPS carries the machine-readable list.
"""
from __future__ import annotations

import json
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ACCEPTANCE = Path(__file__).resolve().parents[1]
REPO = ACCEPTANCE.parents[1]
sys.path.insert(0, str(ACCEPTANCE))
sys.path.insert(0, str(REPO / "tools/test-runner"))
sys.path.insert(0, str(REPO / "tools/checks"))

import manifest as mf  # noqa: E402
import source_coupling as sc  # noqa: E402
from lib.fixtures import SyntheticRepo, GOVERNANCE  # noqa: E402
from lib.helpers import Scratch, run_cli  # noqa: E402

GAPS = []

class Fixture:
    def __init__(self) -> None:
        self.tmp = tempfile.TemporaryDirectory(prefix="vb-acceptance-adv-")
        self.root = Path(self.tmp.name)

    def write(self, rel: str, text: str) -> Path:
        p = self.root / rel
        p.parent.mkdir(parents=True, exist_ok=True)
        p.write_text(text, encoding="utf-8")
        return p

    def close(self) -> None:
        self.tmp.cleanup()


def ledger_text(findings, *, expires="2099-01-01", owner="test-infrastructure",
                reason="legacy", extra=""):
    lines = ["schema = 1", ""]
    for f in findings:
        lines += [
            "[[exemption]]",
            f'target = "{f.target}"',
            f'file = "{f.file}"',
            f'kind = "{f.kind}"',
            f'site = "{f.site}"',
            f'owner = "{owner}"',
            f'reason = "{reason}"',
            f'expires = "{expires}"',
            "",
        ]
    return "\n".join(lines) + extra


class SourceCouplingSemanticsCase(unittest.TestCase):
    def setUp(self):
        self.fx = Fixture()
        self.addCleanup(self.fx.close)
        self.rel = "tests/shell/fixtures/static/x-test.sh"
        self.fx.write(self.rel, 'SRC="$(<"$VIBRANIUM_DIR/src/apps/x/Window.qml")"\n')
        self.findings = sc.scan_repo(self.fx.root)
        self.assertEqual(len(self.findings), 1)
        self.finding = self.findings[0]

    def ledger(self, *, expires="2099-01-01", owner="test-infrastructure", extra="",
               root=None):
        path = self.fx.write("ledger.toml", ledger_text(
            self.findings, expires=expires, owner=owner, extra=extra))
        return sc.load_ledger(path, root)

    def test_fingerprint_stability_and_site_sensitivity(self):
        # Whitespace normalization + line move preserves the site fingerprint.
        self.fx.write(self.rel, '\n\n   SRC="$(<"$VIBRANIUM_DIR/src/apps/x/Window.qml")"   \n')
        moved = sc.scan_repo(self.fx.root)
        self.assertEqual([f.site for f in moved], [self.finding.site])
        self.assertEqual([f.line for f in moved], [3])
        # A trailing comment changes the normalized snippet -> new site.
        self.fx.write(self.rel, 'SRC="$(<"$VIBRANIUM_DIR/src/apps/x/Window.qml")" # note\n')
        changed = sc.scan_repo(self.fx.root)
        self.assertNotEqual([f.site for f in changed], [self.finding.site])
        errors = sc.check_findings(changed, self.ledger(), "2026-12-28")
        self.assertTrue(any("new source-coupling" in e for e in errors), errors)
        self.assertTrue(any("stale source-coupling" in e for e in errors), errors)

    def test_ledger_gate_expiry_duplicates_and_schema(self):
        ledger = self.ledger()
        self.assertEqual(sc.check_findings(self.findings, ledger, "2026-12-28"), [])
        # Expiry is inclusive on the expiry date, exclusive afterwards.
        boundary = self.ledger(expires="2026-12-28")
        self.assertEqual(sc.check_findings(self.findings, boundary, "2026-12-28"), [])
        after = sc.check_findings(self.findings, boundary, "2026-12-29")
        self.assertTrue(any("expired source-coupling" in e for e in after), after)
        bad_date = sc.check_findings(self.findings, self.ledger(expires="not-a-date"), "2026-12-28")
        self.assertTrue(any("invalid expiry" in e for e in bad_date), bad_date)
        self.assertTrue(any("invalid today date" in e
                            for e in sc.check_findings(self.findings, ledger, "2026-99-99")))
        # New, stale, duplicate findings, duplicate/unknown/missing fields all fail.
        extra = sc.Finding("other-target", "other-file", "python-source-read", "python-source-read:deadbeef")
        errs = sc.check_findings(self.findings + [extra], ledger, "2026-12-28")
        self.assertTrue(any("new source-coupling" in e for e in errs))
        self.assertTrue(any("duplicate source-coupling finding" in e
                            for e in sc.check_findings(self.findings + self.findings,
                                                       ledger, "2026-12-28")))
        self.assertTrue(any("stale source-coupling" in e
                            for e in sc.check_findings([], ledger, "2026-12-28")))
        dup = self.ledger(extra=ledger_text(self.findings))
        self.assertTrue(any("duplicate exemption" in e for e in dup.errors), dup.errors)
        unknown = sc.load_ledger(self.fx.write("bad.toml", ledger_text(
            self.findings).replace('reason = "legacy"', 'bogus = "x"')))
        self.assertTrue(any("unknown fields" in e for e in unknown.errors))
        missing = sc.load_ledger(self.fx.write("missing.toml", ledger_text(
            self.findings).replace('expires = "2099-01-01"\n', "")))
        self.assertTrue(any("missing" in e for e in missing.errors))

    def test_ledger_owner_validated_when_root_supplied(self):
        self.fx.write("governance.toml", GOVERNANCE)
        self.assertEqual(self.ledger(owner="test-infrastructure", root=self.fx.root).errors, [])
        bad = self.ledger(owner="totally-unknown", root=self.fx.root)
        self.assertTrue(any("not in governance.toml" in e for e in bad.errors), bad.errors)

    def test_ledger_cli_check_and_write_baseline(self):
        self.fx.write("governance.toml", GOVERNANCE)
        (self.fx.root / "tools/checks").mkdir(parents=True, exist_ok=True)
        ledger = self.fx.root / "tools/checks/source-coupling-ledger.toml"
        tool = REPO / "tools/checks/source_coupling.py"
        w = run_cli([tool, "--root", self.fx.root, "--write-baseline", ledger,
                     "--owner", "test-infrastructure", "--reason", "legacy",
                     "--expires", "2099-01-01"])
        self.assertEqual(w.returncode, 0, w.stderr)
        c = run_cli([tool, "--root", self.fx.root, "--ledger", ledger, "--check", "--json"])
        self.assertEqual(c.returncode, 0, c.stderr)
        self.assertEqual(len(json.loads(c.stdout)), 1)
        # Expiry override: future today date must fail.
        c2 = run_cli([tool, "--root", self.fx.root, "--ledger", ledger, "--check",
                      "--today", "2100-01-01"])
        self.assertEqual(c2.returncode, 1)
        self.assertIn("expired source-coupling", c2.stderr)
        # --check and --write-baseline are mutually exclusive.
        both = run_cli([tool, "--root", self.fx.root, "--check", "--ledger", ledger,
                        "--write-baseline", self.fx.root / "other.toml",
                        "--owner", "test-infrastructure", "--reason", "legacy",
                        "--expires", "2099-01-01"])
        self.assertEqual(both.returncode, 2)
        self.assertIn("mutually exclusive", both.stderr)

    def test_ledger_owner_validated_via_api_path_discovery(self):
        self.fx.write("governance.toml", GOVERNANCE)
        ledger = self.ledger(owner="totally-unknown")
        self.assertTrue(any("not in governance.toml" in e for e in ledger.errors), ledger.errors)


class SourceCouplingEscapesCase(unittest.TestCase):
    def setUp(self):
        self.fx = Fixture()
        self.addCleanup(self.fx.close)

    def findings(self, rel: str, text: str):
        self.fx.write(rel, text)
        return sc.scan_repo(self.fx.root)

    def test_escape_qml_relative_is_detected(self):
        f = self.findings("tests/shell/fixtures/qml/probes/x.qml",
                          'function f() { const s = read("../../shell/features/x/X.qml") }\n')
        self.assertEqual([x.kind for x in f], ["qml-source-read"])

    def test_escape_shell_provenance_chain_and_declare_are_detected(self):
        f = self.findings("tests/shell/fixtures/static/x-test.sh", '''A="$VIBRANIUM_DIR"
B="$A/src"
C="$B/apps"
D="$C/x"
E="$D/Window.qml"
cat "$E"
declare -r F="$VIBRANIUM_DIR/shell/features/x/X.qml"
cat "$F"
''')
        self.assertEqual([x.kind for x in f], ["shell-source-read", "shell-source-read"])

    def test_escape_py_annotated_assignment_is_detected(self):
        f = self.findings("tests/shell/fixtures/static/x-test.py",
                          'from pathlib import Path\nREPO = Path(".")\nBASE: Path = REPO / "src"\n'
                          'with open(BASE / "apps/x/main.cpp") as fh: pass\n')
        self.assertEqual([x.kind for x in f], ["python-source-read"])

    def test_escape_node_constructor_is_detected(self):
        f = self.findings("tests/shell/fixtures/js/x.test.mjs",
                          'const evil = Object.getPrototypeOf(fn).constructor("return 1")()\n')
        self.assertEqual([x.kind for x in f], ["node-introspection"])

    def test_escape_policy_shelter_is_detected(self):
        f = self.findings("tools/checks/shelter-test.py",
                          'from pathlib import Path\nprint(Path("src/apps/x/main.cpp").read_text())\n')
        self.assertEqual([x.kind for x in f], ["python-source-read"])

    def test_native_cpp_tests_are_out_of_detector_scope(self):
        f = self.findings("src/apps/x/tests/unit/probe_test.cpp",
                          '#include <fstream>\nstd::ifstream f("src/apps/x/main.cpp");\n')
        self.assertEqual(f, [])


class ManifestEscapeCase(unittest.TestCase):
    def setUp(self):
        self.repo = SyntheticRepo()
        self.addCleanup(self.repo.close)

    def validate(self):
        return mf.validate_repo(self.repo.root)[3]

    def test_strict_validation_rejects_known_violations(self):
        alpha = (self.repo.root / "src/apps/alpha/module.toml").read_text(encoding="utf-8")
        # Unknown field, invalid owner, forbidden env, api outside source, role overlap,
        # undeclared test-shaped file, retired id reuse, unsafe build.produces,
        # symlink target.file escape.
        self.repo.write_and_stage("src/apps/alpha/module.toml", alpha + "\nbogus = 1\n")
        self.assertTrue(any("unknown fields" in e for e in self.validate()))
        self.repo.write_and_stage("src/apps/alpha/module.toml", alpha.replace(
            'owner = "app/alpha"', 'owner = "unregistered"'))
        self.assertTrue(any("not defined in governance" in e for e in self.validate()))
        self.repo.write_and_stage("src/apps/alpha/module.toml", alpha.replace(
            'deadline_s = 60', 'deadline_s = 60\nenv = { PATH = "/tmp" }'))
        self.assertTrue(any("forbidden env key" in e for e in self.validate()))
        self.repo.write_and_stage("src/apps/alpha/module.toml", alpha.replace(
            'api = ["src/apps/alpha/qml/Alpha.qml"]', 'api = ["src/apps/alpha/share/schema.json"]'))
        self.assertTrue(any("not covered by source" in e for e in self.validate()))
        self.repo.write_and_stage("src/apps/alpha/module.toml", alpha.replace(
            'fixtures = ["src/apps/alpha/tests/fixtures"]',
            'fixtures = ["src/apps/alpha/tests/fixtures", "src/apps/alpha/qml"]'))
        self.assertTrue(any("fixture overlaps" in e for e in self.validate()))
        self.repo.write_and_stage("src/apps/alpha/module.toml", alpha.replace(
            'id = "alpha/unit/main"', 'id = "alpha/unit/legacy-removed"'))
        self.assertTrue(any("retired and cannot be reused" in e for e in self.validate()))
        self.repo.write_and_stage("src/apps/alpha/module.toml", alpha.replace(
            'produces = ["bin/vb-app-alpha", "tests/alpha-unit"]',
            'produces = ["../../../../etc/passwd", "/abs/path"]'))
        self.assertTrue(any("build.produces has unsafe path" in e for e in self.validate()))
        self.repo.write_and_stage("src/apps/alpha/module.toml", alpha)
        self.repo.write_and_stage("src/apps/alpha/tests/unit/undeclared_test.cpp", "// oops\n")
        self.assertTrue(any("undeclared test-shaped file" in e for e in self.validate()))
        (self.repo.root / "src/apps/alpha/tests/unit/undeclared_test.cpp").unlink()
        self.repo.restage()
        self.assertEqual(self.validate(), [])
        # Symlink escape on target.file is rejected.
        outside = Scratch(prefix="vb-acceptance-outside-")
        self.addCleanup(outside.close)
        outside.write("secret.txt", "outside\n")
        link = self.repo.root / "src/apps/alpha/tests/unit/link.txt"
        link.symlink_to(outside.root / "secret.txt")
        self.repo.write_and_stage("src/apps/alpha/module.toml", alpha.replace(
            'file = "src/apps/alpha/tests/unit/main_test.cpp"',
            'file = "src/apps/alpha/tests/unit/link.txt"'))
        (self.repo.root / "src/apps/alpha/tests/unit/main_test.cpp").unlink()
        self.repo.restage()
        self.assertTrue(any("file escapes repository" in e for e in self.validate()))

    def test_escape_test_shaped_file_in_source_is_rejected(self):
        self.repo.write_and_stage("src/apps/alpha/src/sneaky_test.cpp", "// test\n")
        self.assertTrue(any("undeclared test-shaped file" in e for e in self.validate()))

    def test_escape_untracked_file_is_seen_and_rejected(self):
        self.repo.write("src/apps/alpha/tests/unit/untracked_test.cpp", "// test\n")
        self.assertTrue(any("undeclared test-shaped file" in e for e in self.validate()))

    def test_build_make_targets_escape_is_rejected(self):
        beta = (self.repo.root / "src/lib/beta/module.toml").read_text(encoding="utf-8")
        self.repo.write_and_stage("src/lib/beta/Makefile", "all:\n\t@true\n")
        self.repo.write_and_stage("src/lib/beta/module.toml", beta + '''
[build]
builder = "make"
component = "src/lib/beta"
make_targets = ["../../../../tmp/evil"]
''')
        self.assertTrue(any("build.make_targets has unsafe path" in e
                            for e in self.validate()), self.validate())

    def test_data_allowed_args_nonstrings_rejected(self):
        alpha = (self.repo.root / "src/apps/alpha/module.toml").read_text(encoding="utf-8")
        self.repo.write_and_stage("src/apps/alpha/module.toml", alpha.replace(
            'allowed_args = ["--strict"]', 'allowed_args = [123]'))
        self.assertTrue(any("allowed_args must be a list of strings" in e
                            for e in self.validate()), self.validate())

    def test_data_symlink_escape_is_rejected(self):
        outside = Scratch(prefix="vb-acceptance-outside-")
        self.addCleanup(outside.close)
        outside.write("schema.json", "{}")
        link = self.repo.root / "src/apps/alpha/share/leak.json"
        link.symlink_to(outside.root / "schema.json")
        alpha = (self.repo.root / "src/apps/alpha/module.toml").read_text(encoding="utf-8")
        self.repo.write_and_stage("src/apps/alpha/module.toml", alpha.replace(
            'paths = ["src/apps/alpha/share/schema.json"]',
            'paths = ["src/apps/alpha/share/leak.json"]'))
        self.assertTrue(any("path escapes repository via symlink" in e
                            for e in self.validate()), self.validate())
        self.assertEqual(link.resolve().read_text(encoding="utf-8"), "{}")


if __name__ == "__main__":
    unittest.main()
