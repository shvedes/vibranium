"""Shared invocation machinery for contract adapter wrappers.

Rules (proposal-v5 §1.5, §2.1, §3.2):

* The adapter never assumes an arbitrary checkout layout: relative entry paths
  resolve against ``VB_TEST_BUNDLE`` (preferred) or ``VB_REPO_ROOT``, and the
  child process runs in a private work root with mediated env.
* The existing suite/binary is invoked as a child; its exit code and TSV rows
  are captured, normalized to stable case ids, and re-emitted through the
  single ``protocol.ResultWriter``.
* Internal counts sidecars produced by an existing wrapper inside a suite are
  forwarded verbatim; wrapper-generated summary rows are declared as
  ``wrapper_rows`` so the collector never double-counts checks.
"""
from __future__ import annotations

import json
import os
import re
import subprocess
import sys
import tempfile
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[2]))
from adapters import protocol  # noqa: E402

# Stable case-id fallback for legacy assertion rows lacking a section.
CASE_SAFE = re.compile(r"[^A-Za-z0-9._/-]+")


def case_id(section: str, label: str) -> str:
    raw = section.strip() or label.strip() or "unnamed"
    cid = CASE_SAFE.sub("-", raw).strip("-/.")
    return cid or "unnamed"


def resolve_entry(path: str) -> Path:
    p = Path(path)
    if not p.is_absolute():
        base = os.environ.get("VB_TEST_BUNDLE") or os.environ.get("VB_REPO_ROOT") or os.getcwd()
        p = Path(base) / p
    return p.resolve()


def private_cwd() -> str:
    root = os.environ.get("VB_TEST_ROOT")
    if root and os.path.isdir(root):
        work = os.path.join(root, "work")
        os.makedirs(work, exist_ok=True)
        return work
    return tempfile.mkdtemp(prefix="vb-contract-cwd-")


def child_env(tsv_path: str, extra: dict | None = None) -> dict:
    env = dict(os.environ)
    env["SHELL_TEST_RESULTS"] = tsv_path
    env["VB_ADAPTER_DISCOVERY"] = "0"
    env["NO_COLOR"] = "1"
    if extra:
        env.update(extra)
    return env


def run_child(argv: list[str], *, env: dict, cwd: str, timeout: float):
    """Return (stdout, stderr, returncode, timed_out)."""
    try:
        proc = subprocess.run(argv, capture_output=True, text=True,
                              env=env, cwd=cwd, timeout=timeout or None)
        return proc.stdout, proc.stderr, proc.returncode, False
    except subprocess.TimeoutExpired as exc:
        out = exc.stdout or b""
        err = exc.stderr or b""
        if isinstance(out, bytes):
            out = out.decode("utf-8", "replace")
        if isinstance(err, bytes):
            err = err.decode("utf-8", "replace")
        return out, err, 124, True


def forward_output(stdout: str, stderr: str):
    if stdout:
        sys.stdout.write(stdout)
    if stderr:
        sys.stderr.write(stderr)
    sys.stdout.flush()
    sys.stderr.flush()


def copy_internal_sidecar(child_tsv: str, writer: protocol.ResultWriter):
    """Forward an existing sidecar unchanged if the child produced one."""
    try:
        with open(child_tsv + ".internal.json", encoding="utf-8") as fh:
            data = json.load(fh)
    except (OSError, json.JSONDecodeError):
        return False
    writer.write_internal_counts(
        kind=data["kind"], checks=data["checks"], failed=data["failed"],
        skipped=data["skipped"], wrapper_rows=data["wrapper_rows"],
        wrapper_failed_rows=data["wrapper_failed_rows"])
    return True


def status_from_exit(rc: int, *, timed_out: bool, blocked_rows: int,
                     fail_rows: int) -> str:
    if timed_out or rc == 124:
        return "TIMEOUT"
    if blocked_rows or rc == 77:
        return "BLOCK"
    if fail_rows or rc != 0:
        return "FAIL"
    return "OK"


def parse_discovery_output(text: str) -> list[str]:
    """Accept a JSON list or JSON object with 'cases', or newline-separated ids."""
    s = text.strip()
    if not s:
        return []
    if s.startswith(("[", "{")):
        data = json.loads(s)
        if isinstance(data, dict):
            data = data.get("cases", [])
        if isinstance(data, list):
            return [str(c) for c in data]
        raise ValueError("discovery output must contain a list of case ids")
    return [ln.strip() for ln in s.splitlines() if ln.strip()]


def static_case_manifest(path: str) -> list[str]:
    """Read a frozen static case manifest (JSON list/object or newline list)."""
    with open(path, encoding="utf-8") as fh:
        return parse_discovery_output(fh.read())


def finish_error(writer: protocol.ResultWriter, reason: str) -> int:
    return writer.finish(status="ERROR", reason=reason)
