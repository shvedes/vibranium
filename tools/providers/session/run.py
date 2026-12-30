#!/usr/bin/env python3
"""CI entrypoint for the VM session provider (BLOCK when unavailable)."""
from __future__ import annotations

import argparse
import json
import sys
from pathlib import Path

from qemu import SESSION_HOOKS, load_profile, make_record, run_profile


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--packages-dir", required=True)
    ap.add_argument("--results", required=True)
    ap.add_argument("--profile", default=None, help="VM profile JSON (optional)")
    ap.add_argument("--hook", action="append", choices=list(SESSION_HOOKS))
    args = ap.parse_args(argv)
    hooks = args.hook or ["boot", "install-packages", "run-compositor"]
    if args.profile:
        try:
            profile = load_profile(Path(args.profile))
        except (ValueError, TypeError) as exc:
            # Decision 0013: an unavailable/malformed session provider is
            # explicit BLOCK gate debt, never an absent results file. Write
            # one BLOCK record per requested hook before failing.
            reason = f"VM profile could not be loaded: {exc}"
            rows = [make_record(f"session/compositor/{h}", "BLOCK", reason)
                    for h in hooks]
            out = Path(args.results)
            out.parent.mkdir(parents=True, exist_ok=True)
            out.write_text("".join(json.dumps(r, sort_keys=True) + "\n" for r in rows),
                           encoding="utf-8")
            print(f"session provider: {reason}", file=sys.stderr)
            return 2
        rows = [run_profile(profile, hook=h) for h in hooks]
    else:
        pkgs = Path(args.packages_dir)
        manifest = pkgs / "manifest.json"
        try:
            manifest_data = (json.loads(manifest.read_text(encoding="utf-8"))
                             if manifest.is_file() else None)
        except (OSError, ValueError):
            manifest_data = None
        has_pkgs = bool(
            (manifest_data or {}).get("packages")
            if isinstance(manifest_data, dict) else False)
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
