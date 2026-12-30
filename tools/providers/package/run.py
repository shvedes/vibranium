#!/usr/bin/env python3
"""CLI entrypoint for the package scenario provider."""
from __future__ import annotations

import argparse
import json
import sys
from pathlib import Path

from scenarios import SCENARIOS, container_prefix, provider_available, run_scenario


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--packages-dir", required=True)
    ap.add_argument("--results", required=True)
    ap.add_argument("--scenario", action="append", choices=list(SCENARIOS),
                    help="limit to named scenario (repeatable)")
    ap.add_argument("--dry-run", action="store_true")
    args = ap.parse_args(argv)
    packages = Path(args.packages_dir)
    names = args.scenario or list(SCENARIOS)
    ready, _detail = provider_available(packages)
    prefix = None if (args.dry_run or not ready) else container_prefix(packages)
    rows = [run_scenario(n, packages, command_prefix=prefix, dry_run=args.dry_run)
            for n in names]
    out = Path(args.results)
    out.parent.mkdir(parents=True, exist_ok=True)
    out.write_text("".join(json.dumps(r, sort_keys=True) + "\n" for r in rows),
                   encoding="utf-8")
    blocker = [r for r in rows if r["status"] in ("FAIL", "BLOCK")]
    if blocker:
        print(f"package provider: {len(blocker)} scenario(s) blocked/failed", file=sys.stderr)
        return 2
    print(f"package provider: {len(rows)} scenario(s) passed")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
