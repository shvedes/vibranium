#!/usr/bin/env python3
"""Sum smaps_rollup over a process group.

Usage:
  pss.py <pid> [--group] [--json]

The default treats <pid> as the process-group leader (a launch made with
setsid() has pgid == pid). --group is accepted for clarity. The JSON object
reports summed PSS, Private_Dirty, Rss, the member pids, live threads and the
number of child processes (group members other than the leader).
"""
from __future__ import annotations

import argparse
import json
import os
import sys


def proc_stat(pid: int):
    try:
        with open(f"/proc/{pid}/stat", "r", encoding="utf-8", errors="replace") as f:
            raw = f.read()
    except OSError:
        return None
    # comm is parenthesized and can contain spaces; parse after its last ')'
    close = raw.rfind(")")
    if close < 0:
        return None
    rest = raw[close + 2 :].split()
    if len(rest) < 20:
        return None
    # fields after comm: state=0, ppid=1, pgrp=2, session=3
    try:
        return {
            "state": rest[0],
            "ppid": int(rest[1]),
            "pgrp": int(rest[2]),
            "session": int(rest[3]),
        }
    except ValueError:
        return None


def group_members(pgid: int):
    members = []
    for entry in os.listdir("/proc"):
        if not entry.isdigit():
            continue
        pid = int(entry)
        stat = proc_stat(pid)
        if stat is not None and stat["pgrp"] == pgid and stat["state"] != "Z":
            members.append(pid)
    return sorted(members)


def read_rollup(pid: int):
    values = {"pss_kib": 0, "private_dirty_kib": 0, "rss_kib": 0}
    try:
        with open(f"/proc/{pid}/smaps_rollup", "r", encoding="utf-8", errors="replace") as f:
            for line in f:
                key, _, rest = line.partition(":")
                if key == "Pss":
                    values["pss_kib"] += int(rest.split()[0])
                elif key == "Private_Dirty":
                    values["private_dirty_kib"] += int(rest.split()[0])
                elif key == "Rss":
                    values["rss_kib"] += int(rest.split()[0])
    except (OSError, ValueError, IndexError):
        pass
    return values


def thread_count(pid: int) -> int:
    try:
        with open(f"/proc/{pid}/status", "r", encoding="utf-8", errors="replace") as f:
            for line in f:
                if line.startswith("Threads:"):
                    return int(line.split()[1])
    except (OSError, ValueError, IndexError):
        pass
    try:
        return len(os.listdir(f"/proc/{pid}/task"))
    except OSError:
        return 0


def sample(pid: int):
    pgid = pid
    stat = proc_stat(pid)
    if stat is not None:
        pgid = stat["pgrp"]
    members = group_members(pgid)
    if not members:
        # The leader may already be gone; use the requested pid if it exists.
        if os.path.isdir(f"/proc/{pid}"):
            members = [pid]
    out = {
        "pgid": pgid,
        "processes": members,
        "pss_kib": 0,
        "private_dirty_kib": 0,
        "rss_kib": 0,
        "threads": 0,
        "children": max(0, len(members) - 1),
    }
    for member in members:
        rollup = read_rollup(member)
        for key in ("pss_kib", "private_dirty_kib", "rss_kib"):
            out[key] += rollup[key]
        out["threads"] += thread_count(member)
    return out


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("pid", type=int)
    parser.add_argument("--group", action="store_true", help="treat pid as the process-group id")
    parser.add_argument("--json", action="store_true", help="print one JSON object")
    args = parser.parse_args()
    out = sample(args.pid)
    if args.json:
        print(json.dumps(out, separators=(",", ":")))
    else:
        print(
            "pss={pss_kib}KiB private_dirty={private_dirty_kib}KiB rss={rss_kib}KiB "
            "threads={threads} children={children} processes={processes}".format(**out)
        )
    return 0


if __name__ == "__main__":
    sys.exit(main())
