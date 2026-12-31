"""Shared wrapper for bash-contract and python-contract existing suites."""
from __future__ import annotations

import argparse
import json
import os
import sys
import tempfile
from pathlib import Path

HERE = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(HERE))
from adapters import protocol  # noqa: E402
from adapters.contract import base  # noqa: E402


def add_args(ap: argparse.ArgumentParser, *, runner: str, adapter: str):
    protocol.add_common_args(ap)
    ap.add_argument("--runner", default=runner,
                    help="interpreter for the suite (bash/python3)")
    ap.add_argument("--case-manifest", default="",
                    help="static case manifest JSON/text for --list (no execution)")
    ap.add_argument("--suite-arg", action="append", default=[],
                    help="extra argument forwarded to the suite (repeatable)")
    return ap


def main(argv=None, *, adapter: str, default_runner: str) -> int:
    ap = add_args(argparse.ArgumentParser(description=f"{adapter} adapter"),
                  runner=default_runner, adapter=adapter)
    args = ap.parse_args(argv)
    if not args.file:
        print(f"{adapter} requires --file", file=sys.stderr)
        return 2
    entry = base.resolve_entry(args.file)
    if not entry.is_file():
        print(f"{adapter}: suite file not found: {entry}", file=sys.stderr)
        return 2
    try:
        tsv, expected = protocol.resolve_args(args)
    except (ValueError, OSError, json.JSONDecodeError) as exc:
        print(f"{adapter} config error: {exc}", file=sys.stderr)
        return 2

    if args.list:
        try:
            if args.case_manifest:
                cases = base.static_case_manifest(args.case_manifest)
            else:
                # Discovery via the suite's own --list protocol; no test
                # assertions execute in this mode.
                fd, probe_tsv = tempfile.mkstemp(prefix="vb-discovery-", suffix=".tsv")
                os.close(fd)
                env = base.child_env(probe_tsv, {"VB_ADAPTER_DISCOVERY": "1"})
                out, err, rc, to = base.run_child(
                    [args.runner, str(entry), "--list"] + args.suite_arg,
                    env=env, cwd=base.private_cwd(), timeout=args.timeout)
                if err:
                    sys.stderr.write(err)
                if rc != 0 or to:
                    print(f"{adapter}: --list failed (exit {rc}): {err.strip()}",
                          file=sys.stderr)
                    return 2
                cases = base.parse_discovery_output(out)
                executed_rows = os.path.getsize(probe_tsv) > 0
                os.unlink(probe_tsv)
                # Legacy suites ignore --list and run their assertions into
                # SHELL_TEST_RESULTS instead. Never mistake that for discovery.
                if not cases or executed_rows:
                    print(f"{adapter}: --list failed: suite does not support "
                          "case discovery (no case ids emitted)", file=sys.stderr)
                    return 2
            protocol.emit_list(adapter, args.target_id, cases)
        except (OSError, ValueError, json.JSONDecodeError) as exc:
            print(f"{adapter}: discovery failed: {exc}", file=sys.stderr)
            return 2
        return 0

    fd, child_tsv = tempfile.mkstemp(prefix=f"vb-{adapter}-", suffix=".tsv")
    os.close(fd)
    try:
        env = base.child_env(child_tsv)
        out, err, rc, timed_out = base.run_child(
            [args.runner, str(entry)] + args.suite_arg,
            env=env, cwd=base.private_cwd(), timeout=args.timeout)
        base.forward_output(out, err)
        rows, malformed = protocol.parse_tsv(child_tsv)
        writer = protocol.ResultWriter(
            adapter=adapter, target_id=args.target_id, tsv_path=tsv,
            manifest_path=args.result_manifest, expected_cases=expected)
        seen_cases: list[str] = []
        fail_rows = blocked_rows = 0
        for row in rows:
            cid = base.case_id(row["case"], row["label"])
            if cid not in seen_cases:
                seen_cases.append(cid)
            writer.add_case(cid)
            writer.record(row["status"], row["label"], row["detail"], case=cid)
            if row["status"] == "FAIL":
                fail_rows += 1
            elif row["status"] == "BLOCKED":
                blocked_rows += 1
        sidecar = base.copy_internal_sidecar(child_tsv, writer)
        status = base.status_from_exit(rc, timed_out=timed_out,
                                       blocked_rows=blocked_rows, fail_rows=fail_rows)
        reason = ""
        if malformed:
            status = "ERROR"
            reason = "; ".join(malformed[:5])
        elif timed_out:
            reason = f"exceeded deadline ({args.timeout}s)"
        elif rc != 0 and status == "FAIL" and not fail_rows and not blocked_rows:
            reason = f"suite exited {rc} with no recorded failure"
        return writer.finish(
            status=status, reason=reason, emitted_cases=seen_cases,
            extra={"entry": str(entry), "exit_code": rc,
                   "internal_sidecar_forwarded": sidecar})
    finally:
        for p in (child_tsv, child_tsv + ".internal.json"):
            try:
                os.unlink(p)
            except OSError:
                # Best-effort removal of private scratch files.
                pass
