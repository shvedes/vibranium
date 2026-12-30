#!/usr/bin/env python3
"""Tests for the manifest schema/validator and deterministic plan generator."""
from __future__ import annotations

import sys
import tempfile
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
REPO = HERE.parents[2]
sys.path.insert(0, str(HERE.parent))
sys.path.insert(0, str(REPO / "tests/shell"))

import manifest as mf  # noqa: E402
from runner import catalog as runner_catalog  # noqa: E402


GOV = '''schema = 1
maintainers = ["@maintainer"]
[owners]
"app/x" = "@maintainer"
"lib/y" = "@maintainer"
"test-governance" = "@maintainer"
"bucket/test-infrastructure" = "@maintainer"
"bucket/root-files" = "@maintainer"
"bucket/ci" = "@maintainer"
'''

MOD_X = '''schema = 1
id = "x"
kind = "app"
root = "src/apps/x"
summary = "Test app x"
owner = "app/x"
api = ["src/apps/x/qml/X.qml"]
uses = ["y"]
source = ["src/apps/x/src/**", "src/apps/x/qml/**"]
tests = ["src/apps/x/tests/unit", "src/apps/x/tests/component"]
fixtures = ["src/apps/x/tests/fixtures"]

[[data]]
id = "x-schema"
paths = ["src/apps/x/share/data.json"]
loader = "x:loadSchema"
allowed_args = []

[build]
builder = "make"
component = "src/apps/x"
env_var = "VIBRANIUM_X"
produces = ["bin/vb-app-x", "tests/x-unit"]
make_targets = ["all", "@BUILD@/tests/x-unit"]
output_env = { VB_X_UNIT_BIN = "tests/x-unit" }

[[target]]
id = "x/unit/doc"
file = "src/apps/x/tests/unit/doc_test.cpp"
level = "unit"
plane = "behavior"
adapter = "native-unit"
artifacts = ["x"]
args = ["--bin-env", "VB_X_UNIT_BIN"]

[[target]]
id = "x/component/ui"
file = "src/apps/x/tests/component/tst_ui.qml"
level = "component"
plane = "behavior"
adapter = "qml-component"
deadline_s = 240
'''

MOD_Y = '''schema = 1
id = "y"
kind = "lib"
root = "src/lib/y"
summary = "Test lib y"
owner = "lib/y"
uses = []
source = ["src/lib/y/**"]
tests = []
fixtures = []
'''

RETIRE = '''schema = 1
retired = []
'''


class RepoCase(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix="vb-manifest-")
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        self.write("governance.toml", GOV)
        self.write("tests/retirement.toml", RETIRE)
        files = [
            "src/apps/x/src/main.cpp",
            "src/apps/x/qml/X.qml",
            "src/apps/x/share/data.json",
            "src/apps/x/Makefile",
            "src/apps/x/tests/unit/doc_test.cpp",
            "src/apps/x/tests/component/tst_ui.qml",
            "src/apps/x/tests/fixtures/sample.txt",
            "src/lib/y/src/y.cpp",
        ]
        for rel in files:
            self.write(rel, "x\n")
        self.write("src/apps/x/module.toml", MOD_X)
        self.write("src/lib/y/module.toml", MOD_Y)

    def write(self, rel: str, content: str) -> Path:
        p = self.root / rel
        p.parent.mkdir(parents=True, exist_ok=True)
        p.write_text(content, encoding="utf-8")
        return p

    def validate(self):
        return mf.validate_repo(self.root)


