#!/usr/bin/env python3
"""Tests for the move-stable source-file size ratchet."""
from __future__ import annotations

import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent / "policy"))

import check_size_ratchet as ratchet  # noqa: E402


class RatchetCase(unittest.TestCase):
    def setUp(self):
        # CI exports GITHUB_BASE_SHA into the harness process (and its
        # non-vacuity subprocesses inherit it); synthetic temp roots are
        # not that repo, so base mode must start scrubbed. The base
        # comparison test sets it explicitly.
        self._env_patch = mock.patch.dict(os.environ)
        self._env_patch.start()
        self.addCleanup(self._env_patch.stop)
        os.environ.pop("GITHUB_BASE_SHA", None)
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name)
        self.baseline = self.root / "baseline.toml"

    def tearDown(self):
        self.tmp.cleanup()

    def write(self, rel: str, lines: int) -> None:
        p = self.root / rel
        p.parent.mkdir(parents=True, exist_ok=True)
        p.write_text("x\n" * lines, encoding="utf-8")

    def write_baseline(self, entries: dict[str, int], limit: int = 800) -> None:
        self.baseline.write_text(ratchet._baseline_text(entries, limit), encoding="utf-8")

    def write_moved(self, rows: list[tuple[str, list[str]]]) -> None:
        text = ["schema = 1"]
        for src, dests in rows:
            text += [
                "",
                "[[moved]]",
                'kind = "file"',
                f'from = "{src}"',
                f"to = [{', '.join(repr(d) for d in dests)}]",
                'owner = "test-governance"',
                'reason = "move"',
                'moved_at = "2026-12-01"',
            ]
        (self.root / "tests").mkdir(exist_ok=True)
        (self.root / "tests/retirement.toml").write_text("\n".join(text) + "\n", encoding="utf-8")

    def evaluate(self):
        return ratchet.evaluate(self.root, self.baseline)

    def test_new_file_over_limit_fails(self):
        self.write_baseline({})
        self.write("src/new.py", 801)
        violations, _, _ = self.evaluate()
        self.assertTrue(any("new file src/new.py" in v for v in violations), violations)
        self.write("src/new.py", 800)
        violations, _, _ = self.evaluate()
        self.assertEqual(violations, [])

    def test_shrink_requires_tightening_and_update_refuses_growth(self):
        self.write_baseline({"src/big.py": 900})
        self.write("src/big.py", 850)
        violations, _, _ = self.evaluate()
        self.assertTrue(any("tighten the baseline" in v for v in violations), violations)
        code, errors = ratchet.update_baseline(self.root, self.baseline)
        self.assertEqual((code, errors), (0, []))
        self.assertEqual(self.evaluate()[0], [])
        self.write("src/big.py", 851)
        violations, _, _ = self.evaluate()
        self.assertTrue(any("over baseline 850" in v for v in violations), violations)
        code, errors = ratchet.update_baseline(self.root, self.baseline)
        self.assertEqual(code, 2)
        self.assertTrue(any("refusing to increase" in e for e in errors), errors)

    def test_move_keeps_root_baseline(self):
        self.write_baseline({"src/old.py": 900})
        self.write_moved([("src/old.py", ["src/new.py"])])
        self.write("src/new.py", 900)
        self.assertEqual(self.evaluate()[0], [])
        self.write("src/new.py", 901)
        violations, _, _ = self.evaluate()
        self.assertTrue(any("over baseline 900" in v for v in violations), violations)

    def test_split_shares_root_baseline(self):
        self.write_baseline({"src/big.py": 1000})
        self.write_moved([("src/big.py", ["src/a.py", "src/b.py"])])
        self.write("src/a.py", 500)
        self.write("src/b.py", 500)
        self.assertEqual(self.evaluate()[0], [])
        self.write("src/b.py", 501)
        violations, _, _ = self.evaluate()
        self.assertTrue(any("over baseline 1000" in v for v in violations), violations)
        self.write("src/a.py", 400)
        violations, _, _ = self.evaluate()
        self.assertTrue(any("tighten the baseline to 901" in v for v in violations), violations)
        self.assertEqual(ratchet.update_baseline(self.root, self.baseline)[0], 0)
        self.assertEqual(self.evaluate()[0], [])

    def test_stale_baseline_entry_fails(self):
        self.write_baseline({"src/gone.py": 900})
        violations, _, _ = self.evaluate()
        self.assertTrue(any("no live descendants" in v for v in violations), violations)

    def test_cc_family_extensions_are_counted(self):
        self.write_baseline({})
        self.write("src/new.cc", 801)
        violations, _, _ = self.evaluate()
        self.assertTrue(any("new file src/new.cc" in v for v in violations), violations)

    def test_baseline_limit_is_pinned_in_code(self):
        self.write_baseline({}, limit=900)
        self.write("src/new.py", 850)
        violations, _, _ = self.evaluate()
        self.assertTrue(any("new_file_limit must be 800" in v for v in violations),
                        violations)

    def test_extensionless_shebang_script_is_counted(self):
        self.write_baseline({})
        p = self.root / "bin" / "vb-tool"
        p.parent.mkdir(parents=True, exist_ok=True)
        p.write_text("#!/bin/bash\n" + "x\n" * 900, encoding="utf-8")
        violations, _, _ = self.evaluate()
        self.assertTrue(any("new file bin/vb-tool" in v for v in violations),
                        violations)

    def test_base_comparison_rejects_cap_rise_and_new_file_entry(self):
        def git(*args):
            subprocess.run(["git", "-C", str(self.root), *args], check=True,
                           capture_output=True, text=True)
        git("init", "-q")
        self.write("src/big.py", 900)
        committed = self.root / "tools/checks/size-baseline.toml"
        committed.parent.mkdir(parents=True, exist_ok=True)
        committed.write_text(ratchet._baseline_text({"src/big.py": 900}, 800),
                             encoding="utf-8")
        git("-c", "user.email=t@t", "-c", "user.name=t", "add", "-A")
        git("-c", "user.email=t@t", "-c", "user.name=t", "commit", "-qm", "base")
        base_sha = subprocess.run(
            ["git", "-C", str(self.root), "rev-parse", "HEAD"],
            check=True, capture_output=True, text=True).stdout.strip()
        # Grow the file and raise its cap in the same change: snapshot-exact
        # alone would pass, the base comparison must not.
        self.write("src/big.py", 1000)
        self.write_baseline({"src/big.py": 1000})
        with mock.patch.dict(os.environ, {"GITHUB_BASE_SHA": base_sha}):
            violations, _, _ = self.evaluate()
        self.assertTrue(any("rises 900 -> 1000" in v for v in violations), violations)
        # A baseline entry for a file that does not exist in the base fails.
        self.write("src/big.py", 900)
        self.write("src/new.py", 900)
        self.write_baseline({"src/big.py": 900, "src/new.py": 900})
        with mock.patch.dict(os.environ, {"GITHUB_BASE_SHA": base_sha}):
            violations, _, _ = self.evaluate()
        self.assertTrue(any("no file in base" in v for v in violations), violations)
        # Without GITHUB_BASE_SHA the snapshot rules alone apply (local mode).
        violations, _, _ = self.evaluate()
        self.assertFalse(any("base" in v for v in violations), violations)

    def test_lineage_cycle_is_reported(self):
        self.write_baseline({})
        self.write_moved([("src/a.py", ["src/b.py"]), ("src/b.py", ["src/a.py"])])
        violations, _, _ = self.evaluate()
        self.assertTrue(any("lineage cycle" in v for v in violations), violations)


if __name__ == "__main__":
    unittest.main()
