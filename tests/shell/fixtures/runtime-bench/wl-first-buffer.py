#!/usr/bin/env python3
"""Find the first Wayland buffer attachment followed by a commit.

Usage:
  wl-first-buffer.py <stderr-log>

Reads a `WAYLAND_DEBUG=client` log. A match is a `wl_surface@<n>.attach(...)`
request whose buffer argument is non-null, followed by a
`wl_surface@<n>.commit()` on the same surface. Prints one JSON object and
exits 0 when found; prints {"found":false} and exits 1 otherwise.
"""
from __future__ import annotations

import json
import re
import sys

ATTACH_RE = re.compile(r"\bwl_surface(?:@|#)(\d+)\.attach\(([^)]*)\)")
COMMIT_RE = re.compile(r"\bwl_surface(?:@|#)(\d+)\.commit\(\)")
BRACKET_RE = re.compile(r"^\[\s*([^\]]+?)\s*\]")


def parse_time(line: str):
    match = BRACKET_RE.match(line)
    if not match:
        return None
    raw = match.group(1)
    try:
        return float(raw)
    except ValueError:
        pass
    # libwayland >= 1.23 prints [HH:MM:SS.ffffff] clock stamps.
    parts = raw.split(":")
    if len(parts) == 3:
        try:
            return int(parts[0]) * 3600 + int(parts[1]) * 60 + float(parts[2])
        except ValueError:
            return None
    return None


def is_non_null_buffer(args: str) -> bool:
    first = args.split(",", 1)[0].strip()
    if first == "":
        return False
    lowered = first.lower()
    if lowered in {"nil", "null", "none", "0", "0x0"}:
        return False
    return True


def find(log_path: str):
    pending = None
    with open(log_path, "r", encoding="utf-8", errors="replace") as f:
        for index, line in enumerate(f, start=1):
            attach = ATTACH_RE.search(line)
            if attach and is_non_null_buffer(attach.group(2)):
                pending = {
                    "surface": attach.group(1),
                    "attach_line": index,
                    "attach_timestamp": parse_time(line),
                    "attach": line.strip(),
                }
                continue
            if pending is None:
                continue
            commit = COMMIT_RE.search(line)
            if commit and commit.group(1) == pending["surface"]:
                out = {
                    "found": True,
                    "surface": "wl_surface#" + pending["surface"],
                    "attach_line": pending["attach_line"],
                    "commit_line": index,
                    "attach_timestamp": pending["attach_timestamp"],
                    "commit_timestamp": parse_time(line),
                    "attach": pending["attach"],
                    "commit": line.strip(),
                }
                return out
    return {"found": False}


def main() -> int:
    if len(sys.argv) != 2:
        print("usage: wl-first-buffer.py <stderr-log>", file=sys.stderr)
        return 2
    try:
        out = find(sys.argv[1])
    except OSError as exc:
        print(json.dumps({"found": False, "error": str(exc)}, separators=(",", ":")))
        return 2
    print(json.dumps(out, separators=(",", ":")))
    return 0 if out.get("found") else 1


if __name__ == "__main__":
    sys.exit(main())
