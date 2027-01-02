#!/usr/bin/env python3
"""Orphan-branch ``test-history`` integration (proposal-v5 §1.4, §6, §8.5).

CI-generated timing/flakiness history, keyed by stable target id + platform +
image digest. Schema v1 keeps raw per-target run records for 12 months so the
rolling 12-month p50/p95 + pass/fail aggregates are computed from the full
window (not from a shorter pruned raw set). Recovery state is keyed by
target+platform so image-digest churn does not reset the streak; consecutive
full-gate passes are used for quarantine exit (N=5). Writes are atomic and
`repair` drops corrupt lines without wedging updates.

Security policy enforced here:
* ``update`` requires ``--trusted``, an explicit trusted gate kind
  (``master`` or ``nightly``), and ``--github-ref refs/heads/master``;
  PR/push/merge_group/non-master calls are rejected.
* ``read`` is read-only: PR workflows fetch the branch read-only and consume
  its data as scheduling hints only. History is never embedded in manifests.
* Only JSON data written by this module is accepted on read; intake is bounded.

The actual git branch push is performed by the trusted workflow (no PR code
on the host); this module prepares, validates, renders and prunes the files
committed to the orphan branch, so the git commands stay auditable in YAML.
"""
from __future__ import annotations

import argparse
import datetime as dt
import hashlib
import json
import os
import re
import sys
from pathlib import Path

SCHEMA = 1
RAW_RETENTION_DAYS = 365
AGGREGATE_RETENTION_DAYS = 365
QUARANTINE_RECOVERY_N = 5
TRUSTED_UPDATE_GATES = frozenset({"master", "nightly"})
VALID_STATUSES = frozenset({"OK", "FAIL", "BLOCK", "TIMEOUT", "ERROR", "CRASH",
                            "MALFORMED", "EMPTY", "XFAIL", "XPASS", "SKIP", "CANCELLED",
                            "QUARANTINED_FAIL", "QUARANTINED_PASS"})
TARGET_ID_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._/-]*$")
MAX_LINE_BYTES = 256 * 1024
MAX_RESULTS_BYTES = 32 * 1024 * 1024
# Trusted orphan-branch history files are this module's own append log:
# a year of raw records at current run volume is tens of MiB, so update
# reads them under a higher intake cap and trims the oldest records to
# MAX_RESULTS_BYTES on write instead of wedging at the results bound.
MAX_HISTORY_BYTES = 256 * 1024 * 1024
MAX_RAW_RECORDS = 200000


def utc_day(value: str | None = None) -> dt.date:
    if value is None:
        return dt.datetime.now(dt.timezone.utc).date()
    return dt.date.fromisoformat(value)


def percentile(values: list[float], p: float) -> float:
    """Deterministic linear-interpolated percentile (stdlib only)."""
    if not values:
        return 0.0
    ordered = sorted(values)
    pos = (p / 100.0) * (len(ordered) - 1)
    low = int(pos)
    high = min(len(ordered) - 1, low + 1)
    value = ordered[low] + (ordered[high] - ordered[low]) * (pos - low)
    return round(value, 3)


def result_key(target_id: str, platform: str, image_digest: str) -> str:
    payload = f"{target_id}\0{platform}\0{image_digest}"
    return hashlib.sha256(payload.encode("utf-8")).hexdigest()[:16]


def recovery_key(target_id: str, platform: str) -> str:
    """Recovery streaks are not reset by image digest churn."""
    payload = f"{target_id}\0{platform}"
    return hashlib.sha256(payload.encode("utf-8")).hexdigest()[:16]


def _line_within_bound(line: str, max_bytes: int) -> bool:
    return len(line.encode("utf-8", "replace")) <= max_bytes


def _atomic_write(path: Path, text: str) -> None:
    tmp = path.with_name(f".{path.name}.tmp-{os.getpid()}")
    try:
        tmp.write_text(text, encoding="utf-8")
        os.replace(tmp, path)
    except BaseException:
        try:
            tmp.unlink()
        except OSError:
            # Temp file may not exist (the write failed before creating
            # it); the original exception is what matters, so re-raise.
            pass
        raise


def _run_order(run_id: str) -> tuple[int, str]:
    """Numeric run ordering: workflow run ids are `<number>-<attempt>`, so
    lexicographic order breaks across digit-length boundaries (`10` must
    sort after `9`). Non-numeric ids sort before numeric ones."""
    head = str(run_id).split("-", 1)[0]
    return (int(head), str(run_id)) if head.isdigit() else (-1, str(run_id))


