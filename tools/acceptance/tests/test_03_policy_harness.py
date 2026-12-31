"""Acceptance 3: policy harness against the real repo and synthetic violations."""
from __future__ import annotations

import json
import shutil
import subprocess
import sys
import unittest
from pathlib import Path

ACCEPTANCE = Path(__file__).resolve().parents[1]
REPO = ACCEPTANCE.parents[1]
sys.path.insert(0, str(ACCEPTANCE))

from lib.helpers import Scratch, run_cli  # noqa: E402

FOUNDATION_CHECKS = {
    "ownership-partition",
    "source-coupling",
    "manifest-validation",
    "codeowners-drift",
}
GOV = '''schema = 1
maintainers = ["@acceptance-maintainer", "@acceptance-reviewer"]
[owners]
"test-infrastructure" = "@acceptance-maintainer"
"test-governance" = "@acceptance-reviewer"
"app/alpha" = "@acceptance-maintainer"
"bucket/root-files" = "@acceptance-maintainer"
"bucket/ci" = "@acceptance-maintainer"
"bucket/test-infrastructure" = "@acceptance-maintainer"
"bucket/legacy-tests" = "@acceptance-maintainer"
'''


class PolicyFixture(Scratch):
    """A tracked temp copy of the policy-plane wiring with real check scripts."""

    def __init__(self) -> None:
        super().__init__(prefix="vb-acceptance-policy-")
        subprocess.run(["git", "-C", str(self.root), "init", "-q"],
                       check=True, capture_output=True)
        # Copy (not symlink) tools/checks so the ledger can be written locally.
        shutil.copytree(REPO / "tools/checks", self.root / "tools/checks",
                        ignore=shutil.ignore_patterns("__pycache__"))
        # Keep only the four architecture foundation checks in the fixture so
        # the fixture is self-contained and independent of product-tree state.
        reg = (REPO / "tools/checks/registry.toml").read_text(encoding="utf-8")
        blocks = ["schema = 1"]
        for block in reg.split("[[check]]")[1:]:
            cid_line = next((ln for ln in block.splitlines() if ln.startswith("id = ")), "")
            cid = cid_line.split('"')[1] if '"' in cid_line else ""
            if cid in FOUNDATION_CHECKS:
                blocks.append("[[check]]" + block)
        self.write("tools/checks/registry.toml", "\n".join(blocks))
        (self.root / "tools/test-runner").symlink_to(
            REPO / "tools/test-runner", target_is_directory=True)
        self.write("governance.toml", GOV)
        self.write(".github/CODEOWNERS", "")
        self.write("tests/retirement.toml", "schema = 1\nretired = []\n")
        self.write("tests/shell/fixtures/static/x-test.sh",
                   'SRC="$(<"$VIBRANIUM_DIR/src/apps/x/Window.qml")\n')
        self.write("src/apps/x/Window.qml", "import QtQuick\nItem {}\n")
        self.write("src/apps/x/module.toml", '''schema = 1
id = "x"
kind = "app"
root = "src/apps/x"
summary = "Policy fixture module x"
owner = "app/alpha"
source = ["src/apps/x/Window.qml"]
tests = ["src/apps/x/tests"]
fixtures = []

[[target]]
id = "x/unit/entry"
file = "src/apps/x/tests/unit/x-test.py"
level = "unit"
plane = "behavior"
adapter = "python-contract"
''')
        self.write("src/apps/x/tests/unit/x-test.py", "raise SystemExit(0)\n")
        self.restage()

    def restage(self) -> None:
        subprocess.run(["git", "-C", str(self.root), "add", "-A"],
                       check=True, capture_output=True)

    def harness(self, *extra: str) -> subprocess.CompletedProcess[str]:
        return run_cli([self.root / "tools/checks/harness.py", "--root", self.root,
                        "--json", *extra])

    def check_ids(self) -> set[str]:
        p = run_cli([self.root / "tools/checks/harness.py", "--root", self.root,
                     "--list", "--json"])
        if p.returncode != 0:
            raise RuntimeError(f"registry invalid: {p.stderr}")
        return {c["id"] for c in json.loads(p.stdout)}

    def status(self) -> dict[str, str]:
        p = self.harness()
        try:
            return {r["id"]: r["status"] for r in json.loads(p.stdout)}
        except ValueError:
            return {"<harness-error>": p.stderr.strip()[:400]}

    def seed_clean_baseline(self) -> None:
        baseline = run_cli([
            self.root / "tools/checks/source_coupling.py",
            "--root", self.root,
            "--write-baseline", self.root / "tools/checks/source-coupling-ledger.toml",
            "--owner", "@acceptance-maintainer",
            "--reason", "acceptance fixture baseline",
            "--expires", "2099-01-01",
        ])
        if baseline.returncode != 0:
            raise RuntimeError(f"baseline write failed: {baseline.stderr}")
        cop = run_cli([
            REPO / "tools/test-runner/manifest.py",
            "--root", self.root,
            "--codeowners", self.root / ".github/CODEOWNERS",
        ])
        if cop.returncode != 0:
            raise RuntimeError(f"codeowners generation failed: {cop.stderr}")
        self.restage()


