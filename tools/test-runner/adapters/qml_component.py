#!/usr/bin/env python3
"""qml-component adapter wrapper (proposal-v5 §4.1).

Delegates execution to ``tools/test-runner/qml-adapter.sh`` driving the
``qml-host`` C++ host (or a declared stand-in for unit tests). It emits the
standard adapter TSV/KV/JSON result rows, verifies expected case ids and the
final ``##DONE##`` host marker, and **fails closed** (BLOCK/ERROR, never
OK or SKIP) when the adapter script or host executable is missing.
"""
from __future__ import annotations

import argparse
import json
import os
import sys
import tempfile
from pathlib import Path

HERE = Path(__file__).resolve().parent
RUNNER_DIR = HERE.parent
sys.path.insert(0, str(RUNNER_DIR))
from adapters import protocol  # noqa: E402
from adapters.contract import base  # noqa: E402

DEFAULT_ADAPTER = RUNNER_DIR / "qml-adapter.sh"
DEFAULT_HOST = RUNNER_DIR / "qml-host"


def _find_default(name: str, override: str, fallback: Path) -> str:
    if override:
        return str(base.resolve_entry(override))
    env = os.environ.get("VB_REPO_ROOT")
    if env:
        candidate = Path(env) / "tools" / "test-runner" / name
        if candidate.exists():
            return str(candidate.resolve())
    return str(fallback)


def build_parser():
    ap = argparse.ArgumentParser(description="qml-component adapter wrapper")
    protocol.add_common_args(ap)
    ap.add_argument("--qml-adapter", default="",
                    help="path to qml-adapter.sh (default: tools/test-runner/qml-adapter.sh)")
    ap.add_argument("--qml-host", default=os.environ.get("VB_QML_HOST", ""),
                    help="path to qml-host executable (default: tools/test-runner/qml-host)")
    ap.add_argument("--case-manifest", default="",
                    help="static case manifest JSON/text for --list (no execution)")
    return ap


def _blocked(writer: protocol.ResultWriter, reason: str) -> int:
    writer.record("BLOCKED", "qml-host unavailable", reason, case="qml-component/host")
    return writer.finish(status="BLOCK", reason=reason,
                         extra={"exit_code": 77})


def _host_argv(adapter: str, args, child_tsv: str) -> list[str]:
    argv = [adapter, "--file", args.file]
    if args.list:
        argv.append("--list")
    if args.expected_cases:
        for cid in args.expected_cases:
            argv += ["--expected-cases", cid]
    if args.qml_host:
        argv += ["--qml-host", args.qml_host]
    argv += ["--result-tsv", child_tsv]
    return argv


def main(argv=None):
    ap = build_parser()
    args = ap.parse_args(argv)
    if not args.file:
        print("qml-component requires --file", file=sys.stderr)
        return 2
    adapter = _find_default("qml-adapter.sh", args.qml_adapter, DEFAULT_ADAPTER)
    host = _find_default("qml-host", args.qml_host, DEFAULT_HOST)
    try:
        tsv, expected = protocol.resolve_args(args)
        entry = base.resolve_entry(args.file)
    except (ValueError, OSError, json.JSONDecodeError) as exc:
        print(f"qml-component config error: {exc}", file=sys.stderr)
        return 2

    writer = protocol.ResultWriter(
        adapter="qml-component", target_id=args.target_id, tsv_path=tsv,
        manifest_path=args.result_manifest, expected_cases=expected)

    # Fail closed: no host/adapter/entry means BLOCK, never a pass.
    if not os.path.isfile(adapter):
        return _blocked(writer, f"qml-adapter.sh not found: {adapter}")
    if not os.path.isfile(host) or not os.access(host, os.X_OK):
        return _blocked(writer, f"qml-host executable not found: {host}")
    if not entry.is_file():
        return _blocked(writer, f"component test file not found: {entry}")

    fd, child_tsv = tempfile.mkstemp(prefix="vb-qml-component-", suffix=".tsv")
    os.close(fd)
    try:
        env = base.child_env(child_tsv, {
            "VB_QML_HOST": host,
            "VB_ADAPTER_DISCOVERY": "1" if args.list else "0",
        })
        argv = _host_argv(adapter, args, child_tsv)
        if args.list and args.case_manifest:
            try:
                cases = base.static_case_manifest(args.case_manifest)
                protocol.emit_list("qml-component", args.target_id, cases)
            except (OSError, ValueError, json.JSONDecodeError) as exc:
                print(f"qml-component: discovery failed: {exc}", file=sys.stderr)
                return 2
            return 0
        out, err, rc, timed_out = base.run_child(
            argv, env=env, cwd=base.private_cwd(), timeout=args.timeout)
        if args.list:
            # stdout is reserved for the case manifest JSON.
            if err:
                sys.stderr.write(err)
        else:
            base.forward_output(out, err)

        if args.list:
            if rc != 0 or timed_out:
                print(f"qml-component: --list failed (exit {rc})", file=sys.stderr)
                return 2
            try:
                cases = base.parse_discovery_output(out)
            except (ValueError, json.JSONDecodeError) as exc:
                print(f"qml-component: malformed discovery output: {exc}", file=sys.stderr)
                return 2
            protocol.emit_list("qml-component", args.target_id, cases)
            return 0

        done = "##DONE##" in out
        rows, malformed = protocol.parse_tsv(child_tsv)
        if not rows:
            # Hosts may report TSV rows on stdout instead of the TSV file.
            stdout_rows = [ln for ln in out.splitlines()
                           if ln.startswith(("PASS\t", "FAIL\t", "SKIP\t",
                                             "NOTE\t", "BLOCKED\t"))]
            for idx, line in enumerate(stdout_rows, 1):
                parts = line.split("\t")
                if len(parts) >= 3 and parts[0] in protocol.STATUSES:
                    rows.append({"status": parts[0], "case": parts[1],
                                 "label": parts[2],
                                 "detail": parts[3] if len(parts) > 3 else ""})
                else:
                    malformed.append(f"stdout row {idx}: malformed")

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
            reason = f"host exceeded deadline ({args.timeout}s)"
        elif not done and status != "BLOCK":
            # A missing ##DONE## means the host crashed or did not finish its
            # lifecycle; unexecuted cases must fail visibly.
            status = "ERROR"
            reason = "qml-host did not emit final ##DONE## marker"
        elif rc != 0 and status == "FAIL" and not fail_rows and not blocked_rows:
            reason = f"host exited {rc} with no recorded failure"

        return writer.finish(
            status=status, reason=reason, emitted_cases=seen_cases,
            extra={"entry": str(entry), "host": host, "adapter": adapter,
                   "exit_code": rc, "host_done": done,
                   "internal_sidecar_forwarded": sidecar})
    finally:
        for p in (child_tsv, child_tsv + ".internal.json"):
            try:
                os.unlink(p)
            except OSError:
                # Best-effort removal of private scratch files.
                pass


if __name__ == "__main__":
    sys.exit(main())
