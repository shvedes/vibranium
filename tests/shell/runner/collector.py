"""Authoritative result collection and classification.

One writer owns both the human status lines (stdout) and the
structured JSONL records (file). Suites report assertions over the
legacy TSV transport; the collector — never the suites — decides the
terminal status of a target and the aggregate exit code.
"""
from __future__ import annotations

import json
import os
import re
import sys
import time

from . import SCHEMA_VERSION

STATUSES = (
    "OK", "FAIL", "SKIP", "BLOCK", "TIMEOUT", "ERROR", "CANCELLED",
    "EMPTY", "XFAIL", "XPASS", "MALFORMED", "CRASH",
    "QUARANTINED_FAIL", "QUARANTINED_PASS",
)
# Deterministic aggregate precedence (after signal cancellation):
# infrastructure-class statuses beat assertion failure.
INFRA_STATUSES = {"BLOCK", "TIMEOUT", "ERROR", "EMPTY", "MALFORMED", "CRASH"}
FAIL_STATUSES = {"FAIL", "XPASS"}
# Run-level provenance fields copied onto every result record so results
# are bound to the exact event, image, bundle and frozen plan.
RESULT_PROVENANCE_KEYS = frozenset({
    "gate_kind", "base_sha", "head_sha", "merge_group_sha", "source_sha",
    "image_digest", "bundle_digest", "packages_digest", "manifest_digest",
    "dependency_digest", "plan_digest", "shard", "selection_kind",
    "selection_reason", "affected_range", "affected_all_required",
    "affected_changed", "affected_non_gate",
})

_COLORS = {
    "OK": "\033[0;32m", "FAIL": "\033[0;31m", "XPASS": "\033[0;31m",
    "CRASH": "\033[0;31m", "MALFORMED": "\033[0;31m", "EMPTY": "\033[0;31m",
    "BLOCK": "\033[0;36m", "TIMEOUT": "\033[0;33m", "ERROR": "\033[0;33m",
    "SKIP": "\033[0;90m", "CANCELLED": "\033[0;90m", "XFAIL": "\033[0;33m",
    "QUARANTINED_FAIL": "\033[0;35m", "QUARANTINED_PASS": "\033[0;35m",
}


def iso_now():
    """UTC timestamp with millisecond resolution (JSONL timeline)."""
    now = time.time()
    return time.strftime("%Y-%m-%dT%H:%M:%S", time.gmtime(now)) + f".{int(now * 1000) % 1000:03d}Z"


def use_color(explicit, stream):
    if explicit is not None:
        return explicit
    if os.environ.get("NO_COLOR"):
        return False
    return bool(getattr(stream, "isatty", lambda: False)())


def parse_tsv(path):
    """Returns (counts, failures, passes, malformed_count, blocked_reason)."""
    counts = {"PASS": 0, "FAIL": 0, "SKIP": 0, "NOTE": 0, "BLOCKED": 0}
    failures = []   # (label, detail)
    passes = []     # labels
    malformed = 0
    blocked_reason = ""
    if not os.path.isfile(path):
        return counts, failures, passes, malformed + 1, blocked_reason
    # TSV rows are newline-delimited. str.splitlines also splits on
    # carriage returns and other vertical whitespace, which turns a
    # legitimate CR inside a detail into a phantom malformed row.
    with open(path, errors="replace", newline="") as fh:
        lines = fh.read().split("\n")
    for line in lines:
        if not line:
            continue
        parts = line.split("\t")
        if len(parts) < 3 or parts[0] not in counts:
            malformed += 1
            continue
        status, label = parts[0], parts[2]
        detail = parts[3] if len(parts) > 3 else ""
        counts[status] += 1
        if status == "FAIL":
            failures.append((label, detail))
        elif status == "PASS":
            passes.append(label)
        elif status == "BLOCKED":
            blocked_reason = detail or label
    return counts, failures, passes, malformed, blocked_reason


