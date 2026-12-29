#!/usr/bin/env python3
"""Tests for conservative affected-target selection."""
from __future__ import annotations

import sys
import unittest
from pathlib import Path
from types import SimpleNamespace

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent))

import affected  # noqa: E402


def mod(mid, root, uses=()):
    return SimpleNamespace(id=mid, paths=[root], uses=list(uses))


class AffectedCase(unittest.TestCase):
    def setUp(self):
        self.modules = [
            mod("a", "src/apps/a"),
            mod("b", "src/apps/b", uses=["a"]),
            mod("c", "src/apps/c"),
        ]
        self.plan = {
            "schema": 1,
            "targets": [
                {"id": "a/unit/x", "module": "a", "adapter": "native-unit",
                 "plane": "behavior", "level": "unit", "profiles": ["headless"]},
                {"id": "b/unit/y", "module": "b", "adapter": "native-unit",
                 "plane": "behavior", "level": "unit", "profiles": ["headless"]},
                {"id": "c/unit/z", "module": "c", "adapter": "native-unit",
                 "plane": "behavior", "level": "unit", "profiles": ["headless"]},
                {"id": "c/component/ui", "module": "c",
                 "adapter": "qml-component", "plane": "behavior",
                 "level": "component", "profiles": ["headless"]},
                {"id": "a/policy/rule", "module": "a", "adapter": "policy",
                 "plane": "policy", "level": "policy", "profiles": ["checks"]},
            ],
        }

    def select(self, changed, **kw):
        ids, info = affected.affected_targets(
            self.plan, self.modules, changed, **kw)
        return set(ids), info

    def test_reverse_uses_closure(self):
        ids, info = self.select(["src/apps/a/src/main.cpp"])
        self.assertIn("a/unit/x", ids)
        self.assertIn("b/unit/y", ids)  # b uses a
        self.assertNotIn("c/unit/z", ids)
        self.assertIn("a/policy/rule", ids)
        self.assertFalse(info["all_required"])

    def test_coarse_qml_bucket(self):
        ids, info = self.select(["src/apps/c/qml/Ui.qml"])
        self.assertIn("c/component/ui", ids)
        self.assertIn("c/unit/z", ids)
        self.assertNotIn("a/unit/x", ids)
        self.assertFalse(info["all_required"])

    def test_docs_only_empty_but_not_all(self):
        ids, info = self.select(["docs/user/guide.md"])
        self.assertEqual(ids, set())
        self.assertIn("NO_TESTS_AFFECTED", info["reason"])

    def test_global_and_unknown_select_all(self):
        all_ids = {t["id"] for t in self.plan["targets"]}
        for path in ("src/build/component.mk", "tools/foo", "src/unknown/x"):
            ids, info = self.select([path])
            self.assertEqual(ids, all_ids, path)
            self.assertTrue(info["all_required"], path)

    def test_empty_changed_selects_nothing(self):
        ids, info = self.select([])
        self.assertEqual(ids, set())

    def test_mixed_docs_and_code_not_docs_only(self):
        ids, info = self.select(["docs/x.md", "src/apps/c/src/c.cpp"])
        self.assertIn("c/unit/z", ids)

    def test_base_plan_without_base_modules_is_conservative(self):
        ids, info = self.select(
            ["src/apps/c/src/c.cpp"], base_plan={"targets": []})
        self.assertEqual(ids, {t["id"] for t in self.plan["targets"]})
        self.assertTrue(info["all_required"])


if __name__ == "__main__":
    unittest.main()
