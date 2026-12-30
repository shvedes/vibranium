#!/usr/bin/env python3
"""native-unit / native-contract adapter wrapper.

Invokes a declared executable (from ``--bin-env`` or ``--file``), captures
its exit code and stdout, and emits standardized TSV/KV/manifest results.
Supports the existing ``<n> checks, <m> failed`` native summary convention
and TAP ``ok/not ok`` case lines. A binary that exits 0 without a positive
check summary demonstrates nothing and fails closed.

Internal counts sidecar semantics: the binary's own checks/failures are
reported via ``write_internal_counts`` as ``internal_checks``/
``internal_failed``; the summary rows this wrapper emits are declared as
``wrapper_rows`` so the collector's
``assertions - wrapper_rows + internal_checks`` never double-counts.
"""
from __future__ import annotations

import argparse
import json
import os
import re
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent))
from adapters import protocol  # noqa: E402
from adapters.contract import base  # noqa: E402

SUMMARY_RE = re.compile(
    r"^\s*(\d+)\s+checks?,\s*(\d+)\s+(?:failed|failures?)\s*$", re.IGNORECASE)
TAP_OK = re.compile(r"^ok\s+(\d+)(?:\s*-\s*(.*))?$", re.IGNORECASE)
TAP_NO = re.compile(r"^not\s+ok\s+(\d+)(?:\s*-\s*(.*))?$", re.IGNORECASE)
TAP_PLAN = re.compile(r"^1\.\.(\d+)\s*$")

LIST_FLAGS = ("--list", "--gtest_list_tests", "--list-tests")


def parse_gtest_list(text: str) -> list[str]:
    cases: list[str] = []
    suite = ""
    for raw in text.splitlines():
        line = raw.rstrip()
        if not line:
            continue
        if not line.startswith(" "):
            suite = line.rstrip(".")
            continue
        name = line.strip()
        if line.strip().startswith("#"):
            continue
        cases.append(f"{suite}.{name}" if suite else name)
    return cases


def discover_cases(binary: str, *, env: dict, cwd: str, timeout: float) -> list[str]:
    """Enumerate cases inside the declared binary only; fail closed."""
    errors = []
    for flag in LIST_FLAGS:
        out, err, rc, timed_out = base.run_child(
            [binary, flag], env=env, cwd=cwd, timeout=timeout)
        if timed_out:
            errors.append(f"{flag}: timed out")
            continue
        if rc != 0:
            errors.append(f"{flag}: exit {rc}")
            continue
        text = out.strip()
        if not text:
            continue
        if flag == "--gtest_list_tests":
            cases = parse_gtest_list(text)
        else:
            try:
                cases = base.parse_discovery_output(text)
            except (ValueError, json.JSONDecodeError):
                cases = [ln.strip() for ln in text.splitlines() if ln.strip()]
        if cases:
            try:
                return protocol.validate_case_ids(cases)
            except ValueError as exc:
                errors.append(f"{flag}: {exc}")
                continue
    raise RuntimeError("native binary does not support case discovery (" +
                       "; ".join(errors) + ")")


def parse_tap(lines: list[str]) -> tuple[list[tuple[str, str, str]], int | None]:
    """Return ([(status, case, label), ...], plan_count)."""
    rows = []
    plan = None
    for line in lines:
        m = TAP_PLAN.match(line.strip())
        if m:
            plan = int(m.group(1))
            continue
        m = TAP_OK.match(line.strip())
        if m:
            rows.append(("PASS", m.group(1), m.group(2) or f"tap/{m.group(1)}"))
            continue
        m = TAP_NO.match(line.strip())
        if m:
            rows.append(("FAIL", m.group(1), m.group(2) or f"tap/{m.group(1)}"))
    return rows, plan


def build_parser():
    ap = argparse.ArgumentParser(description="native-unit adapter wrapper")
    protocol.add_common_args(ap)
    ap.add_argument("--bin-env", default="", metavar="ENV",
                    help="environment variable holding the declared binary path")
    ap.add_argument("--case-manifest", default="",
                    help="static case manifest JSON/text for --list (no execution)")
    ap.add_argument("--label", default="native unit tests")
    return ap


