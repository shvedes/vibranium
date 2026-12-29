#!/usr/bin/env python3
"""Compatibility helper: emit a canonical plan from the runner catalog.

Proposal-v5 §5.2 requires one canonical plan consumed by shards and
``--aggregate``. CI now uses ``tools/test-runner/manifest.py --json`` directly;
this helper remains only for compatibility tests of the runner's catalog
view (``tests/shell/catalog.toml`` is generated from manifests).
"""
from __future__ import annotations

import argparse
import json
import sys
from pathlib import Path

# Digest algorithm must match tests/shell/runner/aggregate.py.
sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "tests/shell"))
from runner import aggregate as agg  # noqa: E402
from runner import catalog as catalog_mod  # noqa: E402


def legacy_plan(root: Path, profile: str = "headless") -> dict:
    catalog, errors = catalog_mod.load_catalog(
        str(root / "tests/shell/catalog.toml"), str(root))
    if errors:
        raise ValueError("catalog errors: " + "; ".join(errors))
    targets = []
    for t in sorted(catalog.profile_targets(profile), key=lambda x: x.id):
        if t.manual:
            continue
        targets.append({
            "id": t.id,
            "file": t.file,
            "level": t.category,
            "profiles": list(t.profiles),
            "owner": "test-infrastructure",
            "initial_estimate_s": t.estimate_s,
            "deadline_s": t.deadline_s,
            "weight": t.weight,
            "needs": list(t.needs),
            "manual": bool(t.manual),
            "exclusive": bool(t.exclusive),
        })
    return agg.make_plan(targets, schema=1, source="legacy-catalog", profile=profile)


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--root", default=".")
    ap.add_argument("--profile", default="headless")
    ap.add_argument("--out", required=True)
    args = ap.parse_args(argv)
    try:
        plan = legacy_plan(Path(args.root).resolve(), args.profile)
    except ValueError as exc:
        print(exc, file=sys.stderr)
        return 2
    Path(args.out).write_text(json.dumps(plan, indent=2, sort_keys=True) + "\n",
                              encoding="utf-8")
    print(f"legacy canonical plan: {len(plan['targets'])} targets digest={plan['digest']}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