def classify(*, supervisor_record, tsv_path, xfails=(), target_id=""):
    """Map one finished execution to a terminal status.

    Precedence: timeout > supervisor crash/cleanup-failure > spawned
    error > malformed results > blocked > empty > xfail logic >
    assertion failure > unexplained nonzero exit > OK.
    """
    info = {"assertions": 0, "passed": 0, "failed": 0, "skipped": 0,
            "notes": 0, "exit_code": None, "reason": ""}
    if supervisor_record is None:
        info["reason"] = "supervisor produced no result"
        return "CRASH", info
    info["exit_code"] = supervisor_record.get("worker_rc")
    rec_status = supervisor_record.get("status")
    if rec_status == "spawn_error":
        info["reason"] = supervisor_record.get("error", "spawn failed")
        return "ERROR", info
    if supervisor_record.get("subreaper_failed"):
        info["reason"] = "supervisor could not establish child-subreaper ownership"
        return "ERROR", info

    counts, failures, passes, malformed, blocked_reason = parse_tsv(tsv_path)
    info.update(passed=counts["PASS"], failed=counts["FAIL"],
                skipped=counts["SKIP"], notes=counts["NOTE"],
                assertions=counts["PASS"] + counts["FAIL"])

    if supervisor_record.get("timed_out") or supervisor_record.get("reason") == "timeout":
        info["reason"] = f"exceeded deadline ({supervisor_record.get('duration_ms')}ms)"
        return "TIMEOUT", info
    if supervisor_record.get("cancelled_by"):
        info["reason"] = f"cancelled by signal {supervisor_record['cancelled_by']}"
        return "CANCELLED", info
    if not supervisor_record.get("cleanup_ok", True):
        info["reason"] = "owned descendant cleanup did not complete"
        return "CRASH", info
    if malformed:
        info["reason"] = f"{malformed} malformed result row(s)"
        return "MALFORMED", info
    if counts["BLOCKED"] or info["exit_code"] == 77:
        info["reason"] = blocked_reason or "suite reported BLOCKED"
        return "BLOCK", info

    meaningful = counts["PASS"] + counts["FAIL"]
    if meaningful == 0:
        info["reason"] = "no meaningful assertions executed"
        return "EMPTY", info

    # Expected failures: exact target + label + signature. Each registry
    # entry must match exactly one failure row (no duplicate waivers and no
    # ambiguous matches). A waived failure whose label changed, or whose
    # detail no longer matches, is a plain failure. An expected failure that
    # now passes is XPASS; an entry whose assertion is absent is stale.
    target_xfails = [xf for xf in xfails if xf.get("target") == target_id]
    if target_xfails and failures:
        remaining = []
        matched_xf = {}
        ambiguity = []
        for label, detail in failures:
            hits = [
                i for i, xf in enumerate(target_xfails)
                if xf.get("assertion") == label
                and re.search(xf.get("signature", ""), detail or "")
            ]
            if len(hits) == 1:
                idx = hits[0]
                if idx in matched_xf:
                    ambiguity.append(
                        f"expected failure {target_xfails[idx].get('assertion')!r} matches multiple failure rows"
                    )
                else:
                    matched_xf[idx] = label
            elif len(hits) > 1:
                ambiguity.append(f"multiple expected failures match {label!r}")
            else:
                remaining.append((label, detail))
        xpassed = [xf for xf in target_xfails
                   if xf.get("assertion") in passes]
        if ambiguity:
            info["reason"] = "; ".join(ambiguity[:5])
            return "FAIL", info
        if not remaining:
            if xpassed:
                info["reason"] = "expected failure now passes: " + ", ".join(
                    str(x.get("assertion")) for x in xpassed)
                return "XPASS", info
            stale = [
                xf for xf in target_xfails
                if xf.get("assertion") not in {lab for lab, _ in failures}
                and xf.get("assertion") not in passes
            ]
            if stale:
                info["reason"] = "stale expected failure (assertion absent): " + ", ".join(
                    str(x.get("assertion")) for x in stale[:5])
                return "ERROR", info
            info["reason"] = "only precisely-authorized expected failures"
            return "XFAIL", info
        # A real failure must not be hidden behind an unrelated XPASS.
        info["reason"] = "failures outside expected-failure registry: " + ", ".join(
            label for label, _d in remaining[:5])
        if xpassed:
            info["reason"] += "; expected failure also now passes: " + ", ".join(
                str(x.get("assertion")) for x in xpassed)
        return "FAIL", info
    if target_xfails:
        xpassed = [xf for xf in target_xfails if xf.get("assertion") in passes]
        if xpassed:
            info["reason"] = "expected failure now passes: " + ", ".join(
                str(x.get("assertion")) for x in xpassed)
            return "XPASS", info
        stale = [xf for xf in target_xfails if xf.get("assertion") not in passes]
        if stale:
            info["reason"] = "stale expected failure (assertion absent): " + ", ".join(
                str(x.get("assertion")) for x in stale[:5])
            return "ERROR", info

    if counts["FAIL"]:
        info["reason"] = f"{counts['FAIL']} assertion failure(s): " + ", ".join(
            label for label, _d in failures[:5])
        return "FAIL", info

    rc = info["exit_code"]
    if rc is None:
        info["reason"] = "worker exit status unknown"
        return "CRASH", info
    if rc != 0:
        if rc < 0:
            info["reason"] = f"worker terminated by signal {-rc}"
            return "CRASH", info
        # Nonzero exit with no recorded assertion failure explains
        # nothing; it is an infrastructure-class failure, not a pass
        # that happens to have a nonzero code.
        info["reason"] = f"worker exited {rc} with no recorded failure"
        return "ERROR", info
    return "OK", info


