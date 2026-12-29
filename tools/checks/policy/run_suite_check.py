#!/usr/bin/env python3
"""Run a converted legacy shell suite as a named policy check.

The suite keeps its assertion implementation under
``tools/checks/policy/legacy-suites``; this adapter supplies the repo-root
environment, captures the TSV assertion transport in private scratch, and
mirrors each failure into the structured ``VB_POLICY_VIOLATION`` protocol.
"""
from __future__ import annotations

import argparse
import json
import os
import subprocess
import sys
import tempfile
from pathlib import Path

REPO = Path(__file__).resolve().parents[3]


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--suite", required=True, help="suite script relative to repo")
    ap.add_argument("--name", required=True, help="registered check id")
    args = ap.parse_args(argv)
    root = REPO
    suite = (root / args.suite).resolve()
    if not suite.is_file():
        print("VB_POLICY_VIOLATION " + json.dumps({
            "check": args.name, "rule": "suite-missing",
            "file": args.suite, "detail": "converted policy suite is missing",
        }, sort_keys=True))
        return 1
    fd, results = tempfile.mkstemp(prefix="vb-policy-suite.", dir=os.environ.get("TMPDIR", "/tmp"))
    os.close(fd)
    try:
        env = dict(os.environ)
        env.update({
            "VB_REPO_ROOT": str(root),
            "TESTS_SHELL_DIR": str(root / "tests" / "shell"),
            "SHELL_TEST_RESULTS": results,
            "VB_LEGACY_SUITE_DIR": str(root / "tests" / "shell" / "suites" / "static"),
        })
        proc = subprocess.run(["bash", str(suite)], cwd=str(root), env=env,
                              stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                              text=True, errors="replace", timeout=300)
        failures = []
        for line in Path(results).read_text(encoding="utf-8", errors="replace").splitlines():
            parts = line.split("\t")
            if len(parts) >= 3 and parts[0] == "FAIL":
                label = parts[2]
                detail = parts[3] if len(parts) > 3 else ""
                failures.append((label, detail))
        if proc.returncode != 0 and not failures:
            failures.append(("suite exited " + str(proc.returncode),
                             proc.stdout.strip().splitlines()[-1] if proc.stdout.strip() else ""))
        for label, detail in failures:
            print("VB_POLICY_VIOLATION " + json.dumps({
                "check": args.name,
                "rule": "policy-suite-assertion",
                "file": args.suite,
                "detail": (label + (": " + detail if detail else ""))[:500],
            }, sort_keys=True))
        return 0 if not failures else 1
    except subprocess.TimeoutExpired:
        print("VB_POLICY_VIOLATION " + json.dumps({
            "check": args.name, "rule": "policy-suite-timeout",
            "file": args.suite, "detail": "converted policy suite timed out",
        }, sort_keys=True))
        return 1
    finally:
        try:
            os.unlink(results)
        except OSError:
            pass


if __name__ == "__main__":
    raise SystemExit(main())
