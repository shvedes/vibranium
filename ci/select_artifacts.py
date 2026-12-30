#!/usr/bin/env python3
"""Select the newest attempt's artifacts for the aggregate gate.

A workflow re-run leaves artifacts from earlier attempts in the same run.
Shard and provider artifacts carry the run attempt in their names; for each
shard/provider this selects only the highest attempt, so a passing re-run is
not shadowed by a stale failed artifact. The frozen plan is attempt-invariant
for a run and is copied as-is.
"""
from __future__ import annotations

import argparse
import re
import shutil
import sys
from pathlib import Path

ARTIFACT_RE = re.compile(r"^(shard-results|provider-results)-([A-Za-z0-9]+)-(\d+)$")


def select(raw: Path, out: Path) -> list[str]:
    if not raw.is_dir():
        raise ValueError(f"artifact directory missing: {raw}")
    if out.exists():
        shutil.rmtree(out)
    out.mkdir(parents=True)
    plan = raw / "frozen-plan"
    if plan.is_dir() and not plan.is_symlink():
        shutil.copytree(plan, out / "frozen-plan", symlinks=True)

    groups: dict[tuple[str, str], list[tuple[int, str]]] = {}
    for entry in sorted(raw.iterdir(), key=lambda p: p.name):
        if entry.is_symlink() or not entry.is_dir():
            continue
        match = ARTIFACT_RE.fullmatch(entry.name)
        if match is None:
            continue
        groups.setdefault((match.group(1), match.group(2)), []).append(
            (int(match.group(3)), entry.name))

    selected: list[str] = []
    for (prefix, key), candidates in sorted(groups.items()):
        attempt, name = max(candidates, key=lambda c: (c[0], c[1]))
        shutil.copytree(raw / name, out / f"{prefix}-{key}", symlinks=True)
        selected.append(f"{prefix}-{key} (attempt {attempt})")
    return selected


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--raw", required=True)
    ap.add_argument("--out", required=True)
    args = ap.parse_args(argv)
    try:
        selected = select(Path(args.raw), Path(args.out))
    except (OSError, ValueError) as exc:
        print(f"artifact selection failed: {exc}", file=sys.stderr)
        return 2
    for line in selected:
        print(f"selected {line}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