# Quarantine is non-blocking but never hidden: assertion failures, timeouts,
# crashes and malformed/empty results become QUARANTINED_FAIL; a passing
# quarantined target becomes QUARANTINED_PASS. BLOCK/CANCELLED/SKIP and XFAIL
# stay in their own class (no environment or expected-failure masking).
QUARANTINE_FAIL_WRAPPED = {
    "FAIL", "XPASS", "TIMEOUT", "ERROR", "CRASH", "EMPTY", "MALFORMED",
}


def apply_quarantine(status, reason, entry):
    """Map one target result through an active quarantine entry."""
    if not entry:
        return status, reason
    provenance = (f"quarantined target (owner={entry.get('owner', '')}, "
                  f"issue={entry.get('issue', '')}, "
                  f"expires={entry.get('expires', '')})")
    if status == "OK":
        return "QUARANTINED_PASS", f"{provenance}: passed"
    if status in QUARANTINE_FAIL_WRAPPED:
        detail = f"{status}: {reason}" if reason else status
        return "QUARANTINED_FAIL", f"{provenance}: {detail}"
    return status, reason


def aggregate_exit(records, cancelled_signum=0):
    """Deterministic exit contract.

    130/143 on signal; else 2 if any infrastructure-class status;
    else 1 on assertion failure/unexpected pass; else 0.
    """
    if cancelled_signum == 2:
        return 130
    if cancelled_signum == 15:
        return 143
    if cancelled_signum:
        return 128 + int(cancelled_signum)
    statuses = [r.get("status") for r in records]
    if any(s in INFRA_STATUSES for s in statuses):
        return 2
    if any(s in FAIL_STATUSES for s in statuses):
        return 1
    return 0


