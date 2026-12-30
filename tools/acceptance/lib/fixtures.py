"""Synthetic repository scaffold compatible with tools/test-runner/manifest.py.

Builds a minimal git-tracked repo that satisfies both the ownership partition
(tools/test-runner/ownership.py) and the strict manifest schema
(tools/test-runner/manifest.py), including governance, two modules with
uses/data/build/targets, a retirement ledger, and a global bucket file.
"""
from __future__ import annotations

import subprocess
from pathlib import Path

from .helpers import Scratch, run_cli

TOOLS = Path(__file__).resolve().parents[2]

GOVERNANCE = '''schema = 1
maintainers = ["@acceptance-maintainer", "@acceptance-reviewer"]

[owners]
"app/alpha" = "@acceptance-maintainer"
"lib/beta" = "@acceptance-reviewer"
"test-governance" = "@acceptance-reviewer"
"test-infrastructure" = "@acceptance-maintainer"
"bucket/root-files" = "@acceptance-maintainer"
"bucket/ci" = "@acceptance-maintainer"
"bucket/test-infrastructure" = "@acceptance-maintainer"
'''

RETIREMENT = '''schema = 1

[[retired]]
kind = "target"
id = "alpha/unit/legacy-removed"
owner = "test-governance"
reason = "superseded by alpha/unit/main"
successors = ["alpha/unit/main"]
removed_at = 2026-01-15

[[retired]]
kind = "case"
id = "alpha/legacy-case"
owner = "test-governance"
reason = "retired with legacy harness"
successors = []
no_successor_reason = "no longer part of the product surface"
removed_at = 2026-02-01
'''

MODULE_ALPHA = '''schema = 1
id = "alpha"
kind = "app"
root = "src/apps/alpha"
summary = "Synthetic alpha application"
owner = "app/alpha"
api = ["src/apps/alpha/qml/Alpha.qml"]
uses = ["beta"]
source = ["src/apps/alpha/src/**", "src/apps/alpha/qml/**"]
tests = ["src/apps/alpha/tests/unit", "src/apps/alpha/tests/component", "src/apps/alpha/tests/policy"]
fixtures = ["src/apps/alpha/tests/fixtures"]

[[data]]
id = "alpha-schema"
paths = ["src/apps/alpha/share/schema.json"]
loader = "alpha:loadSchema"
allowed_args = ["--strict"]

[build]
builder = "make"
component = "src/apps/alpha"
env_var = "VIBRANIUM_ALPHA_BACKEND"
produces = ["bin/vb-app-alpha", "tests/alpha-unit"]
make_targets = ["all", "@BUILD@/tests/alpha-unit"]
output_env = { VB_ALPHA_UNIT_BIN = "tests/alpha-unit" }

[[target]]
id = "alpha/unit/main"
file = "src/apps/alpha/tests/unit/main_test.cpp"
level = "unit"
plane = "behavior"
adapter = "native-unit"
artifacts = ["alpha"]
args = ["--bin-env", "VB_ALPHA_UNIT_BIN"]
deadline_s = 60

[[target]]
id = "alpha/component/surface"
file = "src/apps/alpha/tests/component/tst_surface.qml"
level = "component"
plane = "behavior"
adapter = "qml-component"
deadline_s = 240

[[target]]
id = "alpha/policy/inventory"
file = "src/apps/alpha/tests/policy/check_alpha.py"
level = "policy"
plane = "policy"
adapter = "policy"
scope = ["src/apps/alpha/**"]
non_vacuity = "src/apps/alpha/tests/fixtures/sample.txt"
'''

MODULE_BETA = '''schema = 1
id = "beta"
kind = "lib"
root = "src/lib/beta"
summary = "Synthetic beta library"
owner = "lib/beta"
api = ["src/lib/beta/src/beta.h"]
uses = []
source = ["src/lib/beta/src/**"]
tests = ["src/lib/beta/tests/unit"]

[[target]]
id = "beta/unit/core"
file = "src/lib/beta/tests/unit/core_test.cpp"
level = "unit"
plane = "behavior"
adapter = "native-unit"
'''


class SyntheticRepo(Scratch):
    """A git-tracked synthetic repo with deterministic manifest layout."""

    def __init__(self) -> None:
        super().__init__(prefix="vb-acceptance-repo-")
        subprocess.run(["git", "-C", str(self.root), "init", "-q"],
                       check=True, capture_output=True)
        self.write("governance.toml", GOVERNANCE)
        self.write("tests/retirement.toml", RETIREMENT)
        self.write(".github/CODEOWNERS", "")
        self.write("ci/placeholder.txt", "ci bucket owner exercise\n")
        self.write("src/apps/alpha/module.toml", MODULE_ALPHA)
        self.write("src/apps/alpha/src/main.cpp", "int main() { return 0; }\n")
        self.write("src/apps/alpha/qml/Alpha.qml", "import QtQuick\nItem {}\n")
        self.write("src/apps/alpha/share/schema.json", '{"schema": 1}\n')
        self.write("src/apps/alpha/Makefile", "all:\n\t@true\n")
        self.write("src/apps/alpha/tests/unit/main_test.cpp", "// test\n")
        self.write("src/apps/alpha/tests/component/tst_surface.qml", "import QtQuick\nItem {}\n")
        self.write("src/apps/alpha/tests/policy/check_alpha.py", "raise SystemExit(0)\n")
        self.write("src/apps/alpha/tests/fixtures/sample.txt", "fixture\n")
        self.write("src/lib/beta/module.toml", MODULE_BETA)
        self.write("src/lib/beta/src/beta.h", "#pragma once\n")
        self.write("src/lib/beta/tests/unit/core_test.cpp", "// test\n")
        self.restage()

    def restage(self) -> None:
        """Stage working-tree changes so `git ls-files` sees them."""
        subprocess.run(["git", "-C", str(self.root), "add", "-A"],
                       check=True, capture_output=True)

    def link_tooling(self) -> None:
        """Symlink the real tools/test-runner into the synthetic repo for CLIs."""
        target = TOOLS / "test-runner"
        link = self.root / "tools/test-runner"
        link.parent.mkdir(parents=True, exist_ok=True)
        if not link.exists() and not link.is_symlink():
            link.symlink_to(target, target_is_directory=True)
        self.restage()

    def manifest_cli(self, *args: str) -> subprocess.CompletedProcess[str]:
        """Run manifest.py against this synthetic repo (subprocess/CLI)."""
        return run_cli([TOOLS / "test-runner/manifest.py", "--root", self.root, *args])

    def write_and_stage(self, rel: str, content: str) -> Path:
        p = self.write(rel, content)
        self.restage()
        return p
