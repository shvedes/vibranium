#!/usr/bin/env python3
"""Mutation / non-vacuity tests for policy check static/no-workarounds."""
from __future__ import annotations

import sys
import tempfile
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent))
import policy.check_no_workarounds as nw  # noqa: E402


class NoWorkaroundsMutation(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix="vb-nw-mutation-")
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        (self.root / "src/apps/probe/src").mkdir(parents=True)
        (self.root / "src/apps/probe/qml").mkdir(parents=True)
        (self.root / "src/apps/probe/tests").mkdir(parents=True)
        (self.root / "src/apps/probe/build").mkdir(parents=True)
        (self.root / "src/apps/probe/src/main.cpp").write_text(
            "#include <QProcess>\nvoid probe() {\n"
            '  QProcess p;\n  p.setProgram(QStringLiteral("hyprctl"));\n'
            '  void *h = dlopen("libfoo.so", RTLD_NOW);\n'
            "  QThread::msleep(10);\n}\n", encoding="utf-8")
        (self.root / "src/apps/probe/qml/Probe.qml").write_text(
            "import QtQml\nItem { property VbProcess proc: VbProcess {} }\n",
            encoding="utf-8")
        (self.root / "src/apps/probe/tests/test.cpp").write_text(
            'void t() { p.setProgram(QStringLiteral("hyprctl")); }\n', encoding="utf-8")
        (self.root / "src/apps/probe/build/gen.cpp").write_text(
            'void g() { p.setProgram(QStringLiteral("hyprctl")); }\n', encoding="utf-8")
        self.allow = self.root / "allow"
        self.allow.write_text(
            "src/apps/probe/src/main.cpp:shell-out:W-10\n"
            "src/apps/probe/src/main.cpp:runtime-loading:W-13\n"
            "src/apps/probe/src/main.cpp:sleep:W-12\n"
            "src/apps/probe/qml/Probe.qml:qml-vbprocess:W-07\n", encoding="utf-8")

    def violations(self, rule: str) -> list[str]:
        return [v.detail for v in nw.check(self.root, self.allow).violations
                if v.rule == rule]

    def test_seeded_allowlist_passes_and_controls_pass(self):
        rep = nw.check(self.root, self.allow)
        self.assertEqual(rep.violations, [], rep.violations)

    def test_new_workaround_fails(self):
        main = self.root / "src/apps/probe/src/main.cpp"
        main.write_text(main.read_text(encoding="utf-8")
                        + '  p.setProgram(QStringLiteral("git"));\n', encoding="utf-8")
        viols = self.violations("no-unallowlisted-workaround")
        self.assertTrue(any('main.cpp:8: [shell-out]' in v and '"git"' in v
                            for v in viols), viols)

    def test_stale_allowlist_fails(self):
        # Remove the matching sleep call to make its allowlist entry stale.
        main = self.root / "src/apps/probe/src/main.cpp"
        main.write_text("\n".join(line for line in main.read_text(encoding="utf-8").splitlines()
                                  if "msleep" not in line) + "\n", encoding="utf-8")
        stale = self.violations("no-stale-allowlist-entry")
        self.assertTrue(any("main.cpp:sleep has no match [W-12]" in v for v in stale), stale)

    def test_malformed_allowlist_fails(self):
        self.allow.write_text(self.allow.read_text(encoding="utf-8")
                              + "src/apps/probe/src/main.cpp:shell-out\n", encoding="utf-8")
        self.assertTrue(self.violations("allowlist-well-formed"))

    def test_excluded_paths_and_safe_calls(self):
        found = [v for v in nw.matches(self.root)]
        self.assertFalse(any("tests/test.cpp" in v[3] or "build/gen.cpp" in v[3]
                             for v in found), found)
        (self.root / "src/apps/probe/src/ok.cpp").write_text(
            "void ok() { QGuiApplication::exec(); QLibraryInfo::path(); }\n",
            encoding="utf-8")
        found = nw.matches(self.root)
        self.assertFalse(any("ok.cpp" in v[3] for v in found), found)


if __name__ == "__main__":
    unittest.main()