def raw_record(rec: dict, *, platform: str, image_digest: str,
               gate_kind: str, source_sha: str, run_id: str,
               day: dt.date, gate_result: str = "success") -> dict | None:
    """Convert a runner ``result`` record into a history raw record."""
    tid = rec.get("id")
    if not isinstance(tid, str) or not TARGET_ID_RE.match(tid):
        return None
    duration_ms = rec.get("duration_ms")
    if (not isinstance(duration_ms, (int, float)) or isinstance(duration_ms, bool)
            or duration_ms < 0):
        duration_ms = 0
    status = rec.get("status")
    if status not in VALID_STATUSES:
        return None
    return {
        "schema": SCHEMA,
        "day": day.isoformat(),
        "target": tid,
        "platform": platform,
        "image": image_digest,
        "key": result_key(tid, platform, image_digest),
        "status": status,
        "duration_ms": round(float(duration_ms), 3),
        "gate_kind": gate_kind,
        "source_sha": source_sha,
        "run_id": run_id,
        "shard": rec.get("shard") or "",
        "gate_result": gate_result,
    }


def parse_results(path: Path, *, platform: str, image_digest: str,
                  gate_kind: str, source_sha: str, run_id: str,
                  day: dt.date, gate_result: str = "success") -> list[dict]:
    """Stream results.jsonl with bounded intake; ignore non-result records."""
    records: list[dict] = []
    total = 0
    with path.open("r", encoding="utf-8", errors="replace") as fh:
        while True:
            line = fh.readline(MAX_LINE_BYTES + 2)
            if not line:
                break
            total += len(line.encode("utf-8", "replace"))
            if not _line_within_bound(line, MAX_LINE_BYTES) or total > MAX_RESULTS_BYTES:
                raise ValueError(f"results exceed intake bound: {path}")
            if not line.strip():
                continue
            try:
                obj = json.loads(line)
            except ValueError:
                # One malformed result line must not wedge the whole update.
                continue
            if not isinstance(obj, dict) or obj.get("type") != "result":
                continue
            row = raw_record(obj, platform=platform, image_digest=image_digest,
                             gate_kind=gate_kind, source_sha=source_sha,
                             run_id=run_id, day=day, gate_result=gate_result)
            if row and len(records) < MAX_RAW_RECORDS:
                records.append(row)
    return records


def prune(raw: list[dict], aggregates: list[dict], today: dt.date) -> tuple[list[dict], list[dict]]:
    raw_cut = (today - dt.timedelta(days=RAW_RETENTION_DAYS)).isoformat()
    agg_cut = (today - dt.timedelta(days=AGGREGATE_RETENTION_DAYS)).isoformat()
    kept_raw = [r for r in raw if isinstance(r, dict)
                and isinstance(r.get("day"), str) and r["day"] >= raw_cut]
    kept_agg = [a for a in aggregates if isinstance(a, dict)
                and isinstance(a.get("window_end"), str) and a["window_end"] >= agg_cut]
    return kept_raw, kept_agg


def recompute_aggregates(raw: list[dict], today: dt.date) -> list[dict]:
    """Rolling 12-month aggregates per (target, platform, image)."""
    cutoff = (today - dt.timedelta(days=AGGREGATE_RETENTION_DAYS)).isoformat()
    grouped: dict[tuple[str, str, str], list[dict]] = {}
    for r in raw:
        if r.get("day", "") < cutoff:
            continue
        k = (r.get("target", ""), r.get("platform", ""), r.get("image", ""))
        if all(k):
            grouped.setdefault(k, []).append(r)
    out = []
    for (tid, platform, image), rows in sorted(grouped.items()):
        durations = [float(r.get("duration_ms", 0)) for r in rows]
        passes = sum(1 for r in rows if r.get("status") == "OK")
        fails = sum(1 for r in rows if r.get("status") in ("FAIL", "XPASS"))
        infra = sum(1 for r in rows if r.get("status") in
                    ("BLOCK", "TIMEOUT", "ERROR", "CRASH", "MALFORMED", "EMPTY"))
        xfails = sum(1 for r in rows if r.get("status") == "XFAIL")
        qpasses = sum(1 for r in rows if r.get("status") == "QUARANTINED_PASS")
        qfails = sum(1 for r in rows if r.get("status") == "QUARANTINED_FAIL")
        out.append({
            "schema": SCHEMA,
            "target": tid,
            "platform": platform,
            "image": image,
            "key": result_key(tid, platform, image),
            "window_start": min(r["day"] for r in rows),
            "window_end": max(r["day"] for r in rows),
            "runs": len(rows),
            "passes": passes,
            "fails": fails,
            "infra": infra,
            "xfails": xfails,
            "quarantined_passes": qpasses,
            "quarantined_fails": qfails,
            "p50_ms": percentile(durations, 50),
            "p95_ms": percentile(durations, 95),
        })
    return out


