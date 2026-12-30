"""Canonical plan validation and shard aggregation (proposal-v5 §5.2).

This module is the runner-owned aggregate authority for multi-shard runs:

* re-verify the frozen plan digest (canonical JSON without ``digest``);
* validate result JSONL records from every shard as one exact-once set
  matching the plan targets (no missing, extra or duplicate target);
* reject unknown/empty/malformed result records;
* apply the same deterministic exit precedence as the single-run collector;
* provide deterministic shard assignment helpers for CI planning.

It deliberately does not re-classify assertions or render Markdown;
``ci/summary.py`` only presents the aggregate verdict.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import re
import sys
from pathlib import Path

CI_INTERFACE_VERSION = 1
KNOWN_STATUSES = {
    "OK", "FAIL", "SKIP", "BLOCK", "TIMEOUT", "ERROR", "CANCELLED",
    "EMPTY", "XFAIL", "XPASS", "MALFORMED", "CRASH",
    "QUARANTINED_FAIL", "QUARANTINED_PASS",
}
INFRA_STATUSES = {"BLOCK", "TIMEOUT", "ERROR", "EMPTY", "MALFORMED", "CRASH"}
FAIL_STATUSES = {"FAIL", "XPASS"}
MAX_RESULTS_BYTES = 64 * 1024 * 1024
MAX_LINE_BYTES = 4 * 1024 * 1024
REQUIRED_PROVENANCE_KEYS = (
    "gate_kind", "base_sha", "head_sha", "merge_group_sha", "source_sha",
    "image_digest", "bundle_digest", "packages_digest", "manifest_digest",
    "dependency_digest",
)
# Optional run-level fields plan_freeze may add to the frozen plan's
# provenance; format-checked here too so the aggregate does not accept
# garbage the producer would have rejected.
OPTIONAL_PROVENANCE_KEYS = (
    "clean_build", "build_manifest_digest", "case_manifest_digest",
)
CLEAN_BUILD_VALUES = frozenset({"pass", "fail", "not-required"})
# Run-level provenance that must be identical across every shard's result
# records and must equal the frozen plan's provenance.
PROVENANCE_BINDING_KEYS = ("plan_digest", *REQUIRED_PROVENANCE_KEYS)
HEX40 = re.compile(r"^[0-9a-f]{40}$")
HEX64 = re.compile(r"^[0-9a-f]{64}$")
IMAGE_DIGEST = re.compile(r"^sha256:[0-9a-f]{64}$")
GATE_KINDS = frozenset({"pr", "merge_group", "master", "nightly", "push", "full"})
DEFAULT_PROVENANCE = {
    "gate_kind": "pr",
    "base_sha": "a" * 40,
    "head_sha": "b" * 40,
    "merge_group_sha": "",
    "source_sha": "b" * 40,
    "image_digest": "sha256:" + "1" * 64,
    "bundle_digest": "2" * 64,
    "packages_digest": "3" * 64,
    "manifest_digest": "4" * 64,
    "dependency_digest": "5" * 64,
}


def validate_provenance(provenance: dict, *, require_all: bool = True,
                        strict_keys: bool = False) -> list[str]:
    """Validate provenance fields and formats; fail closed on gaps.

    ``strict_keys`` additionally rejects keys outside the required and
    optional provenance sets; it is for frozen-plan provenance dicts,
    not result records (whose own fields are not provenance keys).
    """
    errors: list[str] = []
    if not isinstance(provenance, dict):
        return ["provenance must be an object"]
    for key in REQUIRED_PROVENANCE_KEYS:
        if key not in provenance:
            if require_all:
                errors.append(f"provenance missing required field {key!r}")
            continue
        value = provenance[key]
        if not isinstance(value, str):
            errors.append(f"provenance {key} must be a string")
    if strict_keys:
        allowed = set(REQUIRED_PROVENANCE_KEYS) | set(OPTIONAL_PROVENANCE_KEYS)
        for key in sorted(set(provenance) - allowed):
            errors.append(f"provenance has unknown field {key!r}")
    if "clean_build" in provenance and (
            not isinstance(provenance["clean_build"], str)
            or provenance["clean_build"] not in CLEAN_BUILD_VALUES):
        errors.append("provenance clean_build must be pass, fail or not-required")
    for key in ("build_manifest_digest", "case_manifest_digest"):
        if key in provenance and (
                not isinstance(provenance[key], str)
                or not HEX64.match(provenance[key])):
            errors.append(f"provenance {key} must be 64 lowercase hex characters")
    if errors:
        return errors
    gate = provenance.get("gate_kind", "")
    if gate not in GATE_KINDS:
        errors.append(f"provenance gate_kind {gate!r} is not a trusted gate kind")
        return errors
    for key in ("source_sha", "head_sha"):
        if not HEX40.match(provenance.get(key, "")):
            errors.append(f"provenance {key} must be 40 lowercase hex characters")
    base = provenance.get("base_sha", "")
    if gate in ("pr", "merge_group", "master", "push"):
        if not HEX40.match(base):
            errors.append(f"provenance base_sha must be 40 hex characters for {gate}")
    elif base and not HEX40.match(base):
        errors.append("provenance base_sha must be empty or 40 hex characters")
    merge = provenance.get("merge_group_sha", "")
    if gate == "merge_group":
        if not HEX40.match(merge):
            errors.append("provenance merge_group_sha must be 40 hex characters for merge_group")
    elif merge and not HEX40.match(merge):
        errors.append("provenance merge_group_sha must be empty or 40 hex characters")
    if not IMAGE_DIGEST.match(provenance.get("image_digest", "")):
        errors.append("provenance image_digest must be sha256:<64 hex>")
    for key in ("bundle_digest", "packages_digest", "manifest_digest", "dependency_digest"):
        if not HEX64.match(provenance.get(key, "")):
            errors.append(f"provenance {key} must be 64 lowercase hex characters")
    return errors


def canonical_plan_digest(plan: dict) -> str:
    body = {k: v for k, v in plan.items() if k != "digest"}
    canonical = json.dumps(body, sort_keys=True, separators=(",", ":"))
    return hashlib.sha256(canonical.encode("utf-8")).hexdigest()


def load_plan(path: Path) -> tuple[dict | None, list[str]]:
    errors: list[str] = []
    try:
        plan = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, ValueError) as exc:
        return None, [f"plan cannot be loaded: {exc}"]
    if not isinstance(plan, dict) or plan.get("schema") != 1:
        return None, ["plan has unsupported schema"]
    # The trusted plan_freeze base always emits interface_version once the
    # Phase 0 producer is merged. A missing field is therefore the legacy
    # shape produced by a pre-interface trusted base; accept it only after the
    # digest/provenance checks below, while any present value must match.
    # The shim is bounded by that rollout: once the Phase 0 producer is on
    # the base ref, versionless plans must be rejected here. Warn loudly
    # whenever the legacy path is taken so the shim cannot pass unnoticed.
    if "interface_version" in plan:
        if plan.get("interface_version") != CI_INTERFACE_VERSION:
            return None, [f"plan has mismatched interface_version "
                          f"(expected {CI_INTERFACE_VERSION}, "
                          f"got {plan.get('interface_version')!r})"]
    else:
        print("aggregate: WARNING: frozen plan has no interface_version "
              "(legacy pre-interface shape); accepting only because its "
              "digest and provenance validate below", file=sys.stderr)
    if not isinstance(plan.get("targets"), list):
        return None, ["plan targets must be a list"]
    seen = set()
    ids = []
    for i, t in enumerate(plan["targets"]):
        if not isinstance(t, dict):
            errors.append(f"plan target #{i} is not an object")
            continue
        tid = t.get("id")
        if not isinstance(tid, str) or not tid:
            errors.append(f"plan target #{i} has invalid id")
            continue
        if tid in seen:
            errors.append(f"plan has duplicate target {tid!r}")
        seen.add(tid)
        ids.append(tid)
        if not isinstance(t.get("profiles"), list):
            errors.append(f"plan target {tid!r} has no profiles list")
        elif not t["profiles"]:
            # An empty profiles list would let a headless target dodge the
            # skipped-headless rejection below; it is malformed, not a pass.
            errors.append(f"plan target {tid!r} has an empty profiles list")
    if not plan["targets"]:
        errors.append("plan has no targets (empty selection is not a passing plan)")
    digest = plan.get("digest")
    if not isinstance(digest, str) or digest != canonical_plan_digest(plan):
        errors.append("plan digest does not match canonical plan content")
    if "provenance" not in plan:
        errors.append("plan provenance is missing")
    else:
        errors.extend(f"plan {e}" for e in validate_provenance(
            plan.get("provenance"), strict_keys=True))
    return plan, errors


def make_plan(targets: list[dict], **extra) -> dict:
    """Build a canonical plan dict with digest (tests/planner helper)."""
    if "provenance" not in extra:
        extra["provenance"] = dict(DEFAULT_PROVENANCE)
    if "interface_version" not in extra:
        extra["interface_version"] = CI_INTERFACE_VERSION
    plan = {"schema": 1, "targets": targets, **extra}
    plan["digest"] = canonical_plan_digest(plan)
    return plan


def shard_targets(plan: dict, shards: int) -> list[list[str]]:
    """Deterministic LPT-ish legal shard assignment, exact-once.

    Orders by descending estimated cost (initial_estimate_s / deadline_s hint,
    then id) and places each target on the least-loaded shard (id as tie-break).
    Returns lists of target ids in target-id order per shard. Empty shards are
    allowed only when shards > targets (the aggregate still sees the plan).
    """
    if shards < 1:
        raise ValueError("shards must be >= 1")
    targets = sorted(plan.get("targets", []), key=lambda t: t["id"])
    def cost(t: dict) -> float:
        v = t.get("initial_estimate_s")
        if v is None:
            v = t.get("estimate_s", 5)
        return float(v) if isinstance(v, (int, float)) else 5.0
    ordered = sorted(targets, key=lambda t: (-cost(t), t["id"]))
    loads = [0.0] * shards
    buckets: list[list[str]] = [[] for _ in range(shards)]
    for t in ordered:
        idx = min(range(shards), key=lambda i: (loads[i], i))
        buckets[idx].append(t["id"])
        loads[idx] += cost(t)
    return [sorted(b) for b in buckets]


def validate_shard_spec(spec: str) -> tuple[int, int]:
    """Parse and validate a 1-based ``I/N`` shard specification."""
    parts = str(spec).split("/", 1)
    if len(parts) != 2:
        raise ValueError("--shard must be I/N (1-based)")
    try:
        idx, count = int(parts[0]), int(parts[1])
    except ValueError as exc:
        raise ValueError("--shard must be I/N (1-based)") from exc
    if count < 1 or idx < 1 or idx > count:
        raise ValueError("--shard must satisfy 1 <= I <= N")
    return idx, count


def validate_shard_coverage(plan: dict, shards: int) -> list[str]:
    """Exact-once coverage check for a proposed shard partition."""
    errors: list[str] = []
    if shards < 1:
        return ["shard count must be >= 1"]
    buckets = shard_targets(plan, shards)
    flat = [tid for bucket in buckets for tid in bucket]
    expected = [t["id"] for t in plan.get("targets", [])]
    if sorted(flat) != sorted(expected):
        errors.append("shard partition does not cover the frozen plan exactly once")
    if len(flat) != len(set(flat)):
        errors.append("shard partition assigns a target more than once")
    for i, bucket in enumerate(buckets, 1):
        if not bucket and shards <= len(expected):
            errors.append(f"shard {i}/{shards} is empty")
    return errors


def read_results(paths: list[Path]) -> tuple[list[dict], list[str]]:
    records: list[dict] = []
    errors: list[str] = []
    total_bytes = 0
    for path in paths:
        try:
            with path.open("rb") as fh:
                for lineno, raw in enumerate(fh, 1):
                    total_bytes += len(raw)
                    if len(raw) > MAX_LINE_BYTES or total_bytes > MAX_RESULTS_BYTES:
                        errors.append(
                            f"{path}:{lineno}: results exceed intake bounds "
                            f"({MAX_RESULTS_BYTES // (1024 * 1024)} MiB total, "
                            f"{MAX_LINE_BYTES // (1024 * 1024)} MiB per line)")
                        return records, errors
                    if not raw.strip():
                        continue
                    try:
                        rec = json.loads(raw.decode("utf-8", errors="replace"))
                    except ValueError:
                        errors.append(f"{path}:{lineno}: invalid JSON")
                        continue
                    if not isinstance(rec, dict):
                        errors.append(f"{path}:{lineno}: not an object")
                        continue
                    if rec.get("type") == "result":
                        records.append(rec)
        except OSError as exc:
            errors.append(f"results file cannot be read: {path}: {exc}")
    return records, errors


def aggregate(plan: dict, record_files: list[Path]) -> tuple[int, dict, list[str]]:
    errors: list[str] = []
    plan_ids = {t["id"] for t in plan.get("targets", []) if isinstance(t, dict) and "id" in t}
    records, rerrs = read_results(record_files)
    errors.extend(rerrs)
    by_id: dict[str, dict] = {}
    for rec in records:
        tid = rec.get("id")
        status = rec.get("status")
        if not isinstance(tid, str) or not tid:
            errors.append("result record has invalid target id")
            continue
        if tid in by_id:
            errors.append(f"duplicate result record for target {tid!r}")
            continue
        if tid not in plan_ids:
            errors.append(f"unexpected target not in frozen plan: {tid!r}")
        if status not in KNOWN_STATUSES:
            errors.append(f"target {tid!r} has unknown status {status!r}")
            continue
        by_id[tid] = rec
    for tid in sorted(plan_ids - set(by_id)):
        errors.append(f"missing result record for planned target {tid!r}")
    # Provenance binding: one frozen plan, one event/image/bundle identity
    # across every shard. Missing, malformed or mismatched provenance fails
    # closed against the frozen plan's provenance.
    plan_digest = plan.get("digest", "")
    plan_prov = plan.get("provenance")
    if not isinstance(plan_prov, dict):
        errors.append("frozen plan provenance is missing")
        plan_prov = {}
    else:
        errors.extend(f"frozen plan {e}" for e in validate_provenance(
            plan_prov, strict_keys=True))
    bound: dict[str, str] = {}
    for tid, rec in by_id.items():
        if rec.get("affected_non_gate"):
            errors.append(
                f"target {tid!r} result is marked affected (non-gate); "
                "it cannot satisfy the full-gate aggregate")
        rec_errors = validate_provenance(rec)
        errors.extend(f"target {tid!r} {e}" for e in rec_errors)
        for key in REQUIRED_PROVENANCE_KEYS:
            val = rec.get(key)
            if not isinstance(val, str):
                continue
            expected = plan_prov.get(key)
            if key in plan_prov and val != expected:
                errors.append(
                    f"target {tid!r} result {key} does not match frozen plan provenance"
                )
            if key in bound and bound[key] != val:
                errors.append(
                    f"conflicting {key} across shards: {bound[key]!r} vs {val!r}")
            else:
                bound[key] = val
        pval = rec.get("plan_digest")
        if pval != plan_digest:
            errors.append(
                f"target {tid!r} result plan_digest does not match frozen plan")
        elif isinstance(pval, str):
            bound["plan_digest"] = pval
    plan_by_id = {t["id"]: t for t in plan.get("targets", [])
                  if isinstance(t, dict) and isinstance(t.get("id"), str)}
    skipped_non_gate = []
    for tid, rec in by_id.items():
        if rec.get("status") != "SKIP":
            continue
        profiles = plan_by_id.get(tid, {}).get("profiles", [])
        if isinstance(profiles, list) and "headless" in profiles:
            errors.append(f"headless target {tid!r} was skipped by the gate")
        else:
            skipped_non_gate.append(tid)
    status_counts: dict[str, int] = {}
    for rec in by_id.values():
        st = rec.get("status", "?")
        status_counts[st] = status_counts.get(st, 0) + 1
    if errors:
        # malformed/incomplete aggregate is infrastructure failure
        summary = {
            "targets_expected": len(plan_ids),
            "targets_recorded": len(by_id),
            "status_counts": status_counts,
            "verdict": "INCOMPLETE",
            "errors": errors,
        }
        return 2, summary, errors
    statuses = [r.get("status") for r in by_id.values()]
    if any(s in INFRA_STATUSES for s in statuses):
        code = 2
    elif any(s in FAIL_STATUSES for s in statuses):
        code = 1
    else:
        code = 0
    quarantined = [
        {"id": tid, "status": rec.get("status", ""),
         "reason": str(rec.get("reason", ""))[:500]}
        for tid, rec in sorted(by_id.items())
        if rec.get("status") in ("QUARANTINED_FAIL", "QUARANTINED_PASS")
    ]
    summary = {
        "targets_expected": len(plan_ids),
        "targets_recorded": len(by_id),
        "status_counts": status_counts,
        "quarantined": quarantined,
        "skipped_non_gate": skipped_non_gate,
        "verdict": "PASS" if code == 0 else ("FAIL" if code == 1 else "INFRA"),
        "plan_digest": plan_digest,
        **{k: v for k, v in bound.items() if k != "plan_digest"},
    }
    return code, summary, errors


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description="Aggregate frozen plan results across shards")
    ap.add_argument("--plan", required=True)
    ap.add_argument("--results", action="append", required=True)
    ap.add_argument("--json", action="store_true")
    args = ap.parse_args(argv)
    plan, errors = load_plan(Path(args.plan))
    if plan is None or errors:
        for e in errors:
            print(e, file=sys.stderr)
        return 2
    code, summary, errors = aggregate(plan, [Path(p) for p in args.results])
    if args.json:
        print(json.dumps(summary, indent=2, sort_keys=True))
    else:
        print(f"aggregate verdict: {summary['verdict']} "
              f"({summary['targets_recorded']}/{summary['targets_expected']} targets)")
        print("statuses: " + ", ".join(f"{k}={v}" for k, v in sorted(summary["status_counts"].items())))
        for e in errors:
            print(f"  {e}", file=sys.stderr)
    return code


if __name__ == "__main__":
    raise SystemExit(main())
