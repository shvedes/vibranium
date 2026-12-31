#!/usr/bin/env python3
"""Mutation / non-vacuity tests for the migrated architecture policy checks.

Each test copies the read-only input subtrees into a private scratch root,
records the check's violation rows on that snapshot, introduces one deliberate
violation, and asserts that a new violation of the expected named rule appears.
Row-identity delta assertions prove non-vacuity without depending on unrelated
in-flight product drift in the live checkout.
"""
from __future__ import annotations

import sys
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent))
sys.path.insert(0, str(HERE))

from policy import (  # noqa: E402
    check_common_tiers, check_harness_kit, check_imports, check_layers, check_qmldir,
)
from policy_fixture import PolicyFixture  # noqa: E402


def rows(report) -> set[tuple[str, str, str]]:
    """Violation identity (rule, file, detail) for robust delta assertions."""
    return {(v.rule, v.file, v.detail) for v in report.violations}


def has_rule(delta: set[tuple[str, str, str]], rule: str) -> bool:
    return any(r == rule for r, _file, _detail in delta)


class ImportsMutation(unittest.TestCase):
    def test_undeclared_qs_import(self):
        fx = PolicyFixture(("shell", "src/ui-kit/Vibranium/Common/Ui"))
        self.addCleanup(fx.close)
        base = rows(check_imports.check(fx.root))
        fx.mutate("shell/shell.qml", "import qs.boot", "import qs.ghost")
        self.assertTrue(has_rule(rows(check_imports.check(fx.root)) - base,
                                 "qs-import-declared"))

    def test_unaliased_controls_import(self):
        fx = PolicyFixture(("shell", "src/ui-kit/Vibranium/Common/Ui"))
        self.addCleanup(fx.close)
        base = rows(check_imports.check(fx.root))
        fx.mutate("src/ui-kit/Vibranium/Common/Ui/Button.qml",
                  "import QtQuick.Controls as Ctl", "import QtQuick.Controls")
        self.assertTrue(has_rule(rows(check_imports.check(fx.root)) - base,
                                 "controls-always-aliased"))


class LayersMutation(unittest.TestCase):
    def test_common_imports_boot(self):
        fx = PolicyFixture(("shell",))
        self.addCleanup(fx.close)
        base = rows(check_layers.check(fx.root))
        fx.mutate("shell/common/settings/Settings.qml",
                  "import Vibranium.Common.Core 1.0",
                  "import Vibranium.Common.Core 1.0\nimport qs.boot 1.0")
        self.assertTrue(has_rule(rows(check_layers.check(fx.root)) - base,
                                 "common-no-boot"))

    def test_services_imports_features(self):
        fx = PolicyFixture(("shell",))
        self.addCleanup(fx.close)
        base = rows(check_layers.check(fx.root))
        fx.mutate("shell/services/audio/Audio.qml",
                  "import Quickshell\n", "import Quickshell\nimport qs.features.launcher 1.0\n")
        new = rows(check_layers.check(fx.root)) - base
        self.assertTrue(has_rule(new, "services-no-features-module"))
        self.assertTrue(has_rule(new, "cross-layer-edge-contract"))


class QmldirMutation(unittest.TestCase):
    def test_missing_declared_type_file(self):
        fx = PolicyFixture(("shell", "src/ui-kit/Vibranium/Common/Ui"))
        self.addCleanup(fx.close)
        base = rows(check_qmldir.check(fx.root))
        fx.mutate("shell/common/qmldir", "module qs.common",
                  "module qs.common\nGhostType 1.0 GhostType.qml")
        self.assertTrue(has_rule(rows(check_qmldir.check(fx.root)) - base,
                                 "entry-file-exists"))

    def test_undeclared_aliased_member(self):
        fx = PolicyFixture(("shell", "src/ui-kit/Vibranium/Common/Ui"))
        self.addCleanup(fx.close)
        base = rows(check_qmldir.check(fx.root))
        text = fx.read("shell/boot/Boot.qml")
        fx.write("shell/boot/Boot.qml", text + "\nItem { property var leak: Common.GhostType {} }\n")
        self.assertTrue(has_rule(rows(check_qmldir.check(fx.root)) - base,
                                 "aliased-member-declared"))

    def test_bare_timer_shadowing(self):
        fx = PolicyFixture(("shell", "src/ui-kit/Vibranium/Common/Ui"))
        self.addCleanup(fx.close)
        base = rows(check_qmldir.check(fx.root))
        fx.mutate("shell/common/process/ProcessJob.qml", "import QtQml",
                  "import QtQml\nimport qs.services 1.0")
        self.assertTrue(has_rule(rows(check_qmldir.check(fx.root)) - base,
                                 "bare-timer-not-shadowed"))


class CommonTiersMutation(unittest.TestCase):
    def test_tier_import_violation(self):
        fx = PolicyFixture(("shell", "src/ui-kit/Vibranium/Common"))
        self.addCleanup(fx.close)
        base = rows(check_common_tiers.check(fx.root))
        fx.write("src/ui-kit/Vibranium/Common/Core/text/StringUtils.js",
                 fx.read("src/ui-kit/Vibranium/Common/Core/text/StringUtils.js")
                 + "\nimport Quickshell 1.0\n")
        self.assertTrue(has_rule(rows(check_common_tiers.check(fx.root)) - base,
                                 "Core-tier-boundaries"))

    def test_bridge_symlink_forbidden(self):
        fx = PolicyFixture(("shell", "src/ui-kit/Vibranium/Common"))
        self.addCleanup(fx.close)
        base = rows(check_common_tiers.check(fx.root))
        (fx.root / "shell/common/Core").symlink_to(fx.root / "src/ui-kit/Vibranium/Common/Core")
        new = rows(check_common_tiers.check(fx.root)) - base
        self.assertTrue(has_rule(new, "no-bridge-links"))
        self.assertTrue(has_rule(new, "no-common-forwarders"))


class HarnessKitMutation(unittest.TestCase):
    SUBTREES = ("tests/shell/lib", "tools/checks/selftests/harness_kit_suite.sh")

    def test_missing_suite_fails_closed(self):
        fx = PolicyFixture(self.SUBTREES)
        self.addCleanup(fx.close)
        (fx.root / "tools/checks/selftests/harness_kit_suite.sh").unlink()
        self.assertTrue(has_rule(rows(check_harness_kit.check(fx.root)),
                                 "harness-suite-exists"))

    def test_weakened_summary_exits_detected(self):
        fx = PolicyFixture(self.SUBTREES)
        self.addCleanup(fx.close)
        base = rows(check_harness_kit.check(fx.root))
        fx.mutate("tests/shell/lib/harness.sh", "  ((T_FAIL == 0))\n}", "  true\n}")
        self.assertTrue(has_rule(rows(check_harness_kit.check(fx.root)) - base,
                                 "harness-kit-failures"))


if __name__ == "__main__":
    unittest.main()