def make_record(target_id, *, description="", category="", status,
                passed=0, failed=0, skipped=0, notes=0, assertions=0,
                duration_ms=0, exit_code=None, reason="", log="",
                artifacts=(), started_at="", finished_at="", wait_ms=0,
                internal_kind="", internal_checks=0, internal_failed=0,
                internal_skipped=0, wrapper_rows=0, wrapper_failed_rows=0,
                total_checks=None, total_failed=None, total_skipped=None,
                module="", level="", plane="", adapter="", owner="",
                selection_reason="", plan_digest=""):
    """Build one target result record (the scheduler/cli emit shape).

    The single record-construction helper: every hand-rolled result
    dict in the scheduler and CLI goes through here so field names,
    defaults and passthrough (status/reason/counts) cannot drift.
    `Collector.emit` adds type/schema/run_id/profile on top.

    Verification accounting (structured fields, never parsed out of
    human-readable detail text):

    - ``passed``/``failed``/``skipped``/``assertions``: harness TSV
      rows (what the suite's own assertions reported).
    - ``internal_*``: checks executed inside a wrapped binary/suite
      (native unit binaries, the template-engine suite, runner
      self-tests), reported by the wrapper through the sidecar in
      `write_internal_counts`. ``internal_kind`` is one of
      ``native``/``template``/``selftest`` ("" for unwrapped targets).
    - ``wrapper_rows``/``wrapper_failed_rows``: harness rows the
      wrapper itself emitted only to report the internal summary
      (and, for the native wrapper, one row per reported failure
      line). They are subtracted before internal checks are added,
      so a wrapped check is never counted twice.
    - ``total_checks``/``total_failed``/``total_skipped``: the
      underlying verifications actually executed:
      ``assertions - wrapper_rows + internal_checks`` (likewise for
      failures; wrappers emit no skip rows, so skipped is the sum).
    - ``started_at``/``finished_at``: ISO-8601 UTC timestamps with
      millisecond resolution; ``wait_ms`` is ready-to-start latency.
      Concurrency, waiting time and utilization are derivable from
      these fields across records.
    """
    if total_checks is None:
        total_checks = assertions - wrapper_rows + internal_checks
    if total_failed is None:
        total_failed = failed - wrapper_failed_rows + internal_failed
    if total_skipped is None:
        total_skipped = skipped + internal_skipped
    return {
        "id": target_id, "description": description, "category": category,
        "status": status,
        "passed": passed, "failed": failed, "skipped": skipped,
        "notes": notes, "assertions": assertions,
        "duration_ms": duration_ms, "exit_code": exit_code,
        "reason": reason, "log": log, "artifacts": list(artifacts),
        "started_at": started_at, "finished_at": finished_at,
        "wait_ms": wait_ms,
        "internal_kind": internal_kind, "internal_checks": internal_checks,
        "internal_failed": internal_failed, "internal_skipped": internal_skipped,
        "wrapper_rows": wrapper_rows, "wrapper_failed_rows": wrapper_failed_rows,
        "total_checks": total_checks, "total_failed": total_failed,
        "total_skipped": total_skipped,
        # Provenance (additive schema v1/v2 fields; empty when not derivable).
        "module": module, "level": level, "plane": plane,
        "adapter": adapter, "owner": owner,
        "selection_reason": selection_reason, "plan_digest": plan_digest,
    }


INTERNAL_KINDS = ("native", "template", "selftest")


def internal_counts_path(tsv_path):
    """Sidecar a wrapper writes next to its TSV results file."""
    return tsv_path + ".internal.json"


def write_internal_counts(results_path, *, kind, checks, failed, skipped,
                          wrapper_rows, wrapper_failed_rows):
    """Record structured internal-check counts for the collector.

    Wrappers (native-unit, template-engine, runner self-tests) call
    this instead of embedding counts in human-readable detail text
    for the collector to scrape back out. The file lives next to the
    TSV transport and is consumed once by the scheduler."""
    path = internal_counts_path(results_path)
    payload = {"kind": kind, "checks": int(checks), "failed": int(failed),
               "skipped": int(skipped), "wrapper_rows": int(wrapper_rows),
               "wrapper_failed_rows": int(wrapper_failed_rows)}
    tmp = path + f".tmp-{os.getpid()}"
    with open(tmp, "w") as fh:
        json.dump(payload, fh, sort_keys=True)
    os.replace(tmp, path)
    return path


