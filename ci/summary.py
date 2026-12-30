#!/usr/bin/env python3
"""Summarize the test runner's results.jsonl into a GitHub job summary.

Standard library only. This adapter consumes the runner's authoritative
records (schema v1/v2: run / result / artifact / summary) and reports their
aggregates; it never re-classifies assertions or targets itself. For
multi-shard CI runs the trusted workflow passes the runner ``--aggregate``
JSON via ``--aggregate-json`` and this module only renders that verdict,
provenance and shard coverage — ``tests/shell/runner/aggregate.py`` /
``cli.main(["--aggregate", ...])`` remains the sole aggregate authority.
Every string taken from the results file is untrusted data: it is escaped
for Markdown/HTML and truncated before it reaches the summary, and nothing
in the file is ever executed or interpolated into a shell command.

Exit status: 0 when a complete summary was produced from a well-formed
results file (whether the run passed or failed — the job's pass/fail is
the test step's exit status, preserved by the workflow), 1 when the
results are missing, malformed or incomplete (no summary record). In
the failure cases a summary explaining what was missing is still
written; a fabricated success summary is never produced.
"""
from __future__ import annotations

import argparse
import html
import json
import re
import sys
from pathlib import Path

# Target statuses that are failures in the runner's contract, besides
# profile-exclusion SKIP records.
FAILURE_STATUSES = {"FAIL", "BLOCK", "TIMEOUT", "ERROR", "CRASH",
                    "MALFORMED", "EMPTY", "XPASS"}
ARTIFACT_FAILURE_STATUSES = {"failed", "invalid"}
# The runner's full terminal-status vocabulary (ARCHITECTURE.md). A
# status outside it means the results file is not a well-formed runner
# output; that is reported as a collection problem rather than being
# silently counted (and never re-classified here).
KNOWN_STATUSES = FAILURE_STATUSES | {
    "OK", "SKIP", "CANCELLED", "XFAIL", "QUARANTINED_FAIL", "QUARANTINED_PASS",
}
QUARANTINE_STATUSES = {"QUARANTINED_FAIL", "QUARANTINED_PASS"}
# Bounded intake: a legitimate results.jsonl is a few hundred small
# records. Anything beyond these caps is hostile or corrupt input and
# is reported, not buffered whole.
MAX_RESULTS_BYTES = 64 * 1024 * 1024
MAX_LINE_BYTES = 4 * 1024 * 1024

ANSI_RE = re.compile(r"\x1b\[[0-9;?]*[ -/]*[@-~]|\x1b\][^\x07]*\x07")
CONTROL_RE = re.compile(r"[\x00-\x08\x0b-\x1f\x7f]")


def clean(value, limit=200):
    """Render an untrusted result string safe for a Markdown table cell."""
    text = "" if value is None else str(value)
    text = ANSI_RE.sub("", text)
    text = CONTROL_RE.sub(" ", text.replace("\r", " ").replace("\n", " "))
    text = html.escape(text, quote=False)
    # Escape backslash first, then the Markdown punctuation that could
    # break out of a table cell or a code span.
    text = text.replace("\\", "\\\\")
    for ch in ("`", "*", "_", "[", "]", "|"):
        text = text.replace(ch, "\\" + ch)
    if len(text) > limit:
        text = text[:limit - 3] + "..."
    return text


def as_int(value):
    return value if isinstance(value, int) and not isinstance(value, bool) else 0