def main(argv=None):
    ap = build_parser()
    args = ap.parse_args(argv)
    binary = os.environ.get(args.bin_env, "") if args.bin_env else args.file
    if not binary:
        print("native-unit requires --bin-env or --file", file=sys.stderr)
        return 2
    entry = base.resolve_entry(binary)
    if not entry.is_file():
        print(f"native-unit: binary not found: {entry}", file=sys.stderr)
        return 2
    try:
        tsv, expected = protocol.resolve_args(args)
    except (ValueError, OSError, json.JSONDecodeError) as exc:
        print(f"native-unit config error: {exc}", file=sys.stderr)
        return 2

    env = base.child_env(tsv)
    cwd = base.private_cwd()
    if args.list:
        try:
            cases = (base.static_case_manifest(args.case_manifest)
                     if args.case_manifest
                     else discover_cases(str(entry), env=env, cwd=cwd,
                                         timeout=args.timeout))
            protocol.emit_list("native-unit", args.target_id, cases)
        except (OSError, ValueError, RuntimeError, json.JSONDecodeError) as exc:
            print(f"native-unit: discovery failed: {exc}", file=sys.stderr)
            return 2
        return 0

    writer = protocol.ResultWriter(
        adapter="native-unit", target_id=args.target_id, tsv_path=tsv,
        manifest_path=args.result_manifest, expected_cases=expected)
    out, err, rc, timed_out = base.run_child(
        [str(entry)], env=env, cwd=cwd, timeout=args.timeout)
    base.forward_output(out, err)
    lines = out.splitlines()

    checks = failed = skipped = None
    for line in lines:
        m = SUMMARY_RE.match(line)
        if m:
            checks, failed = int(m.group(1)), int(m.group(2))
    tap_rows, tap_plan = parse_tap(lines)

    emitted_cases: list[str] = []
    emitted_fail = 0
    if tap_rows:
        for status, case_num, label in tap_rows:
            cid = base.case_id(label, case_num)
            if cid not in emitted_cases:
                emitted_cases.append(cid)
            writer.add_case(cid)
            writer.record(status, label, "", case=cid)
            if status == "FAIL":
                emitted_fail += 1
        if tap_plan is not None:
            skipped = max(0, tap_plan - len(tap_rows))
        if checks is None:
            checks = len(tap_rows)
        if failed is None:
            failed = emitted_fail
    else:
        for line in [ln for ln in lines if ln.startswith("FAIL")][:50]:
            writer.record("FAIL", f"{args.label}: {line[:120]}", line,
                          case=args.label)
            emitted_fail += 1
            if args.label not in emitted_cases:
                emitted_cases.append(args.label)
                writer.add_case(args.label)

    if timed_out or rc == 124:
        status, reason = "TIMEOUT", f"binary exceeded deadline ({args.timeout}s)"
    elif failed:
        status, reason = "FAIL", f"{checks} checks, {failed} failed"
        if not tap_rows and not emitted_fail:
            writer.record("FAIL", args.label, reason, case=args.label)
            emitted_fail += 1
            emitted_cases.append(args.label)
            writer.add_case(args.label)
    elif rc != 0:
        status, reason = "FAIL", (f"binary exited {rc}"
                                  + (f" with {checks} checks" if checks is not None else ""))
        writer.record("FAIL", args.label, reason, case=args.label)
        emitted_fail += 1
        emitted_cases.append(args.label)
        writer.add_case(args.label)
    elif checks is None or checks == 0:
        status, reason = "FAIL", ("binary exited 0 without a positive "
                                  "'<n> checks, <m> failed' summary or TAP results")
        writer.record("FAIL", args.label, reason, case=args.label)
        emitted_fail += 1
        emitted_cases.append(args.label)
        writer.add_case(args.label)
    else:
        status, reason = "OK", ""
        writer.record("PASS", args.label, f"{checks} checks, {failed} failed",
                      case=args.label)
        emitted_cases.append(args.label)
        writer.add_case(args.label)

    rows = writer.rows
    writer.write_internal_counts(
        kind="native", checks=checks or 0, failed=failed or 0,
        skipped=skipped or 0, wrapper_rows=len(rows),
        wrapper_failed_rows=sum(1 for r in rows if r["status"] == "FAIL"))
    return writer.finish(status=status, reason=reason, emitted_cases=emitted_cases,
                         extra={"entry": str(entry), "exit_code": rc,
                                "summary_checks": checks, "summary_failed": failed})


if __name__ == "__main__":
    sys.exit(main())
