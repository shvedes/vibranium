#!/usr/bin/env python3
"""Wrapper for a native unit-test binary (text-editor / audio-settings).

Runs the prepared artifact's test binary, forwards its output to the
log, and translates its check summary plus any FAIL lines into the
runner's TSV assertion transport. A binary that prints no positive
check summary has demonstrated nothing and is a failure, never a pass.

Accounting: the wrapper writes structured internal counts to the
sidecar next to the TSV file (see runner/collector.py:
write_internal_counts) - the binary's own check/failure totals as
internal_checks/internal_failed, and the rows this wrapper emitted
purely to report them as wrapper_rows, so the collector never
double-counts. Counts are never scraped back out of detail text.
"""
import argparse
import os
import re
import subprocess
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from runner.collector import write_internal_counts  # noqa: E402

SUMMARY_RE = re.compile(
    r"^\s*(\d+)\s+checks?,\s*(\d+)\s+(?:failed|failures?)\s*$", re.IGNORECASE)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--bin-env", required=True)
    ap.add_argument("--label", default="native unit tests")
    a = ap.parse_args()
    binary = os.environ.get(a.bin_env, "")
    results = os.environ.get("SHELL_TEST_RESULTS", "")
    counts = {"wrapper_pass": 0, "wrapper_fail": 0}

    def emit(status, label, detail):
        if results:
            detail = (detail.replace("\t", " ").replace("\r", "\\r")
                      .replace("\n", "\\n")[:2000])
            with open(results, "a") as fh:
                fh.write(f"{status}\tsummary\t{label}\t{detail}\n")
            counts["wrapper_pass" if status == "PASS" else "wrapper_fail"] += 1

    def finish(code, checks=0, failed=0):
        if results:
            try:
                write_internal_counts(
                    results, kind="native", checks=checks, failed=failed,
                    skipped=0, wrapper_rows=counts["wrapper_pass"] + counts["wrapper_fail"],
                    wrapper_failed_rows=counts["wrapper_fail"])
            except OSError:
                pass
        return code

    if not binary or not os.path.isfile(binary):
        print(f"native unit binary not provided via {a.bin_env}: {binary!r}")
        emit("FAIL", a.label, f"binary missing: {binary!r}")
        return finish(1)
    proc = subprocess.run([binary], capture_output=True, text=True)
    sys.stdout.write(proc.stdout)
    sys.stderr.write(proc.stderr)

    checks = failed = None
    for line in proc.stdout.splitlines():
        match = SUMMARY_RE.match(line)
        if match:
            checks, failed = int(match.group(1)), int(match.group(2))
    fail_lines = [ln for ln in proc.stdout.splitlines() if ln.startswith("FAIL")]
    for line in fail_lines[:50]:
        emit("FAIL", f"{a.label}: {line[:120]}", line)

    if failed:
        emit("FAIL", a.label, f"{checks} checks, {failed} failed")
        return finish(1, checks, failed)
    if proc.returncode != 0:
        emit("FAIL", a.label,
             f"binary exited {proc.returncode}"
             + (f" with {checks} checks, {failed} failed" if checks is not None else ""))
        return finish(proc.returncode, checks or 0, failed or 0)
    if checks is None or checks == 0:
        emit("FAIL", a.label,
             "binary exited 0 without a positive '<n> checks, <m> failed' summary")
        return finish(1, checks or 0, failed or 0)
    emit("PASS", a.label, f"{checks} checks, {failed} failed")
    return finish(0, checks, failed)


if __name__ == "__main__":
    sys.exit(main())
