#!/usr/bin/env python3
"""Descendant CPU accounting for test-run measurements (manual tool).

Usage:
    python3 tests/shell/bench/measure.py --label NAME --out FILE.json \\
        -- <command> [args...]

The wrapper becomes a child subreaper (PR_SET_CHILD_SUBREAPER), spawns
the command, then wait4(-1) reaps the main child AND any orphans
adopted by the wrapper. wait4 rusage for a child includes that child's
own usage plus the descendants it reaped, so summing rusage over every
pid the wrapper directly reaps counts each process exactly once:
processes reaped by intermediate parents are inside their parent's
returned rusage; orphans adopted here are returned directly. The loop
drains until wait4 raises ECHILD, so adopted descendants still running
after the main child exits are waited for and accounted.

PSS is sampled once per second from smaps_rollup over the live tree
and the peak is reported. ``peak_tree_procs_sampled`` is a sampled
live-PID count at the peak instant - it is NOT a process-creation
count (use strace -e execve for exact execve counts).

Interruption: SIGINT/SIGTERM/SIGHUP to the wrapper are forwarded to
the measured child's own process group (the child runs in its own
session), the wrapper keeps reaping until the subtree drains, and
the JSON result is still written (``interrupted_by`` records the
signal; a child that ignores the forwarded signal for 10 s is
SIGKILLed). The wrapper never dies on the signal itself, so an
interrupted measurement is neither lost nor orphaned.

Concurrency / ready-wait / utilization for runner runs are derivable
from the started_at/finished_at/wait_ms fields in results.jsonl; this
tool only supplies wall time, descendant user+system CPU and sampled
peak PSS for the wrapped command.
"""
import argparse
import ctypes
import json
import os
import signal
import sys
import time

libc = ctypes.CDLL("libc.so.6", use_errno=True)
PR_SET_CHILD_SUBREAPER = 36

_forward = {"signum": 0}


def _on_signal(signum, _frame):
    # Record only: the wait4 loop forwards to the child's group,
    # drains, and writes the result. Dying here would orphan the
    # measured subtree and lose the measurement.
    if not _forward["signum"]:
        _forward["signum"] = signum


def pss_of_tree(root):
    ppid = {}
    for name in os.listdir("/proc"):
        if not name.isdigit():
            continue
        try:
            with open(f"/proc/{name}/stat", "rb") as f:
                data = f.read()
            ppid[int(name)] = int(data[data.rindex(b")") + 2:].split()[1])
        except Exception:
            pass
    children = {}
    for pid, pp in ppid.items():
        children.setdefault(pp, []).append(pid)
    seen = set()
    stack = [root]
    while stack:
        p = stack.pop()
        if p in seen:
            continue
        seen.add(p)
        stack.extend(children.get(p, []))
    total = 0
    for pid in seen:
        try:
            with open(f"/proc/{pid}/smaps_rollup") as f:
                for line in f:
                    if line.startswith("Pss:"):
                        total += int(line.split()[1])
                        break
        except Exception:
            pass
    return total, len(seen)


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--label", required=True)
    ap.add_argument("--out", required=True)
    ap.add_argument("cmd", nargs=argparse.REMAINDER)
    a = ap.parse_args()
    cmd = a.cmd[1:] if a.cmd and a.cmd[0] == "--" else a.cmd
    if not cmd:
        print("measure: no command given", file=sys.stderr)
        return 2
    if libc.prctl(PR_SET_CHILD_SUBREAPER, 1, 0, 0, 0) != 0:
        print("prctl subreaper failed", file=sys.stderr)
        return 9
    for sig in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
        signal.signal(sig, _on_signal)
    t0 = time.monotonic()
    pid = os.fork()
    if pid == 0:
        # Own session/group so forwarded signals reach exactly this
        # subtree; default dispositions so the command's own signal
        # handling (if any) starts from a clean state.
        try:
            os.setsid()
        except OSError:
            pass
        for sig in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
            signal.signal(sig, signal.SIG_DFL)
        os.execvp(cmd[0], cmd)
        os._exit(127)
    main_pid = pid
    total_user = total_sys = 0.0
    reaped = 0
    main_status = None
    peak_pss = 0
    peak_n = 0
    last_sample = 0.0
    forwarded = False
    forward_at = 0.0
    escalated = False
    while True:
        try:
            wpid, status, ru = os.wait4(-1, os.WNOHANG)
        except ChildProcessError:
            break
        if wpid == 0:
            if _forward["signum"] and not forwarded:
                forwarded = True
                forward_at = time.monotonic()
                try:
                    os.killpg(main_pid, _forward["signum"])
                except (ProcessLookupError, PermissionError):
                    pass
            elif (forwarded and main_status is None and not escalated
                    and time.monotonic() - forward_at > 10):
                escalated = True
                try:
                    os.killpg(main_pid, signal.SIGKILL)
                except (ProcessLookupError, PermissionError):
                    pass
            now = time.monotonic()
            if now - last_sample >= 1.0:
                last_sample = now
                kb, n = pss_of_tree(main_pid)
                peak_pss = max(peak_pss, kb)
                peak_n = max(peak_n, n)
            time.sleep(0.05)
            continue
        reaped += 1
        total_user += ru.ru_utime
        total_sys += ru.ru_stime
        if wpid == main_pid:
            main_status = status
    wall = time.monotonic() - t0
    if main_status is None:
        rc = -1
    elif os.WIFEXITED(main_status):
        rc = os.WEXITSTATUS(main_status)
    elif os.WIFSIGNALED(main_status):
        rc = -os.WTERMSIG(main_status)
    else:
        rc = -2
    res = {"label": a.label, "cmd": cmd, "rc": rc,
           "interrupted_by": _forward["signum"], "wall_s": round(wall, 2),
           "descendant_user_s": round(total_user, 2),
           "descendant_sys_s": round(total_sys, 2),
           "descendant_cpu_s": round(total_user + total_sys, 2),
           "processes_reaped_by_wrapper": reaped,
           "peak_pss_mb_sampled": round(peak_pss / 1024, 1),
           "peak_tree_procs_sampled": peak_n,
           "method": "subreaper wait4 rusage aggregation (exact for reaped-by-wrapper subtree; PSS sampled 1/s)"}
    with open(a.out, "w") as f:
        json.dump(res, f, indent=1)
    print(json.dumps(res, indent=1))
    if rc >= 0:
        # A child that exits 0 despite the forwarded signal does not
        # turn an interrupted measurement into a success.
        return 128 + _forward["signum"] if _forward["signum"] and rc == 0 else rc
    return 1


if __name__ == "__main__":
    sys.exit(main())
