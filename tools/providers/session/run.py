#!/usr/bin/env python3
"""CI entrypoint for the VM session provider (BLOCK when unavailable)."""
from __future__ import annotations

import argparse
import json
import sys
from pathlib import Path

from qemu import SESSION_HOOKS, VMProfile, check_provider, make_record, run_profile


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--packages-dir", required=True)
    ap.add_argument("--results", required=True)
    ap.add_argument("--profile", default=None, help="VM profile JSON (optional)")
    ap.add_argument("--hook", action="append", choices=list(SESSION_HOOKS))
    args = ap.parse_args(argv)
    hooks = args.hook or ["boot", "install-packages", "run-compositor"]
    if args.profile:
        profile = VMProfile(**{
            **json.loads(Path(args.profile).read_text(encoding="utf-8")),
            "extra": tuple(json.loads(Path(args.profile).read_text(encoding="utf-8")).get("extra", ())),
        })
        rows = [run_profile(profile, hook=h) for h in hooks]
    else:
        pkgs = Path(args.packages_dir)
        manifest = pkgs / "manifest.json"
        has_pkgs = manifest.is_file() and bool(
            (json.loads(manifest.read_text(encoding="utf-8")) or {}).get("packages"))
        reason = ("pinned Arch qcow2 image and KVM runner not provisioned"
                  if not has_pkgs else
                  "no pinned Arch qcow2 VM profile configured for this run")
        rows = [make_record(f"session/compositor/{h}", "BLOCK", reason) for h in hooks]
    out = Path(args.results)
    out.parent.mkdir(parents=True, exist_ok=True)
    out.write_text("".join(json.dumps(r, sort_keys=True) + "\n" for r in rows),
                   encoding="utf-8")
    blocked = [r for r in rows if r["status"] in ("BLOCK", "FAIL")]
    if blocked:
        print(f"session provider: {len(blocked)} hook(s) blocked (gate debt)", file=sys.stderr)
        return 2
    print(f"session provider: {len(rows)} hook(s) passed")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