def as_str(value):
    return value if isinstance(value, str) else ""


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--results", default=None,
                        help="path to results.jsonl (required unless --aggregate-json is given)")
    parser.add_argument("--out", required=True, help="Markdown summary output path")
    parser.add_argument("--aggregate-json", default=None,
                        help="runner --aggregate JSON (verdict rendering only; never authoritative)")
    parser.add_argument("--shard", default=None, help="shard label I/N, if applicable")
    args = parser.parse_args(argv)

    problems = []
    aggregate_info = None
    if args.aggregate_json:
        try:
            raw = Path(args.aggregate_json).read_text(encoding="utf-8")
            if len(raw) > MAX_LINE_BYTES:
                problems.append("aggregate JSON exceeds the intake bound")
            else:
                obj = json.loads(raw)
                if isinstance(obj, dict):
                    aggregate_info = obj
                else:
                    problems.append("aggregate JSON is not an object")
        except (OSError, ValueError) as exc:
            problems.append(f"aggregate JSON could not be read ({exc.__class__.__name__})")

    results = []
    artifacts = []
    summary_record = None
    run_record = None
    seen_result_ids = set()

    total_bytes = 0
    handle = None
    if args.results:
        try:
            handle = open(args.results, encoding="utf-8", errors="replace")
        except OSError as exc:
            problems.append(f"results file could not be read ({exc.__class__.__name__})")
    elif aggregate_info is None:
        problems.append("--results is required unless --aggregate-json is given")

    lineno = 0
    if handle is not None:
        with handle:
            while True:
                # Chunked read: a single hostile line is never buffered
                # whole before the bound is checked.
                line = handle.readline(MAX_LINE_BYTES + 2)
                if not line:
                    break
                lineno += 1
                total_bytes += len(line.encode("utf-8", "replace"))
                overlong = len(line) > MAX_LINE_BYTES and not line.endswith("\n")
                if overlong or total_bytes > MAX_RESULTS_BYTES:
                    problems.append(
                        f"results file exceeds the intake bound "
                        f"({MAX_RESULTS_BYTES // (1024 * 1024)} MiB total, "
                        f"{MAX_LINE_BYTES // (1024 * 1024)} MiB per line); "
                        f"stopped at line {lineno}")
                    break
                if not line.strip():
                    continue
                try:
                    record = json.loads(line)
                except ValueError:
                    problems.append(f"line {lineno} is not valid JSON")
                    continue
                if not isinstance(record, dict):
                    problems.append(f"line {lineno} is not a JSON object")
                    continue
                rtype = record.get("type")
                if rtype == "result":
                    rid = as_str(record.get("id"))
                    if rid and rid in seen_result_ids:
                        problems.append(f"duplicate result record for target {rid!r}")
                    elif rid:
                        seen_result_ids.add(rid)
                    results.append(record)
                elif rtype == "artifact":
                    artifacts.append(record)
                elif rtype == "summary":
                    if summary_record is not None:
                        problems.append("multiple summary records; keeping the first")
                    else:
                        summary_record = record
                elif rtype == "run":
                    if run_record is not None:
                        problems.append("multiple run records; keeping the first")
                    else:
                        run_record = record
                else:
                    problems.append(f"line {lineno} has unknown record type {clean(rtype, 40)!r}")

    if summary_record is None and not problems and aggregate_info is None:
        problems.append("no summary record (run did not finish cleanly)")

    # Aggregates from the per-target records (not scraped text).
    status_counts = {}
    harness_passed = harness_failed = harness_skipped = 0
    total_checks = total_failed = total_skipped = 0
    internal_checks = 0
    internal_by_kind = {}
    profile_skips = 0
    failures = []
    expected_failures = []
    quarantined = []
    for rec in results:
        status = as_str(rec.get("status")) or "?"
        if status not in KNOWN_STATUSES:
            problems.append(
                f"target {as_str(rec.get('id')) or '?'} has unknown status {status!r}")
        status_counts[status] = status_counts.get(status, 0) + 1
        harness_passed += as_int(rec.get("passed"))
        harness_failed += as_int(rec.get("failed"))
        harness_skipped += as_int(rec.get("skipped"))
        total_checks += as_int(rec.get("total_checks"))
        total_failed += as_int(rec.get("total_failed"))
        total_skipped += as_int(rec.get("total_skipped"))
        internal = as_int(rec.get("internal_checks"))
        internal_checks += internal
        kind = as_str(rec.get("internal_kind"))
        if internal and kind:
            internal_by_kind[kind] = internal_by_kind.get(kind, 0) + internal
        reason = as_str(rec.get("reason"))
        if status == "SKIP" and "Excluded by execution profile" in reason:
            profile_skips += 1
        elif status == "XFAIL":
            expected_failures.append((as_str(rec.get("id")) or "?", reason))
        elif status in QUARANTINE_STATUSES:
            quarantined.append((as_str(rec.get("id")) or "?", status, reason))
        elif status in FAILURE_STATUSES:
            failures.append((as_str(rec.get("id")) or "?", status, reason))

    artifact_failures = [
        (as_str(a.get("id")) or "?",
         as_str(a.get("artifact_status") or a.get("status")) or "?",
         as_str(a.get("error")))
        for a in artifacts
        if as_str(a.get("status")) in ARTIFACT_FAILURE_STATUSES
        or as_str(a.get("artifact_status")) in ARTIFACT_FAILURE_STATUSES
    ]
    if not quarantined and isinstance(aggregate_info, dict):
        for item in aggregate_info.get("quarantined") or []:
            if isinstance(item, dict) and as_str(item.get("id")):
                quarantined.append((
                    as_str(item.get("id")),
                    as_str(item.get("status")) or "QUARANTINED_FAIL",
                    as_str(item.get("reason")),
                ))

    elapsed = None
    if (summary_record is not None
            and isinstance(summary_record.get("elapsed_s"), (int, float))
            and not isinstance(summary_record.get("elapsed_s"), bool)):
        elapsed = float(summary_record["elapsed_s"])
    elif results:
        durations = [as_int(r.get("duration_ms")) for r in results]
        if durations:
            elapsed = sum(durations) / 1000.0

    exit_code = None
    if (summary_record is not None
            and isinstance(summary_record.get("exit_code"), int)
            and not isinstance(summary_record.get("exit_code"), bool)):
        exit_code = summary_record["exit_code"]
    elif summary_record is not None:
        problems.append("summary record has no valid exit_code")

    out = []
    header = "## Tests — headless (Arch, cold)"
    if args.shard:
        header += f" — shard {clean(args.shard, 40)}"
    out.append(header)
    out.append("")
    if aggregate_info is not None:
        verdict = as_str(aggregate_info.get("verdict")) or "?"
        out.append(f"**Runner aggregate verdict: {clean(verdict, 40)}** "
                   "(computed by runner --aggregate; rendered here only)")
        out.append("")
        agg_meta = []
        for key, label in (("plan_digest", "Frozen plan digest"),
                           ("source_sha", "Source SHA"),
                           ("merge_sha", "Merge SHA"),
                           ("image_digest", "Image digest"),
                           ("bundle_digest", "Bundle digest"),
                           ("gate_kind", "Gate kind")):
            if as_str(aggregate_info.get(key)):
                agg_meta.append((label, aggregate_info[key]))
        for key, label in (("shards", "Shards"),
                           ("shard", "Shard"),
                           ("targets_expected", "Targets expected"),
                           ("targets_recorded", "Targets recorded")):
            if key in aggregate_info and isinstance(aggregate_info[key], int) \
                    and not isinstance(aggregate_info[key], bool):
                agg_meta.append((label, aggregate_info[key]))
        if agg_meta:
            out.append("| | |")
            out.append("| --- | --- |")
            for label, value in agg_meta:
                out.append(f"| {clean(label)} | {clean(value)} |")
            out.append("")
        for err in aggregate_info.get("errors", []):
            if isinstance(err, str):
                problems.append(f"runner aggregate: {err}")
        gate_debt = aggregate_info.get("gate_debt")
        if isinstance(gate_debt, list) and gate_debt:
            out.append("### Provider gate debt (BLOCK)")
            out.append("")
            out.append("| Provider | Result | Reason |")
            out.append("| --- | --- | --- |")
            for entry in gate_debt[:100]:
                if not isinstance(entry, dict):
                    continue
                out.append(
                    f"| {clean(entry.get('provider', ''), 40)} "
                    f"| {clean(entry.get('id', ''), 80)} "
                    f"| {clean(entry.get('reason', ''), 300)} |")
            out.append("")
    if problems:
        out.append("**Result collection was incomplete** — see notes below. "
                   "Raw logs are in the uploaded artifact.")
        out.append("")
    elif aggregate_info is None and exit_code == 0:
        out.append("**Result: pass** (runner exit 0)")
        out.append("")
    elif aggregate_info is None:
        out.append(f"**Result: fail** (runner exit {exit_code})")
        out.append("")

    meta = []
    if run_record is not None:
        if as_str(run_record.get("run_id")):
            meta.append(("Run", run_record["run_id"]))
        if as_str(run_record.get("profile")):
            meta.append(("Profile", run_record["profile"]))
    if summary_record is not None:
        if as_str(summary_record.get("cache_mode")):
            meta.append(("Cache mode", summary_record["cache_mode"]))
        for key, label in (("cpus_effective", "Effective CPUs"),
                           ("slots", "Slots"), ("compiler_jobs", "Compiler jobs")):
            if (isinstance(summary_record.get(key), int)
                    and not isinstance(summary_record.get(key), bool)):
                meta.append((label, summary_record[key]))
    if elapsed is not None:
        meta.append(("Elapsed", f"{elapsed:.1f} s"))
    if meta:
        out.append("| | |")
        out.append("| --- | --- |")
        for label, value in meta:
            out.append(f"| {clean(label)} | {clean(value)} |")
        out.append("")

    out.append("### Targets")
    out.append("")
    if aggregate_info is not None and isinstance(aggregate_info.get("status_counts"), dict):
        agg_counts = aggregate_info["status_counts"]
        parts = [f"{clean(str(status))}: {as_int(count)}"
                 for status, count in sorted(agg_counts.items())]
        total = as_int(aggregate_info.get("targets_recorded"))
        out.append(", ".join(parts) + f" ({total} records)")
    elif status_counts:
        parts = [f"{clean(status)}: {count}"
                 for status, count in sorted(status_counts.items())]
        out.append(", ".join(parts) + f" ({len(results)} records)")
    else:
        out.append("No target records were collected.")
    out.append("")

    out.append("### Verifications")
    out.append("")
    out.append(f"- Total checks executed: **{total_checks}**")
    out.append(f"- Harness assertions passed: {harness_passed}"
               f" (failed: {harness_failed})")
    if internal_by_kind:
        kinds = ", ".join(f"{clean(k)}: {v}" for k, v in sorted(internal_by_kind.items()))
        out.append(f"- Internal (wrapped) checks: {internal_checks} ({kinds})")
    else:
        out.append(f"- Internal (wrapped) checks: {internal_checks}")
    out.append(f"- Skipped verifications: {total_skipped} (harness-level: {harness_skipped})")
    out.append(f"- Profile exclusions (SKIP records): {profile_skips}")
    out.append("")

    if expected_failures:
        out.append("### Expected failures (XFAIL)")
        out.append("")
        out.append("| Target | Reason |")
        out.append("| --- | --- |")
        for tid, reason in expected_failures:
            out.append(f"| {clean(tid)} | {clean(reason)} |")
        out.append("")

    if quarantined:
        out.append("### Quarantined targets (non-blocking)")
        out.append("")
        out.append("| Target | Status | Evidence/Reason |")
        out.append("| --- | --- | --- |")
        for tid, status, reason in quarantined:
            out.append(f"| {clean(tid)} | {clean(status)} | {clean(reason)} |")
        out.append("")

    if failures or artifact_failures:
        out.append("### Failed or blocked targets")
        out.append("")
        out.append("| Target | Status | Reason |")
        out.append("| --- | --- | --- |")
        for tid, status, reason in failures:
            out.append(f"| {clean(tid)} | {clean(status)} | {clean(reason)} |")
        for aid, status, error in artifact_failures:
            out.append(f"| artifact: {clean(aid)} | {clean(status)} | {clean(error)} |")
        out.append("")

    if artifacts:
        out.append("### Native artifacts")
        out.append("")
        out.append("| Artifact | Status | Compile ms | Resolve ms |")
        out.append("| --- | --- | --- | --- |")
        for rec in artifacts:
            shown_status = rec.get("artifact_status") or rec.get("status")
            out.append(
                f"| {clean(rec.get('id'))} | {clean(shown_status)} "
                f"| {clean(rec.get('compile_ms'))} | {clean(rec.get('resolve_ms'))} |")
        out.append("")

    if problems:
        out.append("### Result collection problems")
        out.append("")
        for problem in problems:
            out.append(f"- {clean(problem, 300)}")
        out.append("")

    out.append("Full per-target logs and `results.jsonl` are in the "
               "`test-results` artifact (14-day retention).")
    out.append("")

    with open(args.out, "w", encoding="utf-8") as handle:
        handle.write("\n".join(out))

    return 1 if problems else 0


if __name__ == "__main__":
    sys.exit(main())