class ValidCase(RepoCase):
    def test_valid_plan_and_determinism(self):
        mods, gov, plan, errors = self.validate()
        self.assertEqual(errors, [])
        self.assertEqual([m.id for m in mods], ["x", "y"])
        self.assertEqual([t["id"] for t in plan["targets"]], ["x/component/ui", "x/unit/doc"])
        self.assertEqual(plan["targets"][0]["category"], "qml-headless")
        self.assertEqual(plan["targets"][1]["category"], "native-unit")
        self.assertEqual(plan["targets"][0]["owner_handles"], ["@maintainer"])
        self.assertIn("headless", plan["targets"][0]["profiles"])
        # same root revalidates identically
        _, _, plan2, errors2 = self.validate()
        self.assertEqual(errors2, [])
        self.assertEqual(plan, plan2)
        self.assertEqual(plan["digest"], plan2["digest"])

    def test_cli_check_json_digest(self):
        self.assertEqual(mf.main(["--root", str(self.root), "--check"]), 0)
        self.assertEqual(mf.main(["--root", str(self.root), "--digest"]), 0)

    def test_codeowners_generation_and_drift(self):
        path = self.root / ".github/CODEOWNERS"
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text("", encoding="utf-8")
        mods, gov, plan, errors = self.validate()
        self.assertEqual(errors, [])
        text, cerrs = mf.generate_codeowners(self.root, mods, gov)
        self.assertEqual(cerrs, [])
        self.assertIn("/src/apps/x/ @maintainer", text)
        self.assertIn("/src/lib/y/ @maintainer", text)
        self.assertIn("/tests/retirement.toml @maintainer", text)
        self.assertIn("/governance.toml @maintainer", text)
        self.assertIn("/.github/ @maintainer", text)
        path.write_text(text, encoding="utf-8")
        self.assertEqual(mf.main(["--root", str(self.root),
                                  "--check-codeowners", str(path)]), 0)
        path.write_text(text + "# drift\n", encoding="utf-8")
        self.assertEqual(mf.main(["--root", str(self.root),
                                  "--check-codeowners", str(path)]), 1)

    def test_agents_map_generation_and_drift(self):
        path = self.root / "AGENTS.md"
        path.write_text(
            "# Guide\n\n<!-- BEGIN GENERATED MODULE MAP -->\nold\n"
            "<!-- END GENERATED MODULE MAP -->\n",
            encoding="utf-8",
        )
        mods, gov, plan, errors = self.validate()
        self.assertEqual(errors, [])
        text, aerrs = mf.generate_agents(self.root, mods, gov, plan, path)
        self.assertEqual(aerrs, [])
        self.assertIn(
            "| `x` | app | @maintainer | `src/apps/x` | 2 | `y` | "
            "`src/apps/x/qml/X.qml` | Test app x |",
            text,
        )
        path.write_text(text, encoding="utf-8")
        self.assertEqual(mf.main(["--root", str(self.root),
                                  "--check-agents", str(path)]), 0)
        path.write_text(text.replace("| `x` |", "| `bogus` |"), encoding="utf-8")
        self.assertEqual(mf.main(["--root", str(self.root),
                                  "--check-agents", str(path)]), 1)
        path.write_text("# Guide without markers\n", encoding="utf-8")
        self.assertEqual(mf.main(["--root", str(self.root),
                                  "--agents", str(path)]), 1)
        with self.assertRaises(SystemExit) as cm:
            mf.main(["--root", str(self.root), "--agents", str(path),
                     "--check-agents", str(path)])
        self.assertEqual(cm.exception.code, 2)

    def test_generated_catalog_loads_in_runner_and_check_drift(self):
        mods, gov, plan, errors = self.validate()
        self.assertEqual(errors, [])
        text = mf.plan_to_catalog_toml(plan)
        cat_path = self.root / "generated-catalog.toml"
        cat_path.write_text(text, encoding="utf-8")
        cat, errors = runner_catalog.load_catalog(str(cat_path), str(self.root))
        self.assertEqual(errors, [])
        self.assertEqual(set(cat.targets), {"x/component/ui", "x/unit/doc"})
        self.assertEqual(cat.targets["x/unit/doc"].artifacts, ["x"])
        self.assertEqual(mf.main(["--root", str(self.root),
                                  "--check-catalog", str(cat_path)]), 0)
        cat_path.write_text(text + "\n# drift\n", encoding="utf-8")
        self.assertEqual(mf.main(["--root", str(self.root),
                                  "--check-catalog", str(cat_path)]), 1)


