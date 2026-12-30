"""Shared result protocol for proposal-v5 adapters.

Every adapter speaks the same result contract:

* TSV transport (``SHELL_TEST_RESULTS`` / ``--result-tsv``), compatible with
  ``tests/shell/runner/collector.py:parse_tsv``:

      STATUS<TAB>CASE_ID<TAB>ASSERTION_ID<TAB>DETAIL

  STATUS is one of PASS, FAIL, SKIP, NOTE, BLOCKED. Newlines, carriage
  returns and tabs in any field are escaped as \\n, \\r, \\t so one
  assertion is always exactly one row. Detail is bounded (20 lines / 4096
  bytes) to keep escaping linear.

* KV stdout lines for human/legacy readers, ending with ``##DONE##``:

      ADAPTER=node-vm
      TARGET=<target id>
      PASS=<n> FAIL=<n> SKIP=<n> NOTE=<n> BLOCKED=<n> CASES=<n>
      STATUS=OK|FAIL|BLOCK|ERROR
      ##DONE##

* Optional JSON result manifest (``--result-manifest``) carrying case-level
  accounting and provenance (expected/executed/missing/unexpected cases,
  internal counts, exit code, duration).

* Optional internal-counts sidecar (``<tsv>.internal.json``) matching
  ``runner/collector.py:write_internal_counts`` for wrapped suites whose
  real checks happen inside a child process. The wrapper's own TSV summary
  rows are declared as ``wrapper_rows`` so the collector never double-counts.

Expected-case verification is strict: the runtime case set must equal the
expected case set exactly (no missing, duplicate, or unexpected cases).
"""
from __future__ import annotations

import json
import os
import re
import sys
import tempfile
import time
from dataclasses import dataclass, field

STATUSES = ("PASS", "FAIL", "SKIP", "NOTE", "BLOCKED")
TERMINAL = {
    "OK": 0,
    "FAIL": 1,
    "BLOCK": 77,
    "ERROR": 2,
    "TIMEOUT": 124,
}
CASE_ID_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._/-]*$")
DETAIL_LINES = 20
DETAIL_BYTES = 4096


def esc(value) -> str:
    """Escape one TSV field so it can never forge an extra row."""
    return (str(value).replace("\\", "\\\\")
            .replace("\n", "\\n").replace("\r", "\\r").replace("\t", "\\t"))


def head(text, lines=DETAIL_LINES, nbytes=DETAIL_BYTES) -> str:
    """Bound free-text detail before escaping."""
    src = str(text).splitlines() or [""]
    out: list[str] = []
    used = 0
    for line in src:
        if len(out) >= lines or used + len(line) + 1 > nbytes:
            break
        out.append(line)
        used += len(line) + 1
    result = "\n".join(out)
    if len(src) > len(out):
        omitted = f"... ({len(src) - len(out)}) more line(s) omitted"
        result = (result + "\n" + omitted) if out else omitted
    return result


def validate_case_ids(cases) -> list[str]:
    """Case ids are stable, non-empty, unique, structured identifiers."""
    seen = set()
    out = []
    for cid in cases:
        cid = str(cid)
        if not CASE_ID_RE.match(cid) or cid in seen:
            raise ValueError(f"invalid or duplicate case id: {cid!r}")
        seen.add(cid)
        out.append(cid)
    return out


def parse_tsv(path) -> tuple[list[dict], list[str]]:
    """Read TSV rows; return (rows, malformed_lines)."""
    rows: list[dict] = []
    malformed: list[str] = []
    if not os.path.isfile(path):
        return rows, [f"missing TSV file: {path}"]
    with open(path, encoding="utf-8", errors="replace", newline="") as fh:
        lines = fh.read().split("\n")
    for lineno, line in enumerate(lines, 1):
        if not line:
            continue
        parts = line.split("\t")
        if len(parts) < 3 or parts[0] not in STATUSES:
            malformed.append(f"line {lineno}: malformed row")
            continue
        rows.append({
            "status": parts[0], "case": parts[1], "label": parts[2],
            "detail": parts[3] if len(parts) > 3 else "",
        })
    return rows, malformed