def update_recovery(raw: list[dict], recovery: dict, *, full_gate: bool) -> dict:
    """Track N=5 consecutive full-gate passes, independent of image churn.

    Existing entries for keys absent from the current run/raw are preserved.
    The streak key is target+platform so a new image digest does not reset it;
    the latest image digest is recorded as informational data.
    """
    # Preserve only current-scheme entries: the key must be the
    # target+platform recovery key of the entry's own target/platform.
    # Legacy result-key (image-scoped) entries and corrupt entries are
    # pruned here instead of surviving forever.
    keys = {
        k: dict(v) for k, v in (recovery or {}).items()
        if isinstance(v, dict)
        and isinstance(v.get("target"), str) and v.get("target")
        and isinstance(v.get("platform"), str) and v.get("platform")
        and k == recovery_key(v["target"], v["platform"])
    } if isinstance(recovery, dict) else {}
    if not full_gate:
        return keys
    by_key: dict[str, list[dict]] = {}
    for r in raw:
        tid = r.get("target")
        platform = r.get("platform")
        if not tid or not platform:
            continue
        by_key.setdefault(recovery_key(tid, platform), []).append(r)
    for k, rows in by_key.items():
        ordered = sorted(
            rows, key=lambda r: (r.get("day", ""), _run_order(r.get("run_id", ""))))
        streak = 0
        for r in ordered:
            if r.get("gate_kind") not in TRUSTED_UPDATE_GATES:
                streak = 0
                continue
            # Recovery requires full-gate passes: a failed gate (even when
            # this target itself passed) breaks the streak.
            if r.get("gate_result", "success") != "success":
                streak = 0
                continue
            if r.get("status") in ("OK", "QUARANTINED_PASS"):
                streak += 1
            else:
                streak = 0
        latest = ordered[-1]
        keys[k] = {
            "target": latest.get("target", ""),
            "platform": latest.get("platform", ""),
            "image": latest.get("image", ""),
            "consecutive_passes": streak,
            "required_passes": QUARANTINE_RECOVERY_N,
            "recovery_eligible": streak >= QUARANTINE_RECOVERY_N,
            "last_run_id": latest.get("run_id", ""),
        }
    return keys


def _trim_oldest_rows(rows: list[dict], max_bytes: int) -> tuple[list[dict], int]:
    """Drop oldest (front) rows until the serialized size fits max_bytes.

    Raw history is append-ordered, so the front is the oldest run data;
    aggregates are recomputed from what remains.
    """
    kept = list(rows)
    total = sum(len((json.dumps(r, sort_keys=True) + "\n").encode("utf-8"))
                for r in kept)
    dropped = 0
    while kept and total > max_bytes:
        row = kept.pop(0)
        total -= len((json.dumps(row, sort_keys=True) + "\n").encode("utf-8"))
        dropped += 1
    return kept, dropped


def read_jsonl(path: Path, max_bytes: int = MAX_RESULTS_BYTES, *,
               tolerant: bool = False) -> list[dict]:
    """Read history JSONL rows. In tolerant mode (the trusted `update`
    path) corrupt or unsupported existing lines are dropped and reported
    on stderr instead of wedging every later update; strict mode (the
    `check`/`read` paths) still fails on them."""
    rows: list[dict] = []
    dropped = 0
    total = 0
    with path.open("r", encoding="utf-8", errors="replace") as fh:
        while True:
            line = fh.readline(MAX_LINE_BYTES + 2)
            if not line:
                break
            total += len(line.encode("utf-8", "replace"))
            if not _line_within_bound(line, MAX_LINE_BYTES) or total > max_bytes:
                raise ValueError(f"history file exceeds intake bound: {path}")
            if not line.strip():
                continue
            try:
                obj = json.loads(line)
            except ValueError:
                if not tolerant:
                    raise
                dropped += 1
                continue
            if not isinstance(obj, dict) or obj.get("schema") != SCHEMA:
                if not tolerant:
                    raise ValueError(f"unsupported history record in {path}")
                dropped += 1
                continue
            rows.append(obj)
    if dropped:
        print(f"test-history: dropped {dropped} corrupt record(s) from {path}",
              file=sys.stderr)
    return rows


