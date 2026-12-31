#!/usr/bin/env python3
"""Unit tests for the ownership inventory/validator."""
from __future__ import annotations

import os
import sys
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent))

import ownership  # noqa: E402

REPO = HERE.parents[2]


class ClassifyCase(unittest.TestCase):
    def assertOwner(self, path, kind, ident):
        owner, err = ownership.classify(path)
        self.assertIsNone(err, f"{path}: {err}")
        self.assertEqual((owner.kind, owner.id), (kind, ident), path)

    def test_modules(self):
        self.assertOwner("src/apps/text-editor/qml/TextEditor/TextEditorWindow.qml",
                         "module", "app/text-editor")
        self.assertOwner("src/services/vibranium/src/main.cpp", "module", "service/vibranium")
        self.assertOwner("src/tools/screenshot/main.cpp", "module", "tool/screenshot")
        self.assertOwner("src/lib/host/qml/vb.qml", "module", "lib/host")
        self.assertOwner("src/ui-kit/Vibranium/Common/Core/text/StringUtils.js",
                         "module", "qml-common/core")
        self.assertOwner("src/ui-kit/Vibranium/Common/Ui/qmldir", "module", "qml-common/ui")
        self.assertOwner("shell/features/menu/MenuPanel.qml",
                         "module", "shell-feature/menu")
        self.assertOwner("shell/features/colorPicker/ColorPickerController.qml",
                         "module", "shell-feature/colorpicker")
        self.assertOwner("shell/features/powerMenu/PowerMenu.qml",
                         "module", "shell-feature/powermenu")
        self.assertOwner("shell/services/audio/Audio.qml",
                         "module", "shell-service/audio")
        self.assertOwner("shell/common/Exec.qml", "module", "shell-common")
        self.assertOwner("shell/assets/icons/arrow.svg", "module", "shell-common")
        self.assertOwner("shell/scripts/gen-units.mjs", "module", "shell-common")
        self.assertOwner("shell/boot/Boot.qml", "module", "shell-composition")
        self.assertOwner("shell/shell.qml", "module", "shell-composition")

    def test_buckets(self):
        self.assertOwner("install.sh", "bucket", "packaging")
        self.assertOwner("data/system/install/first-run/11-mimetype.sh", "bucket", "packaging")
        self.assertOwner("data/system/extras/usr/local/bin/su-bridge", "bucket", "packaging")
        self.assertOwner("data/skel/applications/chromium.desktop", "bucket", "packaging")
        self.assertOwner("data/hypr/init.lua", "bucket", "data-defaults")
        self.assertOwner("data/templates/colors.lua.tpl", "bucket", "data-defaults")
        self.assertOwner("data/skel/config/foot/foot.ini", "bucket", "data-defaults")
        self.assertOwner("data/system/uwsm/env", "bucket", "data-defaults")
        self.assertOwner("data/system/systemd/user/vibranium.service", "bucket", "data-defaults")
        self.assertOwner("migrations/1798900000.sh", "bucket", "data-defaults")
        self.assertOwner("src/commands/vb-shell", "bucket", "commands-legacy")
        self.assertOwner("data/system/awk/vb-pkg-parse-systemd.awk", "bucket", "commands-legacy")
        self.assertOwner("themes/nightfox/theme.info", "bucket", "themes")
        self.assertOwner(".github/workflows/test.yml", "bucket", "ci")
        self.assertOwner("ci/Dockerfile", "bucket", "ci")
        self.assertOwner("src/build/component.mk", "bucket", "repo-build")
        self.assertOwner("docs/user/install.md", "bucket", "docs")
        self.assertOwner("mkdocs.yml", "bucket", "docs")
        self.assertOwner("AGENTS.md", "bucket", "docs")
        self.assertOwner("docs/design/shell.md", "bucket", "docs")
        self.assertOwner(".agents/skills/vb-dev/SKILL.md", "bucket", "docs")
        self.assertOwner("src/ARCHITECTURE.md", "bucket", "docs")
        self.assertOwner("specs/test-architecture/proposal-v5.md",
                         "bucket", "governance-docs")
        self.assertOwner("tests/integration/cross/test.mjs", "bucket", "top-tests")
        self.assertOwner("tests/shell/runner/catalog.py", "bucket", "test-infrastructure")
        self.assertOwner("tests/shell/selftests/catalog-test.py",
                         "bucket", "test-infrastructure")
        self.assertOwner("tests/shell/lib/lib.sh", "bucket", "test-infrastructure")
        self.assertOwner("tests/shell/wrappers/native-unit.py",
                         "bucket", "test-infrastructure")
        self.assertOwner("tests/template-engine.sh", "bucket", "test-infrastructure")
        self.assertOwner("tests/retirement.toml", "bucket", "test-infrastructure")
        self.assertOwner("governance.toml", "bucket", "test-infrastructure")
        self.assertOwner("governance.toml", "bucket", "test-infrastructure")
        self.assertOwner("tests/shell/suites/qml/fixtures/helper.py",
                         "bucket", "test-infrastructure")
        self.assertOwner("tests/shell/catalog.toml", "bucket", "test-infrastructure")
        self.assertOwner("tests/benchmarks/file-manager-listing.py",
                         "bucket", "test-infrastructure")
        self.assertOwner("tools/test-runner/ownership.py", "bucket", "test-infrastructure")
        self.assertOwner(".gitignore", "bucket", "root-files")
        self.assertOwner("data/system/banner.txt", "bucket", "data-defaults")

    def test_errors(self):
        for path in ("/etc/passwd", "../outside", "src/random.txt",
                     "shell/mystery/file", "src/ui-kit/Other/file.qml",
                     "tests/unknown/file"):
            owner, err = ownership.classify(path)
            self.assertIsNone(owner, path)
            self.assertIsNotNone(err, path)

    def test_no_overlap_on_tracked_tree(self):
        paths = ownership.tracked_files(str(REPO))
        self.assertGreater(len(paths), 1000)
        for path in paths:
            matches = ownership.classified_owners(path)
            self.assertLessEqual(len(matches), 1, path)

    def test_real_partition_passes(self):
        report = ownership.build_report(ownership.tracked_files(str(REPO)))
        self.assertTrue(report["ok"], report["errors"])
        self.assertEqual(report["tracked"], len(ownership.tracked_files(str(REPO))))
        self.assertIn("module:app/text-editor", report["modules"])
        self.assertIn("bucket:test-infrastructure", report["buckets"])
        self.assertNotIn("bucket:legacy-tests", report["buckets"])


if __name__ == "__main__":
    unittest.main()
