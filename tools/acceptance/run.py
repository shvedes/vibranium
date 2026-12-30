#!/usr/bin/env python3
"""Single runnable entry command for the v5 acceptance harness.

    python3 tools/acceptance/run.py

Runs every acceptance test module with concise PASS/FAIL reporting, then prints
a compact list of documented deviations (known gaps) found by the adversarial
tests. Exit 0 when all acceptance tests pass, 1 otherwise.

Standard library only.
"""
from __future__ import annotations

import argparse
import io
import sys
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))

from tests import test_04_adversarial  # noqa: E402


class ConciseResult(unittest.TextTestResult):
    def __init__(self, stream, descriptions, verbosity, *, quiet=False):
        super().__init__(stream, descriptions, verbosity)
        self.quiet = quiet
        self.lines: list[tuple[str, str]] = []
        self._current = ""

    def startTest(self, test):
        super().startTest(test)
        self._current = test.id().replace("tests.", "", 1)

    def addSuccess(self, test):
        super().addSuccess(test)
        self.lines.append(("PASS", self._current))
        if not self.quiet:
            self.stream.write(f"PASS  {self._current}\n")

    def addFailure(self, test, err):
        super().addFailure(test, err)
        self.lines.append(("FAIL", self._current))
        if not self.quiet:
            self.stream.write(f"FAIL  {self._current}\n")

    def addError(self, test, err):
        super().addError(test, err)
        self.lines.append(("ERROR", self._current))
        if not self.quiet:
            self.stream.write(f"ERROR {self._current}\n")

    def addSkip(self, test, reason):
        super().addSkip(test, reason)
        self.lines.append(("SKIP", self._current))
        if not self.quiet:
            self.stream.write(f"SKIP  {self._current}\n")


class ConciseRunner(unittest.TextTestRunner):
    resultclass = ConciseResult

    def __init__(self, *, quiet=False, **kwargs):
        self.quiet = quiet
        super().__init__(**kwargs)

    def _makeResult(self):
        return self.resultclass(self.stream, self.descriptions, self.verbosity,
                                quiet=self.quiet)


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description="Run proposal-v5 acceptance tests")
    ap.add_argument("--quiet", action="store_true", help="print only summary and gaps")
    ap.add_argument("--list-gaps", action="store_true",
                    help="print documented tool deviations and exit 0")
    ap.add_argument("--pattern", default="test_*.py", help="unittest discovery pattern")
    args = ap.parse_args(argv)

    if args.list_gaps:
        for gap in test_04_adversarial.GAPS:
            print(f"{gap['id']} [{gap['tool']}] {gap['spec']}: {gap['behavior']}")
        return 0

    loader = unittest.TestLoader()
    suite = loader.discover(str(HERE / "tests"), top_level_dir=str(HERE),
                            pattern=args.pattern)
    buffer = io.StringIO()
    runner = ConciseRunner(stream=buffer, verbosity=0, quiet=args.quiet)
    result = runner.run(suite)

    passed = sum(1 for status, _ in result.lines if status == "PASS")
    failed = [(status, name) for status, name in result.lines if status in ("FAIL", "ERROR")]
    total = len(result.lines)
    print(f"acceptance: {passed}/{total} passed, {len(failed)} failed")
    for status, name in failed:
        print(f"  {status} {name}")
    if failed:
        print("--- failure details ---")
        for test, tb in result.failures + result.errors:
            print(f"{test.id()}:\n{tb.rstrip()}\n")
    print(f"documented tool gaps: {len(test_04_adversarial.GAPS)} (use --list-gaps)")
    return 0 if not failed else 1


if __name__ == "__main__":
    raise SystemExit(main())