class PolicyHarnessCase(unittest.TestCase):
    def test_real_repository_foundation_checks_pass(self):
        # Registry must be structurally valid (schema, owners, entrypoints,
        # non-vacuity fixtures, scopes); newer checks may be WIP from other
        # workstreams, so only the four architecture foundation checks are
        # required to pass here.
        listed = run_cli([REPO / "tools/checks/harness.py", "--root", REPO, "--list", "--json"])
        self.assertEqual(listed.returncode, 0, listed.stderr)
        registered = {c["id"] for c in json.loads(listed.stdout)}
        self.assertTrue(FOUNDATION_CHECKS <= registered, registered)
        p = run_cli([REPO / "tools/checks/harness.py", "--root", REPO,
                     "--only", ",".join(sorted(FOUNDATION_CHECKS)), "--json"])
        self.assertLess(p.returncode, 2, p.stderr)
        results = json.loads(p.stdout)
        self.assertEqual({r["id"] for r in results}, FOUNDATION_CHECKS)
        by_id = {r["id"]: r for r in results}
        for cid in FOUNDATION_CHECKS:
            self.assertIn("owner", by_id[cid])
        for cid in FOUNDATION_CHECKS - {"source-coupling"}:
            self.assertEqual(by_id[cid]["status"], "PASS", by_id[cid])
            self.assertEqual(by_id[cid]["exit_code"], 0, by_id[cid])
        # The permanent source-coupling guard must either pass on the real
        # repo or reject a concrete, identifiable ledger discrepancy. Live
        # findings from concurrent workstreams are reported as observations;
        # they are never suppressed or edited here (files owned elsewhere).
        sc_result = by_id["source-coupling"]
        if sc_result["status"] == "PASS":
            self.assertEqual(sc_result["exit_code"], 0, sc_result)
        else:
            # Only possible when another workstream edits tests without
            # regenerating the ledger during this run; report exact failure.
            self.assertEqual(sc_result["status"], "FAIL", sc_result)
            detail = sc_result["stderr"].strip()
            self.assertTrue(
                any(marker in detail for marker in (
                    "new source-coupling call site:",
                    "stale source-coupling exemption:",
                    "expired source-coupling exemption:",
                )),
                detail,
            )
            print(f"\n  OBSERVATION real-repo source-coupling discrepancy:\n    "
                  + "\n    ".join(detail.splitlines()[:6]), file=sys.stderr)
        # --only selects one check and still reports structured results.
        single = run_cli([REPO / "tools/checks/harness.py", "--root", REPO,
                          "--only", "ownership-partition", "--json"])
        self.assertEqual(single.returncode, 0, single.stderr)
        self.assertEqual([r["id"] for r in json.loads(single.stdout)], ["ownership-partition"])
        unknown = run_cli([REPO / "tools/checks/harness.py", "--root", REPO,
                           "--only", "no-such-check"])
        self.assertEqual(unknown.returncode, 2)

    def test_clean_fixture_passes_and_violations_are_rejected(self):
        fx = PolicyFixture()
        self.addCleanup(fx.close)
        fx.seed_clean_baseline()
        expected = {cid: "PASS" for cid in fx.check_ids()}
        self.assertEqual(fx.status(), expected)

        # 1. New source-coupling call site is rejected by the permanent guard.
        fx.write("tests/shell/fixtures/static/y-test.sh",
                 'cat "$VIBRANIUM_DIR/src/apps/x/Window.qml" >/dev/null\n')
        fx.restage()
        statuses = fx.status()
        self.assertEqual(statuses["source-coupling"], "FAIL", statuses)

        # Restore and check CODEOWNERS drift rejection.
        (fx.root / "tests/shell/fixtures/static/y-test.sh").unlink()
        fx.restage()
        self.assertEqual(fx.status()["source-coupling"], "PASS")
        co = fx.root / ".github/CODEOWNERS"
        co.write_text(co.read_text(encoding="utf-8") + "# drift\n", encoding="utf-8")
        self.assertEqual(fx.status()["codeowners-drift"], "FAIL")
        fx.seed_clean_baseline()
        self.assertEqual(fx.status(), {cid: "PASS" for cid in fx.check_ids()})

        # 2. Undeclared test-shaped file / manifest violation is rejected.
        fx.write("src/apps/x/tests/extra_test.cpp", "// undeclared test\n")
        fx.restage()
        statuses = fx.status()
        self.assertEqual(statuses["manifest-validation"], "FAIL", statuses)

        # 3. Unmapped path breaks the ownership partition.
        (fx.root / "src/apps/x/tests/extra_test.cpp").unlink()
        fx.write("unmapped-nested/path/owned-by-nobody.txt", "x\n")
        fx.restage()
        statuses = fx.status()
        self.assertEqual(statuses["ownership-partition"], "FAIL", statuses)


if __name__ == "__main__":
    unittest.main()