def read_internal_counts(tsv_path):
    """Return (counts dict or None, error string).

    Absent sidecar -> (None, ""). Present but malformed (bad JSON,
    wrong types, negative values, failures exceeding checks, unknown
    kind) -> (None, error): the scheduler fails closed on it rather
    than trusting partial accounting."""
    path = internal_counts_path(tsv_path)
    if not os.path.isfile(path):
        return None, ""
    try:
        with open(path) as fh:
            data = json.load(fh)
    except Exception as exc:
        return None, f"malformed internal-counts sidecar: {exc}"
    if not isinstance(data, dict):
        return None, "malformed internal-counts sidecar: not an object"
    kind = data.get("kind")
    if kind not in INTERNAL_KINDS:
        return None, f"malformed internal-counts sidecar: kind {kind!r}"
    out = {"kind": kind}
    for field in ("checks", "failed", "skipped", "wrapper_rows",
                  "wrapper_failed_rows"):
        value = data.get(field)
        if isinstance(value, bool) or not isinstance(value, int) or value < 0:
            return None, f"malformed internal-counts sidecar: {field}={value!r}"
        out[field] = value
    if out["failed"] > out["checks"]:
        return None, "malformed internal-counts sidecar: failed exceeds checks"
    if out["failed"] + out["skipped"] > out["checks"]:
        return None, "malformed internal-counts sidecar: failed+skipped exceeds checks"
    if out["wrapper_failed_rows"] > out["wrapper_rows"]:
        return None, "malformed internal-counts sidecar: wrapper failures exceed wrapper rows"
    return out, ""