def check_expected_cases(actual: list[str], expected: list[str] | None) -> dict:
    """Compare discovered/executed case ids against the frozen expected set."""
    if expected is None:
        return {"expected": None, "executed": actual, "missing": [],
                "unexpected": [], "duplicates": _duplicates(actual), "ok": True}
    exp = validate_case_ids(expected)
    act = validate_case_ids(actual)
    missing = sorted(set(exp) - set(act))
    unexpected = sorted(set(act) - set(exp))
    return {
        "expected": exp, "executed": act, "missing": missing,
        "unexpected": unexpected, "duplicates": _duplicates(actual),
        "ok": not (missing or unexpected),
    }


def _duplicates(values) -> list[str]:
    seen, dups = set(), set()
    for v in values:
        if v in seen:
            dups.add(v)
        seen.add(v)
    return sorted(dups)


@dataclass
class ResultWriter:
    """One writer owns TSV rows, KV stdout, internal sidecar and JSON manifest."""

    adapter: str
    target_id: str
    tsv_path: str
    manifest_path: str = ""
    expected_cases: list[str] | None = None
    stream: object = None
    rows: list[dict] = field(default_factory=list)
    cases: list[str] = field(default_factory=list)
    started: float = field(default_factory=time.monotonic)
    internal: dict | None = None
    _case_open: str = ""

    def __post_init__(self):
        self.stream = self.stream if self.stream is not None else sys.stdout
        parent = os.path.dirname(os.path.abspath(self.tsv_path))
        if parent:
            os.makedirs(parent, exist_ok=True)
        # Truncate so a stale TSV from a previous run cannot be mistaken for
        # this run's rows.
        with open(self.tsv_path, "w", encoding="utf-8"):
            pass

    def set_case(self, case_id: str):
        self._case_open = str(case_id)

    def record(self, status: str, label: str, detail="", case: str | None = None):
        if status not in STATUSES:
            raise ValueError(f"unknown status {status!r}")
        cid = self._case_open if case is None else case
        row = {"status": status, "case": str(cid), "label": str(label),
               "detail": head(detail)}
        self.rows.append(row)
        with open(self.tsv_path, "a", encoding="utf-8") as fh:
            fh.write("\t".join(esc(row[k]) for k in
                               ("status", "case", "label", "detail")) + "\n")

    def add_case(self, case_id: str):
        if case_id not in self.cases:
            self.cases.append(case_id)

    def write_internal_counts(self, *, kind: str, checks: int, failed: int,
                              skipped: int, wrapper_rows: int,
                              wrapper_failed_rows: int):
        """Emit the collector-compatible internal-counts sidecar."""
        data = {
            "kind": kind, "checks": int(checks), "failed": int(failed),
            "skipped": int(skipped), "wrapper_rows": int(wrapper_rows),
            "wrapper_failed_rows": int(wrapper_failed_rows),
        }
        if data["kind"] not in ("native", "template", "selftest"):
            raise ValueError(f"unknown internal kind {kind!r}")
        path = self.tsv_path + ".internal.json"
        tmp = path + f".tmp-{os.getpid()}"
        with open(tmp, "w", encoding="utf-8") as fh:
            json.dump(data, fh, sort_keys=True)
        os.replace(tmp, path)
        self.internal = data
        return path

    def counts(self) -> dict:
        out = {s: 0 for s in STATUSES}
        for row in self.rows:
            out[row["status"]] += 1
        return out

    def finish(self, *, status: str, reason="", extra: dict | None = None,
               exit_code: int | None = None, emitted_cases: list[str] | None = None) -> int:
        """Emit KV stdout, JSON manifest and return the process exit status."""
        if status not in TERMINAL:
            status = "ERROR"
        if exit_code is None:
            exit_code = TERMINAL[status]
        cnt = self.counts()
        case_check = check_expected_cases(
            emitted_cases if emitted_cases is not None else self.cases,
            self.expected_cases)
        if not case_check["ok"] and status not in ("BLOCK", "TIMEOUT"):
            status = "ERROR"
            exit_code = TERMINAL["ERROR"]
            reason = reason or "case set mismatch: " + json.dumps({
                k: case_check[k] for k in ("missing", "unexpected", "duplicates")},
                sort_keys=True)
        payload = {
            "schema": 1, "adapter": self.adapter, "target_id": self.target_id,
            "status": status, "exit_code": exit_code, "reason": reason,
            "counts": cnt, "cases": case_check,
            "duration_ms": int((time.monotonic() - self.started) * 1000),
            "tsv": self.tsv_path,
            "rows": self.rows,
        }
        if self.internal is not None:
            payload["internal_counts"] = self.internal
        if extra:
            payload.update(extra)
        if self.manifest_path:
            parent = os.path.dirname(os.path.abspath(self.manifest_path))
            if parent:
                os.makedirs(parent, exist_ok=True)
            tmp = self.manifest_path + f".tmp-{os.getpid()}"
            with open(tmp, "w", encoding="utf-8") as fh:
                json.dump(payload, fh, indent=2, sort_keys=True)
            os.replace(tmp, self.manifest_path)
        kv = {
            "ADAPTER": self.adapter, "TARGET": self.target_id,
            "PASS": cnt["PASS"], "FAIL": cnt["FAIL"], "SKIP": cnt["SKIP"],
            "NOTE": cnt["NOTE"], "BLOCKED": cnt["BLOCKED"],
            "CASES": len(case_check["executed"]), "STATUS": status,
        }
        for key, value in kv.items():
            self.stream.write(f"{key}={value}\n")
        if reason:
            self.stream.write(f"REASON={esc(reason)}\n")
        self.stream.write("##DONE##\n")
        self.stream.flush()
        return exit_code


