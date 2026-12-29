#!/usr/bin/env python3
"""Legacy catalog compatibility adapter for migrated policy checks.

Legacy tests/shell/catalog.toml entries still point at
``tests/shell/suites/architecture/*-test.py`` during migration. Those files
become thin wrappers calling this adapter, which runs the named policy check
in the policy plane and mirrors its structured violations into the legacy TSV
assertion contract (status/section/label/detail, exit 0/1).

The adapter itself never reads product source text: all source inspection
happens inside tools/checks/policy.
"""
from __future__ import annotations

import argparse
import json
import sys
from pathlib import Path

POLICY_DIR = Path(__file__).resolve().parent
REPO = POLICY_DIR.parents[2]
sys.path.insert(0, str(REPO / "tests" / "shell" / "lib"))
sys.path.insert(0, str(POLICY_DIR))
from harness_py import Harness  # noqa: E402


def run_legacy(check_module: str, suite_name: str, description: str,
               argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=description)
    ap.add_argument("--root", default=str(REPO), help="repository root")
    args = ap.parse_args(argv)
    root = Path(args.root).resolve()
    mod = __import__(f"check_{check_module}", fromlist=["check"])
    rep = mod.check(root)
    t = Harness(suite_name, description)
    t.section("policy-plane check")
    for v in rep.violations:
        label = f"[{v.rule}] {v.file or '<repo>'}"
        t.no(label, v.detail or "policy violation")
    if not rep.violations:
        t.ok("no policy violations")
    for n in rep.notes:
        t.note(n)
    return t.summary()


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description="Run a policy check through the legacy TSV harness")
    ap.add_argument("--check", required=True, help="policy check module suffix (e.g. imports)")
    ap.add_argument("--name", required=True, help="legacy suite name")
    ap.add_argument("--description", default="")
    ap.add_argument("--root", default=str(REPO))
    args = ap.parse_args(argv)
    return run_legacy(args.check, args.name, args.description, ["--root", args.root])


if __name__ == "__main__":
    raise SystemExit(main())