class ValidationCase(RepoCase):
    def assertErr(self, needle):
        _, _, _, errors = self.validate()
        self.assertTrue(errors, "expected validation error")
        self.assertTrue(any(needle in e for e in errors), errors)

    def test_unknown_fields_rejected(self):
        self.write("src/apps/x/module.toml", MOD_X + "\n[[target]]\nid = \"x/unit/bogus\"\nfile = \"src/apps/x/tests/unit/doc_test.cpp\"\nlevel = \"unit\"\nplane = \"behavior\"\nadapter = \"native-unit\"\nbogus = 1\n")
        self.assertErr("unknown fields ['bogus']")

    def test_api_must_be_subset_of_source(self):
        text = MOD_X.replace("api = [\"src/apps/x/qml/X.qml\"]",
                             "api = [\"src/apps/x/other/Y.qml\"]")
        self.write("src/apps/x/other/Y.qml", "x")
        self.write("src/apps/x/module.toml", text)
        self.assertErr("api 'src/apps/x/other/Y.qml' is not covered by source")

    def test_fixture_cannot_overlap_source(self):
        text = MOD_X.replace('fixtures = ["src/apps/x/tests/fixtures"]',
                             'fixtures = ["src/apps/x/tests/fixtures", "src/apps/x/qml"]')
        self.write("src/apps/x/module.toml", text)
        self.assertErr("fixture overlaps")

    def test_api_glob_covers_every_matched_source_file(self):
        self.write("src/apps/x/qml/Y.qml", "x\n")
        text = MOD_X.replace(
            'source = ["src/apps/x/src/**", "src/apps/x/qml/**"]',
            'source = ["src/apps/x/src/**", "src/apps/x/qml/X.qml"]',
        ).replace(
            'api = ["src/apps/x/qml/X.qml"]',
            'api = ["src/apps/x/qml"]',
        )
        self.write("src/apps/x/module.toml", text)
        self.assertErr("api 'src/apps/x/qml' is not covered by source globs")
        text = MOD_X.replace('api = ["src/apps/x/qml/X.qml"]',
                             'api = ["outside/X.qml"]')
        self.write("src/apps/x/module.toml", text)
        self.assertErr("api 'outside/X.qml' is outside module roots")

    def test_numeric_boolean_negative_and_empty_profiles_rejected(self):
        cases = [
            (MOD_X.replace("schema = 1", "schema = true", 1), "schema must be 1"),
            (MOD_X.replace("deadline_s = 240", "deadline_s = true"),
             "deadline_s must be a positive number"),
            (MOD_X.replace("deadline_s = 240", "deadline_s = -1"),
             "deadline_s must be a positive number"),
            (MOD_X.replace("deadline_s = 240", "weight = true"),
             "weight must be a positive integer"),
            (MOD_X.replace("deadline_s = 240", "profiles = []"),
             "profiles must not be empty"),
        ]
        for text, needle in cases:
            self.write("src/apps/x/module.toml", text)
            self.assertErr(needle)

    def test_target_id_charset_rejected(self):
        self.write("src/apps/x/module.toml",
                   MOD_X.replace('id = "x/unit/doc"', 'id = "x/unit/Doc"'))
        self.assertErr("missing/invalid id")

    def test_symlink_escape_rejected(self):
        with tempfile.TemporaryDirectory() as other:
            outside = Path(other) / "escape.cpp"
            outside.write_text("x\n", encoding="utf-8")
            (self.root / "src/apps/x/src/escape.cpp").symlink_to(outside)
            self.assertErr("escapes repository via symlink")

    def test_retirement_successor_must_resolve_without_cycle(self):
        ret = '''schema = 1
[[retired]]
kind = "target"
id = "x/unit/old"
owner = "test-governance"
reason = "replaced"
successors = ["x/unit/missing"]
removed_at = 2026-12-01
'''
        self.write("tests/retirement.toml", ret)
        self.assertErr("unknown successor 'x/unit/missing'")
        cycle = '''schema = 1
[[retired]]
kind = "target"
id = "x/unit/old"
owner = "test-governance"
reason = "replaced"
successors = ["x/unit/older"]
removed_at = 2026-12-01
[[retired]]
kind = "target"
id = "x/unit/older"
owner = "test-governance"
reason = "replaced"
successors = ["x/unit/old"]
removed_at = 2026-12-01
'''
        self.write("tests/retirement.toml", cycle)
        self.assertErr("successor cycle")

    def test_moved_file_lineage_validates_paths_and_cycles(self):
        moved = '''schema = 1
[[moved]]
kind = "file"
from = "src/apps/x/src/main.cpp"
to = ["src/apps/x/src/moved.cpp"]
owner = "test-governance"
reason = "rename"
moved_at = 2026-12-01
'''
        self.write("tests/retirement.toml", moved)
        self.assertErr("moved file source still exists")
        self.write("src/apps/x/src/moved.cpp", "x\n")
        (self.root / "src/apps/x/src/main.cpp").unlink()
        _, _, _, errors = self.validate()
        self.assertEqual(errors, [])
        moved_missing = moved.replace("src/apps/x/src/moved.cpp", "src/apps/x/src/gone.cpp")
        self.write("tests/retirement.toml", moved_missing)
        self.assertErr("moved file destination missing")
        cycle = '''schema = 1
[[moved]]
kind = "file"
from = "src/apps/x/old-a"
to = ["src/apps/x/old-b"]
owner = "test-governance"
reason = "rename"
moved_at = 2026-12-01
[[moved]]
kind = "file"
from = "src/apps/x/old-b"
to = ["src/apps/x/old-a"]
owner = "test-governance"
reason = "rename"
moved_at = 2026-12-01
'''
        self.write("tests/retirement.toml", cycle)
        self.assertErr("moved cycle")

    def test_undeclared_test_shaped_file_rejected(self):
        self.write("src/apps/x/tests/unit/extra_test.cpp", "x")
        self.assertErr("undeclared test-shaped file")

    def test_declared_missing_file_rejected(self):
        (self.root / "src/apps/x/tests/unit/doc_test.cpp").unlink()
        self.assertErr("file does not exist")

    def test_target_outside_tests_roots_rejected(self):
        self.write("src/apps/x/src/other_test.cpp", "x")
        text = MOD_X.replace(
            'file = "src/apps/x/tests/unit/doc_test.cpp"',
            'file = "src/apps/x/src/other_test.cpp"',
        )
        self.write("src/apps/x/module.toml", text)
        self.assertErr("outside module tests globs")

    def test_duplicate_target_id_rejected(self):
        text = MOD_X.replace('id = "x/component/ui"', 'id = "x/unit/doc"')
        self.write("src/apps/x/module.toml", text)
        self.assertErr("duplicate target id")

    def test_duplicate_module_id_and_root_overlap(self):
        self.write("src/apps/x/module.toml", MOD_X.replace('id = "x"', 'id = "z"'))
        text = MOD_Y.replace('id = "y"', 'id = "z"')
        self.write("src/lib/y/module.toml", text)
        self.assertErr("duplicate module id")

    def test_owner_must_resolve_in_governance(self):
        self.write("src/apps/x/module.toml", MOD_X.replace('owner = "app/x"',
                                                             'owner = "unknown"'))
        self.assertErr("not defined in governance")

    def test_invalid_governance_handle_rejected(self):
        self.write("governance.toml", GOV.replace('"@maintainer"', '"not-a-handle"'))
        self.assertErr("invalid maintainer handle")

    def test_policy_target_requires_scope_and_plane(self):
        text = MOD_X + '''
[[target]]
id = "x/policy/rule"
file = "src/apps/x/tests/unit/rule.py"
level = "policy"
plane = "behavior"
adapter = "policy"
'''
        self.write("src/apps/x/tests/unit/rule.py", "x")
        self.write("src/apps/x/module.toml", text)
        self.assertErr("level 'policy' requires plane 'policy'")

    def test_integration_package_session_requirements(self):
        text = MOD_X + '''
[[target]]
id = "x/integration/i"
file = "src/apps/x/tests/unit/doc_test.cpp"
level = "integration"
plane = "behavior"
adapter = "native-integration"

[[target]]
id = "x/package/p"
file = "src/apps/x/tests/unit/doc_test.cpp"
level = "package"
plane = "behavior"
adapter = "package"

[[target]]
id = "x/session/s"
file = "src/apps/x/tests/component/tst_ui.qml"
level = "session"
plane = "behavior"
adapter = "session"
'''
        self.write("src/apps/x/module.toml", text)
        _, _, _, errors = self.validate()
        self.assertTrue(any("integration requires modules" in e for e in errors), errors)
        self.assertTrue(any("package requires scenario" in e for e in errors), errors)
        self.assertTrue(any("session requires vm_profile" in e for e in errors), errors)

    def test_uses_unknown_and_cycle(self):
        self.write("src/apps/x/module.toml", MOD_X.replace('uses = ["y"]', 'uses = ["nope"]'))
        self.assertErr("unknown uses module")
        self.setUp_clean_uses()
        self.write("src/apps/x/module.toml", MOD_X.replace('uses = ["y"]', 'uses = ["y"]'))
        self.write("src/lib/y/module.toml", MOD_Y.replace('uses = []', 'uses = ["x"]'))
        self.assertErr("module uses cycle")

    def setUp_clean_uses(self):
        self.write("src/apps/x/module.toml", MOD_X)
        self.write("src/lib/y/module.toml", MOD_Y)

    def test_build_validation(self):
        text = MOD_X.replace('output_env = { VB_X_UNIT_BIN = "tests/x-unit" }',
                             'output_env = { VB_X_UNIT_BIN = "tests/not-produced" }')
        self.write("src/apps/x/module.toml", text)
        self.assertErr("not in produces")
        (self.root / "src/apps/x/Makefile").unlink()
        self.write("src/apps/x/module.toml", MOD_X)
        self.assertErr("build.component has no Makefile")

    def test_data_loader_and_overlap(self):
        text = MOD_X.replace('loader = "x:loadSchema"', 'loader = "nope:load"')
        self.write("src/apps/x/module.toml", text)
        self.assertErr("loader module 'nope' unknown")

    def test_retirement_reuse_and_entry_validation(self):
        ret = '''schema = 1
[[retired]]
kind = "target"
id = "x/unit/doc"
owner = "test-governance"
reason = "replaced"
successors = ["x/unit/new"]
removed_at = 2026-12-01
'''
        self.write("tests/retirement.toml", ret)
        self.assertErr("retired and cannot be reused")
        bad = ret.replace('successors = ["x/unit/new"]', 'successors = []')
        self.write("tests/retirement.toml", bad)
        self.assertErr("empty successors requires no_successor_reason")

    def test_target_env_forbidden(self):
        text = MOD_X.replace(
            'deadline_s = 240',
            'deadline_s = 240\nenv = { PATH = "/tmp" }',
        )
        self.write("src/apps/x/module.toml", text)
        self.assertErr("forbidden env key 'PATH'")

    def test_manifest_paths_reject_escape(self):
        self.write("src/apps/x/module.toml", MOD_X.replace('root = "src/apps/x"',
                                                             'root = "../outside"'))
        self.assertErr("invalid root")

    def test_cross_module_role_overlap_rejected(self):
        text = MOD_X.replace(
            'source = ["src/apps/x/src/**", "src/apps/x/qml/**"]',
            'source = ["src/apps/x/src/**", "src/apps/x/qml/**", "src/lib/y/src/y.cpp"]',
        )
        self.write("src/apps/x/module.toml", text)
        self.assertErr("cross-module role overlap")

    def test_produces_overlap_and_glob_output_env(self):
        text = MOD_X.replace(
            'produces = ["bin/vb-app-x", "tests/x-unit"]',
            'produces = ["bin/vb-app-x", "tests/x-unit", "src/lib/y/src/y.cpp"]',
        )
        self.write("src/apps/x/module.toml", text)
        self.assertErr("overlaps y source/data")
        text = MOD_X.replace(
            'produces = ["bin/vb-app-x", "tests/x-unit"]',
            'produces = ["bin/vb-app-x", "tests/x-unit-*"]',
        ).replace('output_env = { VB_X_UNIT_BIN = "tests/x-unit" }',
                  'output_env = { VB_X_UNIT_BIN = "tests/x-unit-1" }')
        self.write("src/apps/x/module.toml", text)
        _, _, _, errors = self.validate()
        self.assertEqual(errors, [])

    def test_cmake_builder_validation(self):
        self.write("src/apps/x/CMakeLists.txt", "project(x)\n")
        text = MOD_X.replace('builder = "make"', 'builder = "cmake"')
        text = text.replace(
            'make_targets = ["all", "@BUILD@/tests/x-unit"]\n', '')
        self.write("src/apps/x/module.toml", text)
        _, _, _, errors = self.validate()
        self.assertEqual(errors, [])
        text_bad = MOD_X.replace('builder = "make"', 'builder = "cmake"')
        self.write("src/apps/x/module.toml", text_bad)
        self.assertErr("make_targets/make_vars are invalid with builder cmake")
        self.write("src/apps/x/CMakeLists.txt", "project(x)\n")
        (self.root / "src/apps/x/CMakeLists.txt").unlink()
        self.write("src/apps/x/module.toml", text)
        self.assertErr("build.component has no CMakeLists.txt")

    def test_data_loader_requires_uses(self):
        text = MOD_X.replace('loader = "x:loadSchema"', 'loader = "y:loadSchema"').replace(
            'uses = ["y"]', 'uses = []')
        self.write("src/apps/x/module.toml", text)
        self.assertErr("loader module 'y' not in uses")

    def test_moved_target_lineage_and_reuse(self):
        moved = '''schema = 1
[[moved]]
kind = "target"
from = "x/unit/old"
to = ["x/unit/doc"]
owner = "test-governance"
reason = "renamed"
moved_at = 2026-12-01
'''
        self.write("tests/retirement.toml", moved)
        _, _, _, errors = self.validate()
        self.assertEqual(errors, [])
        reused = MOD_X + '''
[[target]]
id = "x/unit/old"
file = "src/apps/x/tests/unit/doc_test.cpp"
level = "unit"
plane = "behavior"
adapter = "native-unit"
'''
        self.write("src/apps/x/module.toml", reused)
        self.assertErr("was moved and cannot be reused")

    def test_moved_module_source_must_be_gone(self):
        moved = '''schema = 1
[[moved]]
kind = "module"
from = "x"
to = ["y"]
owner = "test-governance"
reason = "renamed"
moved_at = 2026-12-01
'''
        self.write("tests/retirement.toml", moved)
        self.assertErr("moved module still exists")

    def test_numeric_nonfinite_rejected(self):
        for value in ("inf", "nan", "1e999"):
            self.write("src/apps/x/module.toml",
                       MOD_X.replace("deadline_s = 240", f"deadline_s = {value}"))
            self.assertErr("deadline_s must be a positive number")

    def test_api_glob_matching_no_files_rejected(self):
        self.write("src/apps/x/module.toml",
                   MOD_X.replace('api = ["src/apps/x/qml/X.qml"]',
                                 'api = ["src/apps/x/qml/Missing.qml"]'))
        self.assertErr("matches no tracked files")

    def test_unclaimed_scannable_file_rejected(self):
        self.write("src/apps/x/src/secret.cpp", "#include <x>\n")
        self.write("src/apps/x/module.toml", MOD_X.replace(
            'source = ["src/apps/x/src/**", "src/apps/x/qml/**"]',
            'source = ["src/apps/x/src/main.cpp", "src/apps/x/qml/**"]'))
        self.assertErr("not claimed by any role")

    def test_chained_moved_module_and_target_validate(self):
        moved = '''schema = 1
[[moved]]
kind = "module"
from = "w"
to = ["q"]
owner = "test-governance"
reason = "rename"
moved_at = 2026-12-01
[[moved]]
kind = "module"
from = "q"
to = ["y"]
owner = "test-governance"
reason = "rename"
moved_at = 2026-12-01
[[moved]]
kind = "target"
from = "x/unit/old"
to = ["x/unit/mid"]
owner = "test-governance"
reason = "rename"
moved_at = 2026-12-01
[[moved]]
kind = "target"
from = "x/unit/mid"
to = ["x/unit/doc"]
owner = "test-governance"
reason = "rename"
moved_at = 2026-12-01
'''
        self.write("tests/retirement.toml", moved)
        _, _, _, errors = self.validate()
        self.assertEqual(errors, [])

    def test_produces_glob_glob_and_question_overlap_rejected(self):
        self.write("src/lib/y/Makefile", "all:\n\ttrue\n")
        y_build = MOD_Y + '''
[build]
builder = "make"
component = "src/lib/y"
produces = ["build/**/out"]
'''
        # glob-vs-glob: build/*/out and build/**/out share the build/ prefix
        self.write("src/lib/y/module.toml", y_build)
        self.write("src/apps/x/module.toml", MOD_X.replace(
            'produces = ["bin/vb-app-x", "tests/x-unit"]',
            'produces = ["bin/vb-app-x", "tests/x-unit", "build/*/out"]'))
        self.assertErr("build.produces overlap")
        # '?' glob vs literal it matches
        self.write("src/lib/y/module.toml", y_build.replace(
            'produces = ["build/**/out"]', 'produces = ["build/x-1"]'))
        self.write("src/apps/x/module.toml", MOD_X.replace(
            'produces = ["bin/vb-app-x", "tests/x-unit"]',
            'produces = ["bin/vb-app-x", "tests/x-unit", "build/x-?"]'))
        self.assertErr("build.produces overlap")
        # Same-prefix globs with disjoint literal final segments do not
        # collide: build/*/out vs build/*/other is fine.
        self.write("src/lib/y/module.toml", y_build.replace(
            'produces = ["build/**/out"]', 'produces = ["build/*/other"]'))
        self.write("src/apps/x/module.toml", MOD_X.replace(
            'produces = ["bin/vb-app-x", "tests/x-unit"]',
            'produces = ["bin/vb-app-x", "tests/x-unit", "build/*/out"]'))
        _, _, _, errors = self.validate()
        self.assertEqual(errors, [])

    def test_long_successor_chain_does_not_recurse(self):
        lines = ["schema = 1"]
        count = 1200
        for i in range(count):
            nxt = f"x/unit/old{i + 1}" if i + 1 < count else "x/unit/doc"
            lines.append(
                f'[[retired]]\nkind = "target"\nid = "x/unit/old{i}"\n'
                f'owner = "test-governance"\nreason = "replaced"\n'
                f'successors = ["{nxt}"]\nremoved_at = 2026-12-01\n')
        self.write("tests/retirement.toml", "\n".join(lines))
        _, _, _, errors = self.validate()
        self.assertEqual(errors, [])

    def test_manifest_discovery_requires_exact_module_toml_name(self):
        self.write("src/apps/x/evilmodule.toml", "not = [valid\n")
        _, _, _, errors = self.validate()
        self.assertEqual(errors, [])


if __name__ == "__main__":
    unittest.main()
