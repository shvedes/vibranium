#!/usr/bin/env python3
import os
import pathlib
import runpy

_orig = pathlib.Path(__file__).resolve()
_repo = _orig.parents[4]
os.environ.setdefault("VB_LEGACY_SUITE_DIR", str(_repo / "tests/shell/suites/static"))
os.environ.setdefault("VB_LEGACY_SUITE_FILE", str(_repo / "tests/shell/suites/static/themes-test.py"))
os.environ.setdefault("VB_REPO_ROOT", str(_repo))
_impl = _repo / "tools/checks/policy/legacy-suites/static/themes.py"
runpy.run_path(str(_impl), run_name="__main__")