def add_common_args(ap):
    """Arguments shared by every adapter executable."""
    ap.add_argument("--target-id", default=os.environ.get("VB_TARGET_ID", "unknown"))
    ap.add_argument("--file", default="", help="test entry file / executable")
    ap.add_argument("--result-tsv", default=os.environ.get("SHELL_TEST_RESULTS", ""))
    ap.add_argument("--result-manifest", default=os.environ.get("VB_RESULT_MANIFEST", ""))
    ap.add_argument("--expected-cases", action="append", default=[],
                    metavar="ID", help="stable case id expected by the frozen plan (repeatable)")
    ap.add_argument("--expected-cases-file", default="",
                    help="JSON list or newline-separated file of expected case ids")
    ap.add_argument("--list", action="store_true",
                    help="discovery only: emit case manifest JSON, execute no tests")
    ap.add_argument("--timeout", type=float, default=0.0,
                    help="per-adapter execution deadline in seconds (0 = none)")
    return ap


def resolve_args(args) -> tuple[str, list[str] | None]:
    """Return (tsv_path, expected_cases or None)."""
    expected = list(args.expected_cases or [])
    if args.expected_cases_file:
        with open(args.expected_cases_file, encoding="utf-8") as fh:
            text = fh.read().strip()
        if text.startswith("["):
            expected += list(json.loads(text))
        else:
            expected += [ln.strip() for ln in text.splitlines() if ln.strip()]
    tsv = args.result_tsv
    if not tsv:
        fd, tsv = tempfile.mkstemp(prefix="vb-adapter-results.", suffix=".tsv")
        os.close(fd)
    return tsv, (validate_case_ids(expected) if expected else None)


def emit_list(adapter: str, target_id: str, cases: list[str], stream=None,
              extra: dict | None = None):
    """Discovery-mode output: machine-readable case manifest on stdout."""
    stream = stream or sys.stdout
    payload = {"schema": 1, "adapter": adapter, "target_id": target_id,
               "cases": validate_case_ids(cases)}
    if extra:
        payload.update(extra)
    stream.write(json.dumps(payload, indent=2, sort_keys=True) + "\n")
    stream.flush()
    return payload
