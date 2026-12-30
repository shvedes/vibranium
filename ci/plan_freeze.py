#!/usr/bin/env python3
"""Freeze the CI canonical plan from static manifest output + case manifest.

Proposal-v5 §5.2 step 3: shards and aggregate consume exactly one immutable
plan file, never deriving their own expected target/case set. This helper is
executed by the trusted workflow (not by PR-controlled code on the host): it
merges the static plan emitted by ``tools/test-runner/manifest.py --json``
with the optional build-job case manifest, verifies target ids/cases and
computes the canonical digest expected by ``tests/shell/runner/aggregate.py``.

All digests are sha256 of canonical JSON (sorted keys, compact separators),
matching ``aggregate.canonical_plan_digest``. Stdlib only.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import sys
from pathlib import Path
from typing import Any

PLAN_SCHEMA = 1
# Version of the data interface between untrusted PR artifacts (static plan,
# case manifest) and this trusted base-ref gate entrypoint. Missing or
# mismatched versions fail closed.
CI_INTERFACE_VERSION = 1


def canonical_digest(obj: Any) -> str:
    body = json.dumps(obj, sort_keys=True, separators=(",", ":"))
    return hashlib.sha256(body.encode("utf-8")).hexdigest()


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as fh:
        for chunk in iter(lambda: fh.read(1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest()


def load_json(path: Path) -> Any:
    try:
        return json.loads(path.read_text(encoding="utf-8"))
    except (OSError, ValueError) as exc:
        raise ValueError(f"cannot load {path}: {exc}") from exc


def freeze_plan(static_plan: dict, case_manifest: dict | None = None,
                provenance: dict | None = None) -> tuple[dict, list[str]]:
    """Return (frozen_plan, errors).

    The static plan's target list is authoritative for target identity; the
    case manifest may only attach declared cases to existing target ids and
    add build-time manifest digests. It can never add, remove or rename a
    target, so hostile build output cannot under-fill the plan.
    """
    errors: list[str] = []
    if not isinstance(static_plan, dict) or static_plan.get("schema") != PLAN_SCHEMA:
        return {}, ["static plan has unsupported schema"]
    if static_plan.get("interface_version") != CI_INTERFACE_VERSION:
        return {}, [f"static plan has missing/mismatched interface_version "
                    f"(expected {CI_INTERFACE_VERSION})"]
    targets = static_plan.get("targets")
    if not isinstance(targets, list) or not targets:
        return {}, ["static plan has no targets (empty plan cannot be a gate)"]
    ids: set[str] = set()
    clean_targets: list[dict] = []
    for i, t in enumerate(targets):
        if not isinstance(t, dict):
            errors.append(f"static plan target #{i} is not an object")
            continue
        tid = t.get("id")
        if not isinstance(tid, str) or not tid or tid in ids:
            errors.append(f"static plan target #{i} has missing/duplicate id {tid!r}")
            continue
        ids.add(tid)
        if not isinstance(t.get("profiles"), list):
            errors.append(f"static plan target {tid!r} has no profiles list")
        clean_targets.append(dict(t))
    cases_by_target: dict[str, list[str]] = {}
    if case_manifest is not None:
        if not isinstance(case_manifest, dict) or case_manifest.get("schema") != 1:
            errors.append("case manifest has unsupported schema")
        elif case_manifest.get("interface_version") != CI_INTERFACE_VERSION:
            errors.append("case manifest has missing/mismatched interface_version "
                          f"(expected {CI_INTERFACE_VERSION})")
        else:
            cases = case_manifest.get("cases")
            if cases is not None:
                if not isinstance(cases, dict):
                    errors.append("case manifest 'cases' must be an object")
                else:
                    for tid, case_ids in cases.items():
                        if tid not in ids:
                            errors.append(f"case manifest names unknown target {tid!r}")
                            continue
                        if not isinstance(case_ids, list) or not all(
                                isinstance(c, str) and c for c in case_ids):
                            errors.append(f"case manifest cases for {tid!r} must be string list")
                            continue
                        if len(case_ids) != len(set(case_ids)):
                            errors.append(f"case manifest duplicate case id in {tid!r}")
                            continue
                        cases_by_target[tid] = sorted(case_ids)
    for t in clean_targets:
        tid = t["id"]
        t["cases"] = cases_by_target.get(tid, [])
    clean_targets.sort(key=lambda x: x["id"])
    frozen: dict[str, Any] = {
        "schema": PLAN_SCHEMA,
        "interface_version": CI_INTERFACE_VERSION,
        "targets": clean_targets,
        "provenance": dict(provenance or {}),
    }
    for key in ("governance", "module_targets"):
        if key in static_plan:
            frozen[key] = static_plan[key]
    if case_manifest and isinstance(case_manifest, dict):
        for key in ("build_manifest_digest", "case_manifest_digest"):
            if isinstance(case_manifest.get(key), str):
                frozen["provenance"][key] = case_manifest[key]
    if errors:
        return {}, errors
    frozen["digest"] = canonical_digest({k: v for k, v in frozen.items() if k != "digest"})
    return frozen, []


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--static-plan", required=True, help="manifest.py --json output")
    ap.add_argument("--case-manifest", default=None, help="build-job case manifest JSON")
    ap.add_argument("--provenance", action="append", default=[],
                    help="trusted provenance key=value (repeatable)")
    ap.add_argument("--out", required=True, help="frozen canonical plan output")
    ap.add_argument("--digest", action="store_true", help="print frozen digest")
    args = ap.parse_args(argv)
    prov: dict[str, str] = {}
    for item in args.provenance:
        if "=" not in item:
            print(f"invalid provenance {item!r} (expected key=value)", file=sys.stderr)
            return 2
        k, v = item.split("=", 1)
        prov[k] = v
    try:
        static = load_json(Path(args.static_plan))
        cases = load_json(Path(args.case_manifest)) if args.case_manifest else None
    except ValueError as exc:
        print(exc, file=sys.stderr)
        return 2
    frozen, errors = freeze_plan(static, cases, prov)
    if errors:
        for e in errors:
            print(e, file=sys.stderr)
        return 2
    out = Path(args.out)
    out.write_text(json.dumps(frozen, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    if args.digest:
        print(frozen["digest"])
    else:
        print(f"frozen plan: {len(frozen['targets'])} targets digest={frozen['digest']}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