class Collector:
    """Single writer for human lines and the JSONL result stream."""

    def __init__(self, jsonl_path, run_id, profile, *, color=False, quiet=False,
                 stream=None, provenance=None):
        self.run_id = run_id
        self.profile = profile
        self.color = color
        self.quiet = quiet
        self.stream = stream or sys.stdout
        self.provenance = dict(provenance or {})
        self.records = []
        self._fd = os.open(jsonl_path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o644)
        run_rec = {"type": "run", "schema": SCHEMA_VERSION, "run_id": run_id,
                   "profile": profile, "started": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())}
        for k, v in self.provenance.items():
            if v is not None:
                run_rec[k] = v
        self._write_raw(run_rec)

    def _write_raw(self, record):
        line = (json.dumps(record, sort_keys=True) + "\n").encode()
        os.write(self._fd, line)

    def emit(self, record):
        if not record.get("finished_at"):
            record["finished_at"] = iso_now()
        # Bind every result row to the run's provenance (source/merge SHA,
        # image, plan, bundle, shard, selection reason). Record-specific
        # non-empty fields take precedence over run-level values, but the
        # empty defaults make_record stamps on provenance fields (notably
        # plan_digest="") must never clobber the run's bound values:
        # skipped rows built by hand-rolled paths go through make_record
        # without a digest, and the aggregate rejects empty plan_digest.
        bound = {k: v for k, v in self.provenance.items()
                 if v is not None and k in RESULT_PROVENANCE_KEYS}
        bound.update({"type": "result", "schema": SCHEMA_VERSION,
                      "run_id": self.run_id, "profile": self.profile})
        for key, value in record.items():
            if (key in RESULT_PROVENANCE_KEYS and value in (None, "")
                    and bound.get(key) not in (None, "")):
                continue
            bound[key] = value
        self._write_raw(bound)
        self.records.append(bound)
        if not self.quiet:
            self.line(record)

    def emit_artifact(self, record):
        """Write one raw artifact record (not a target result: it does
        not enter the aggregate records/accounting)."""
        self._write_raw({"type": "artifact", "schema": SCHEMA_VERSION,
                         "run_id": self.run_id, **record})

    def artifact_line(self, name, ok, detail, duration_ms):
        """Human BUILD/BUILD-FAIL line for one artifact job."""
        if self.quiet:
            return
        label = "BUILD" if ok else "BUILD-FAIL"
        self.stream.write(
            f"[{label:^6}] artifact/{name} — {detail} "
            f"({duration_ms / 1000:.1f}s)\n")
        self.stream.flush()

    def line(self, record):
        status = record.get("status", "?")
        token = f"[{status:^6}]"
        if self.color:
            token = _COLORS.get(status, "") + token + "\033[0m"
        # The target id is the stable, machine-oriented identity. Human
        # descriptions are intentionally not printed on status lines: they
        # add width without adding information a developer needs here.
        suffix = ""
        if record.get("reason") and status not in ("OK",):
            suffix = f" — {record['reason']}"
        text = f"{token} {record.get('id','?')}{suffix}"
        self.stream.write(text + "\n")
        self.stream.flush()

    def finish(self, elapsed_s, cancelled_signum=0, extra=None):
        code = aggregate_exit(self.records, cancelled_signum)
        summary = {"type": "summary", "schema": SCHEMA_VERSION, "run_id": self.run_id,
                   "profile": self.profile, "exit_code": code,
                   "elapsed_s": round(elapsed_s, 3),
                   "counts": {}}
        for r in self.records:
            summary["counts"][r.get("status")] = summary["counts"].get(r.get("status"), 0) + 1
        summary["assertions"] = {
            k: sum(int(r.get(k) or 0) for r in self.records)
            for k in ("passed", "failed", "skipped", "notes")
        }
        # Internal (wrapped) verifications, reported separately from
        # harness rows; "verifications" is the net total with wrapper
        # summary rows removed (see make_record).
        internal = {"total": 0, "failed": 0, "skipped": 0}
        for kind in INTERNAL_KINDS:
            internal[kind] = sum(
                int(r.get("internal_checks") or 0) for r in self.records
                if r.get("internal_kind") == kind)
        internal["total"] = sum(int(r.get("internal_checks") or 0) for r in self.records)
        internal["failed"] = sum(int(r.get("internal_failed") or 0) for r in self.records)
        internal["skipped"] = sum(int(r.get("internal_skipped") or 0) for r in self.records)
        summary["internal_checks"] = internal
        summary["verifications"] = {
            k: sum(int(r.get(k) or 0) for r in self.records)
            for k in ("total_checks", "total_failed", "total_skipped")
        }
        summary["verdict"] = (
            "PASS" if code == 0 else ("FAIL" if code == 1 else "INFRA"))
        if extra:
            summary.update(extra)
        self._write_raw(summary)
        os.close(self._fd)
        self._fd = None
        return code

    def summary_text(self, elapsed_s):
        counts = {}
        for r in self.records:
            counts[r.get("status")] = counts.get(r.get("status"), 0) + 1
        parts = []
        for status in STATUSES:
            if counts.get(status):
                parts.append(f"{counts[status]} {status}")
        total_assert = {k: sum(int(r.get(k) or 0) for r in self.records)
                        for k in ("passed", "failed", "skipped", "notes")}
        lines = ["-" * 72,
                 "  " + ("   ".join(parts) if parts else "no targets reported"),
                 f"  {total_assert['passed']} assertions passed, {total_assert['failed']} failed, "
                 f"{total_assert['skipped']} skipped, {total_assert['notes']} notes"
                 f"  ({elapsed_s:.1f}s)"]
        internal_total = sum(int(r.get("internal_checks") or 0) for r in self.records)
        if internal_total:
            kinds = ", ".join(
                f"{kind} {sum(int(r.get('internal_checks') or 0) for r in self.records if r.get('internal_kind') == kind)}"
                for kind in INTERNAL_KINDS
                if any(r.get("internal_kind") == kind for r in self.records))
            verif = sum(int(r.get("total_checks") or 0) for r in self.records)
            verif_failed = sum(int(r.get("total_failed") or 0) for r in self.records)
            lines.append(f"  {internal_total} internal checks ({kinds}); "
                         f"{verif} total verifications, {verif_failed} failed")
        return "\n".join(lines) + "\n"