def validate_files(history_dir: Path) -> list[str]:
    errors: list[str] = []
    for name in ("raw.jsonl", "aggregates.jsonl", "recovery.json"):
        p = history_dir / name
        if not p.is_file():
            errors.append(f"missing history file {name}")
    if errors:
        return errors
    try:
        read_jsonl(history_dir / "raw.jsonl")
        read_jsonl(history_dir / "aggregates.jsonl")
        rec = json.loads((history_dir / "recovery.json").read_text(encoding="utf-8"))
        if not isinstance(rec, dict) or rec.get("schema") != SCHEMA:
            errors.append("recovery.json has unsupported schema")
    except (OSError, ValueError) as exc:
        errors.append(f"history invalid: {exc}")
    return errors


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    sub = ap.add_subparsers(dest="cmd", required=True)

    up = sub.add_parser("update", help="prepare pruned history files (trusted master/nightly only)")
    up.add_argument("--history-dir", required=True)
    up.add_argument("--results", action="append", required=True, help="results.jsonl (repeatable)")
    up.add_argument("--gate-kind", required=True)
    up.add_argument("--platform", default="linux-x86_64")
    up.add_argument("--image-digest", required=True)
    up.add_argument("--source-sha", required=True)
    up.add_argument("--run-id", required=True)
    up.add_argument("--gate-result", required=True, choices=("success", "failure"),
                    help="overall full-gate verdict for this run")
    up.add_argument("--today", default=None, help="UTC date YYYY-MM-DD (for tests)")
    up.add_argument("--trusted", action="store_true",
                    help="required acknowledgment that this runs in the trusted workflow")
    up.add_argument("--github-ref", default=None,
                    help="workflow git ref; writes require refs/heads/master")

    rd = sub.add_parser("read", help="read-only timing hints for scheduling")
    rd.add_argument("--history-dir", required=True)
    rd.add_argument("--target", default=None)
    rd.add_argument("--json", action="store_true")

    ck = sub.add_parser("check", help="validate history files and retention")
    ck.add_argument("--history-dir", required=True)
    ck.add_argument("--today", default=None)

    rp = sub.add_parser("repair", help="drop corrupt history lines and reset invalid recovery")
    rp.add_argument("--history-dir", required=True)
    rp.add_argument("--trusted", action="store_true",
                    help="required acknowledgment that this runs in the trusted workflow")

    args = ap.parse_args(argv)
    if args.cmd == "update":
        if not args.trusted or args.gate_kind not in TRUSTED_UPDATE_GATES:
            print("test-history updates are restricted to trusted master/nightly "
                  "workflows (--trusted --gate-kind master|nightly)", file=sys.stderr)
            return 2
        if args.github_ref != "refs/heads/master":
            print("test-history writes are restricted to refs/heads/master "
                  f"(got {args.github_ref!r})", file=sys.stderr)
            return 2
        day = utc_day(args.today)
        history = Path(args.history_dir)
        history.mkdir(parents=True, exist_ok=True)
        try:
            # Tolerant reads: one corrupt existing line must not wedge every
            # later trusted update; dropped lines are reported on stderr
            # and disappear from the rewritten files below.
            raw = (read_jsonl(history / "raw.jsonl", MAX_HISTORY_BYTES, tolerant=True)
                   if (history / "raw.jsonl").is_file() else [])
            aggs = (read_jsonl(history / "aggregates.jsonl", MAX_HISTORY_BYTES,
                               tolerant=True)
                    if (history / "aggregates.jsonl").is_file() else [])
            # recovery.json self-heals like the JSONL files: a corrupt or
            # non-object recovery file resets to empty keys (recomputed
            # from raw below) instead of wedging every trusted update.
            rec = {"schema": SCHEMA, "keys": {}}
            if (history / "recovery.json").is_file():
                try:
                    parsed = json.loads(
                        (history / "recovery.json").read_text(encoding="utf-8"))
                except (OSError, ValueError):
                    parsed = None
                if isinstance(parsed, dict):
                    rec = parsed
                else:
                    print("test-history: recovery.json unreadable or not an "
                          "object; resetting recovery state", file=sys.stderr)
            seen_ids = {r.get("run_id") for r in raw}
            if args.run_id not in seen_ids:
                for rp in args.results:
                    raw.extend(parse_results(Path(rp), platform=args.platform,
                                             image_digest=args.image_digest,
                                             gate_kind=args.gate_kind,
                                             source_sha=args.source_sha,
                                             run_id=args.run_id, day=day,
                                             gate_result=args.gate_result))
        except (OSError, ValueError) as exc:
            print(f"history update failed: {exc}", file=sys.stderr)
            return 2
        raw, aggs = prune(raw, aggs, day)
        raw, trimmed = _trim_oldest_rows(raw, MAX_RESULTS_BYTES)
        if trimmed:
            print(f"test-history: trimmed {trimmed} oldest raw record(s) "
                  "to fit the intake bound", file=sys.stderr)
        aggs = recompute_aggregates(raw, day)
        recovery = {"schema": SCHEMA,
                    "keys": update_recovery(raw, rec.get("keys", {}),
                                            full_gate=args.gate_kind in TRUSTED_UPDATE_GATES)}
        _atomic_write(history / "raw.jsonl",
                      "".join(json.dumps(r, sort_keys=True) + "\n" for r in raw))
        _atomic_write(history / "aggregates.jsonl",
                      "".join(json.dumps(a, sort_keys=True) + "\n" for a in aggs))
        _atomic_write(history / "recovery.json",
                      json.dumps(recovery, indent=2, sort_keys=True) + "\n")
        print(f"test-history: {len(raw)} raw, {len(aggs)} aggregate records")
        return 0

    if args.cmd == "repair":
        if not args.trusted:
            print("test-history repair is a trusted-workflow operation "
                  "(pass --trusted)", file=sys.stderr)
            return 2
        history = Path(args.history_dir)
        history.mkdir(parents=True, exist_ok=True)
        dropped = 0
        required_keys = {
            "raw.jsonl": {"day", "target", "platform", "key", "status"},
            "aggregates.jsonl": {"target", "platform", "image", "key", "window_end"},
        }
        for name in ("raw.jsonl", "aggregates.jsonl"):
            path = history / name
            kept = []
            if path.is_file():
                if path.stat().st_size > MAX_HISTORY_BYTES:
                    print(f"test-history repair: {path} exceeds intake bound",
                          file=sys.stderr)
                    return 2
                lines = path.read_text(encoding="utf-8", errors="replace").splitlines()
                # Oversize logs trim from the front (oldest first) instead
                # of failing: the tail is the window aggregates still use.
                total = sum(len(line.encode("utf-8", "replace")) + 1 for line in lines)
                while lines and total > MAX_RESULTS_BYTES:
                    total -= len(lines.pop(0).encode("utf-8", "replace")) + 1
                    dropped += 1
                for line in lines:
                    if not line.strip():
                        continue
                    try:
                        obj = json.loads(line)
                    except ValueError:
                        dropped += 1
                        continue
                    if (isinstance(obj, dict) and obj.get("schema") == SCHEMA
                            and required_keys[name] <= set(obj)):
                        kept.append(obj)
                    else:
                        dropped += 1
            _atomic_write(path, "".join(json.dumps(r, sort_keys=True) + "\n" for r in kept))
        rec_path = history / "recovery.json"
        try:
            rec = json.loads(rec_path.read_text(encoding="utf-8"))
            valid = (isinstance(rec, dict) and rec.get("schema") == SCHEMA
                     and isinstance(rec.get("keys"), dict))
        except (OSError, ValueError):
            valid = False
        if not valid:
            _atomic_write(rec_path, json.dumps(
                {"schema": SCHEMA, "keys": {}}, indent=2, sort_keys=True) + "\n")
            dropped += 1
        print(f"test-history repair: dropped {dropped} corrupt record(s)")
        return 0

    if args.cmd == "read":
        history = Path(args.history_dir)
        errors = validate_files(history)
        if errors:
            for e in errors:
                print(e, file=sys.stderr)
            return 2
        aggs = read_jsonl(history / "aggregates.jsonl")
        if args.target:
            aggs = [a for a in aggs if a.get("target") == args.target]
        if args.json:
            print(json.dumps(aggs, indent=2, sort_keys=True))
        else:
            for a in aggs:
                print(f"{a['target']}\tp50={a['p50_ms']}ms\tp95={a['p95_ms']}ms\t"
                      f"pass={a['passes']}\tfail={a['fails']}")
        return 0

    errors = validate_files(Path(args.history_dir))
    if errors:
        for e in errors:
            print(e, file=sys.stderr)
        return 2
    today = utc_day(args.today)
    raw = read_jsonl(Path(args.history_dir) / "raw.jsonl")
    aggs = read_jsonl(Path(args.history_dir) / "aggregates.jsonl")
    raw_cut = (today - dt.timedelta(days=RAW_RETENTION_DAYS)).isoformat()
    agg_cut = (today - dt.timedelta(days=AGGREGATE_RETENTION_DAYS)).isoformat()
    bad = [r for r in raw if r.get("day", "") < raw_cut]
    bad += [a for a in aggs if a.get("window_end", "") < agg_cut]
    if bad:
        print(f"{len(bad)} expired record(s) still present", file=sys.stderr)
        return 1
    print(f"test-history OK: {len(raw)} raw, {len(aggs)} aggregates")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
