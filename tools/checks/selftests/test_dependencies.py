#!/usr/bin/env python3
"""Tests for the declared-dependency/API policy check and its exemptions."""
from __future__ import annotations

import contextlib
import io
import sys
import tempfile
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent / "policy"))

import check_dependencies as deps  # noqa: E402

GOV = '''schema = 1
maintainers = ["@m"]
[owners]
"app/x" = "@m"
"lib/y" = "@m"
"test-governance" = "@m"
'''

MOD_X = '''schema = 1
id = "app/x"
kind = "app"
summary = "x"
owner = "app/x"
api = []
uses = []
root = "src/apps/x"
source = ["src/apps/x/src/**"]
tests = []
fixtures = []
'''

MOD_Y = '''schema = 1
id = "lib/y"
kind = "lib"
summary = "y"
owner = "lib/y"
api = []
uses = []
root = "src/lib/y"
source = ["src/lib/y/**"]
tests = []
fixtures = []
'''

EMPTY_LEDGER = "schema = 1\n"


class DependencyCase(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix="vb-dependency-")
        self.root = Path(self.tmp.name)
        self.write("governance.toml", GOV)
        self.write("tests/retirement.toml", "schema = 1\n")
        self.write("src/apps/x/module.toml", MOD_X)
        self.write("src/lib/y/module.toml", MOD_Y)
        self.write("src/lib/y/include/y.h", "int y();\n")
        self.write("src/apps/x/src/x.cpp", include_y())
        self.ledger = self.root / "ledger.toml"
        self.write("ledger.toml", EMPTY_LEDGER)

    def tearDown(self):
        self.tmp.cleanup()

    def write(self, rel: str, text: str) -> None:
        p = self.root / rel
        p.parent.mkdir(parents=True, exist_ok=True)
        p.write_text(text, encoding="utf-8")

    def run_check(self) -> tuple[int, str]:
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            code = deps.check(self.root, self.ledger)
        return code, out.getvalue()

    def test_undeclared_and_api_overreach_fail_then_declared_passes(self):
        code, out = self.run_check()
        self.assertEqual(code, 1)
        self.assertIn("undeclared dependency on lib/y", out)
        self.assertIn("reaches past lib/y api", out)
        self.write("src/lib/y/module.toml", MOD_Y.replace(
            "api = []", 'api = ["src/lib/y/include/y.h"]'))
        self.write("src/apps/x/module.toml", MOD_X.replace(
            "uses = []", 'uses = ["lib/y"]'))
        code, out = self.run_check()
        self.assertEqual(code, 0, out)

    def test_macro_percent_and_js_evasions_are_resolved(self):
        self.write("src/apps/x/src/x.cpp", macro_include())
        code, out = self.run_check()
        self.assertIn("undeclared dependency on lib/y", out)
        self.write("src/apps/x/src/x.cpp", percent_include())
        code, out = self.run_check()
        self.assertIn("undeclared dependency on lib/y", out)
        self.write("src/apps/x/src/x.cpp", "")
        self.write("src/apps/x/src/x.mjs",
                   'import { y } from "../../../lib/y/src/y.mjs"\n')
        self.write("src/lib/y/src/y.mjs", "export const y = 1\n")
        code, out = self.run_check()
        self.assertIn("undeclared dependency on lib/y", out)

    def test_bash_variable_indirection_is_resolved(self):
        self.write("src/apps/x/src/x.cpp", "")
        self.write("src/apps/x/src/x.sh",
                   'Y_LIB="../../../lib/y/src/y.sh"\nsource "$Y_LIB"\n')
        self.write("src/lib/y/src/y.sh", "echo y\n")
        code, out = self.run_check()
        self.assertIn("undeclared dependency on lib/y", out)

    def test_dynamic_load_requires_an_exemption(self):
        self.write("src/apps/x/src/x.cpp", "")
        self.write("src/apps/x/src/x.qml",
                   "Item {\n  Component.onCompleted: Qt.createComponent(expression)\n}\n")
        code, out = self.run_check()
        self.assertEqual(code, 1)
        self.assertIn("dynamic QML load with non-literal target", out)
        self.write("ledger.toml", '''schema = 1
[[exemption]]
module = "app/x"
kind = "dynamic-load"
scope = "src/apps/x/src/x.qml"
owner = "test-governance"
reason = "dynamic target supplied by the host"
retires_when = "when the loader becomes a static import"
''')
        code, out = self.run_check()
        self.assertEqual(code, 0, out)
        # A different file does not consume the exemption; it is stale.
        self.write("ledger.toml", '''schema = 1
[[exemption]]
module = "app/x"
kind = "dynamic-load"
scope = "src/apps/x/src/other.qml"
owner = "test-governance"
reason = "dynamic target supplied by the host"
retires_when = "when the loader becomes a static import"
''')
        code, out = self.run_check()
        self.assertEqual(code, 1)
        self.assertIn("stale exemption", out)

    def test_legacy_module_is_skipped_and_becomes_stale_once_populated(self):
        self.write("ledger.toml", '''schema = 1
[[legacy_module]]
module = "app/x"
owner = "test-governance"
reason = "not migrated yet"
retires_when = "when x declares uses/api"
''')
        code, out = self.run_check()
        self.assertEqual(code, 0, out)
        self.write("src/apps/x/module.toml", MOD_X.replace(
            "uses = []", 'uses = ["lib/y"]'))
        code, out = self.run_check()
        self.assertEqual(code, 1)
        self.assertIn("legacy_module entry is stale", out)

    def test_unresolved_include_fails(self):
        self.write("src/apps/x/src/x.cpp", '#include "vb/does/not/exist.h"\n')
        code, out = self.run_check()
        self.assertEqual(code, 1)
        self.assertIn("unresolved Vibranium include", out)

    def test_angle_root_relative_include_is_a_repo_reference(self):
        self.write("src/apps/x/src/x.cpp", "#include <src/lib/y/include/y.h>\n")
        code, out = self.run_check()
        self.assertEqual(code, 1, out)
        self.assertIn("undeclared dependency on lib/y", out)

    def test_macro_include_trailing_comment_and_header_macro(self):
        self.write("src/apps/x/src/x.cpp",
                   '#define Y_H "../../../lib/y/include/y.h"\n#include Y_H // y\n')
        code, out = self.run_check()
        self.assertIn("undeclared dependency on lib/y", out)
        self.write("src/apps/x/src/cfg.h",
                   '#define Y_H "../../../lib/y/include/y.h"\n')
        self.write("src/apps/x/src/x.cpp", '#include "cfg.h"\n#include Y_H\n')
        code, out = self.run_check()
        self.assertIn("undeclared dependency on lib/y", out)

    def test_qml_uri_import_trailing_comment_is_matched(self):
        self.write("src/apps/x/src/x.cpp", "")
        self.write("src/apps/x/src/x.qml",
                   "import Vibranium.Common.Core 1.0 // core\nItem {}\n")
        code, out = self.run_check()
        self.assertIn("unresolved module URI", out)
        self.write("src/apps/x/src/x.qml",
                   "import Vibranium.Common.Core 1.0;\nItem {}\n")
        code, out = self.run_check()
        self.assertIn("unresolved module URI", out)
        self.write("src/apps/x/src/x.qml",
                   "import Vibranium.Common.Core 1.0 /* core */\nItem {}\n")
        code, out = self.run_check()
        self.assertIn("unresolved module URI", out)

    def test_create_qml_object_nonliteral_requires_exemption(self):
        self.write("src/apps/x/src/x.cpp", "")
        self.write("src/apps/x/src/x.qml",
                   "Item {\n  Component.onCompleted: Qt.createQmlObject(expression, this)\n}\n")
        code, out = self.run_check()
        self.assertEqual(code, 1)
        self.assertIn("dynamic QML load with non-literal target", out)

    def test_js_dynamic_literal_and_export_from_are_scanned(self):
        self.write("src/apps/x/src/x.cpp", "")
        self.write("src/lib/y/src/y.mjs", "export const y = 1\n")
        self.write("src/apps/x/src/x.mjs",
                   'const m = await import("../../../lib/y/src/y.mjs")\n')
        code, out = self.run_check()
        self.assertIn("undeclared dependency on lib/y", out)
        self.write("src/apps/x/src/x.mjs",
                   'export { y } from "../../../lib/y/src/y.mjs"\n')
        code, out = self.run_check()
        self.assertIn("undeclared dependency on lib/y", out)

    def test_bash_transitive_midline_and_unresolved_source(self):
        self.write("src/apps/x/src/x.cpp", "")
        self.write("src/lib/y/src/y.sh", "echo y\n")
        self.write("src/apps/x/src/x.sh",
                   'D="../../../lib/y/src"\nY="$D/y.sh"\nsource "$Y"\n')
        code, out = self.run_check()
        self.assertIn("undeclared dependency on lib/y", out)
        self.write("src/apps/x/src/x.sh",
                   "true && source ../../../lib/y/src/y.sh\n")
        code, out = self.run_check()
        self.assertIn("undeclared dependency on lib/y", out)
        self.write("src/apps/x/src/x.sh",
                   "source ../../../lib/y/src/missing.sh\n")
        code, out = self.run_check()
        self.assertIn("unresolved bash source", out)
        # Command-position forms and forward variable references resolve.
        self.write("src/apps/x/src/x.sh",
                   "if source ../../../lib/y/src/y.sh; then true; fi\n")
        code, out = self.run_check()
        self.assertIn("undeclared dependency on lib/y", out)
        self.write("src/apps/x/src/x.sh",
                   'Y="$D/y.sh"\nD="../../../lib/y/src"\nsource "$Y"\n')
        code, out = self.run_check()
        self.assertIn("undeclared dependency on lib/y", out)

    def test_reference_to_unowned_file_fails(self):
        self.write("tools/thing.h", "int thing();\n")
        self.write("src/apps/x/src/x.cpp", '#include "../../../../tools/thing.h"\n')
        code, out = self.run_check()
        self.assertEqual(code, 1)
        self.assertIn("owned by no module source", out)

    def test_exemption_scope_does_not_cross_directories(self):
        self.write("src/apps/x/src/x.cpp", "")
        self.write("src/apps/x/src/sub/x.qml",
                   "Item {\n  Component.onCompleted: Qt.createComponent(expr)\n}\n")
        self.write("ledger.toml", '''schema = 1
[[exemption]]
module = "app/x"
kind = "dynamic-load"
scope = "src/apps/x/src/*.qml"
owner = "test-governance"
reason = "dynamic target supplied by the host"
retires_when = "when the loader becomes a static import"
''')
        code, out = self.run_check()
        self.assertEqual(code, 1)
        self.assertIn("stale exemption", out)


def include_y() -> str:
    return '#include "../../../lib/y/include/y.h"\n'


def macro_include() -> str:
    return ('#define Y_H "../../../lib/y/include/y.h"\n'
            '#include Y_H\n')


def percent_include() -> str:
    return '#include "..%2F..%2F..%2Flib%2Fy%2Finclude%2Fy.h"\n'


if __name__ == "__main__":
    unittest.main()
