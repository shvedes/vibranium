"""Per-target process supervisor.

One supervisor process per scheduled target (artifact builds included).
The supervisor is a Linux child subreaper: orphaned descendants of its
worker — daemonized, double-forked, setsid'd, environment-scrubbed —
reparent to it, and it alone reaps them. The central scheduler never
sweeps this target's descendants because of another target, and vice
versa: ownership follows the supervisor boundary, not process names,
environment strings or process-group membership alone. (An environment
token is carried for diagnostics and for the run-level fallback if a
supervisor itself dies unexpectedly; it is never the ownership proof.)

The scheduler communicates through a job JSON file and collects one
result JSON file. The supervisor is expected to write that result even
on spawn failure, timeout and signals; a missing result after the
supervisor's death is how the scheduler recognizes CRASH.

Cleanup escalation is bounded: SIGTERM to the worker's process group
and to every known descendant (pid + start-time identity verified
before signalling), a grace period, then SIGKILL, then an adoption
sweep of anything reparented to this supervisor. A target is only
reported clean when no live owned descendant remains.
"""
from __future__ import annotations

import argparse
import ctypes
import json
import os
import select
import signal
import subprocess
import sys
import time

PR_SET_CHILD_SUBREAPER = 36

_cancel_signum = 0


def _on_signal(signum, _frame):
    global _cancel_signum
    _cancel_signum = signum


def become_subreaper():
    try:
        libc = ctypes.CDLL(None, use_errno=True)
        return libc.prctl(PR_SET_CHILD_SUBREAPER, 1, 0, 0, 0) == 0
    except Exception:
        return False


def proc_stat(pid):
    """(ppid, pgrp, starttime) for pid, or None."""
    try:
        with open(f"/proc/{pid}/stat", "rb") as fh:
            data = fh.read()
    except OSError:
        return None
    # comm may contain spaces/parens; fields follow the last ')'.
    rest = data[data.rfind(b")") + 2:].split()
    try:
        return int(rest[1]), int(rest[2]), int(rest[19]) if len(rest) > 19 else 0
    except (ValueError, IndexError):
        return None


def proc_cmdline(pid):
    """Raw /proc/<pid>/cmdline bytes, or None if unavailable."""
    try:
        with open(f"/proc/{pid}/cmdline", "rb") as fh:
            return fh.read()
    except OSError:
        return None


def verify_pid_identity(pid, starttime, *, expect=None, pgid=None,
                        stat_reader=None, cmdline_reader=None):
    """True only if `pid` is demonstrably the process recorded earlier.

    Requires: a recorded (non-zero) start-time that still matches
    /proc, an optional expected process-group id, and an optional
    cmdline substring (`expect`, str or bytes). A missing/unreadable
    /proc entry, a start-time of 0/None (nothing was ever recorded),
    or any mismatch returns False: unverifiable ownership is failed
    ownership, so callers must not signal on pid/pgid alone. The
    readers are injectable for tests simulating a recycled pid.
    """
    if not pid or not starttime:
        return False
    stat = (stat_reader or proc_stat)(pid)
    if stat is None:
        return False
    _ppid, pgrp, start = stat
    if start != starttime:
        return False
    if pgid is not None and pgrp != pgid:
        return False
    if expect is not None:
        cmd = (cmdline_reader or proc_cmdline)(pid)
        if cmd is None:
            return False
        want = expect.encode() if isinstance(expect, str) else expect
        if want not in cmd:
            return False
    return True


def verify_group_leader(pid, starttime, *, expect=None,
                        stat_reader=None, cmdline_reader=None):
    """Identity check for signalling a whole process group by leader pid.

    The group is signalled only when the leader (pgid == pid for
    setsid/session leaders) still carries the recorded start-time
    (and cmdline expectation, when given)."""
    return verify_pid_identity(pid, starttime, expect=expect, pgid=pid,
                               stat_reader=stat_reader,
                               cmdline_reader=cmdline_reader)


def proc_table():
    out = {}
    for name in os.listdir("/proc"):
        if not name.isdigit():
            continue
        stat = proc_stat(int(name))
        if stat is not None:
            out[int(name)] = stat
    return out


def descendants_of(root, table):
    children = {}
    for pid, (ppid, _pgid, _start) in table.items():
        children.setdefault(ppid, []).append(pid)
    seen = []
    stack = [root]
    visited = {root}
    while stack:
        pid = stack.pop()
        for child in children.get(pid, []):
            if child not in visited:
                visited.add(child)
                seen.append(child)
                stack.append(child)
    return seen


def is_zombie(pid):
    try:
        with open(f"/proc/{pid}/stat", "rb") as fh:
            data = fh.read()
        state = data[data.rfind(b")") + 2:].split()[0]
        return state == b"Z"
    except Exception:
        return False


def alive_identities(identities):
    """identities: {pid: starttime}. Returns those still live (not zombie)."""
    live = {}
    for pid, start in identities.items():
        stat = proc_stat(pid)
        if stat is None:
            continue
        if not start or stat[2] != start:
            continue  # pid recycled (or identity never recorded): not ours
        if is_zombie(pid):
            continue
        live[pid] = stat[2]
    return live


def signal_identities(identities, sig):
    for pid, start in list(identities.items()):
        stat = proc_stat(pid)
        if stat is None:
            continue
        if not start or stat[2] != start:
            continue
        try:
            os.kill(pid, sig)
        except (ProcessLookupError, PermissionError):
            pass


def reap_adopted(worker=None):
    """Reap children reparented to us. If the worker itself is reaped
    here, hand its decoded exit status back to the Popen object so a
    failing worker is never misreported as exit 0."""
    reaped = []
    while True:
        try:
            pid, status = os.waitpid(-1, os.WNOHANG)
        except ChildProcessError:
            break
        if pid <= 0:
            break
        if worker is not None and pid == worker.pid and worker.returncode is None:
            worker.returncode = os.waitstatus_to_exitcode(status)
        else:
            reaped.append(pid)
    return reaped


def write_json_atomic(path, record):
    tmp = path + f".tmp-{os.getpid()}"
    with open(tmp, "w") as fh:
        json.dump(record, fh, sort_keys=True)
        fh.write("\n")
    os.replace(tmp, path)


class Supervisor:
    def __init__(self, job):
        self.job = job
        self.worker = None
        self.worker_pidfd = None
        self.worker_pgid = None
        self.identity = {}   # pid -> starttime for worker + known descendants
        self.cancelled_by = 0
        self.timed_out = False

    # -- lifecycle -----------------------------------------------------
    def start(self):
        job = self.job
        log_fh = open(job["log_path"], "ab", buffering=0)
        try:
            self.worker = subprocess.Popen(
                job["argv"],
                stdin=subprocess.DEVNULL,
                stdout=log_fh,
                stderr=subprocess.STDOUT,
                cwd=job.get("cwd") or None,
                env=job.get("env") or None,
                start_new_session=True,
                close_fds=True,
            )
        finally:
            log_fh.close()
        self.worker_pgid = self.worker.pid  # setsid: pgid == pid
        stat = proc_stat(self.worker.pid)
        self.identity[self.worker.pid] = stat[2] if stat else 0
        try:
            self.worker_pidfd = os.pidfd_open(self.worker.pid)
        except (AttributeError, OSError):
            self.worker_pidfd = None
        write_json_atomic(job["result_path"], {
            "id": job["id"], "state": "started",
            "worker_pid": self.worker.pid, "worker_pgid": self.worker_pgid,
            "worker_starttime": self.identity.get(self.worker.pid, 0),
            "token": job.get("token", ""),
            "supervisor_pid": os.getpid(),
        })

    def refresh_descendants(self):
        table = proc_table()
        for pid in descendants_of(self.worker.pid, table):
            if pid not in self.identity:
                self.identity[pid] = table[pid][2]
        # Process-group members even if reparented within our boundary.
        for pid, (_ppid, pgid, start) in table.items():
            if pgid == self.worker_pgid and pid not in self.identity:
                self.identity[pid] = start
        # Anything adopted by us belongs to this target by construction.
        for pid, (ppid, _pgid, start) in table.items():
            if ppid == os.getpid() and pid != self.worker.pid and pid not in self.identity:
                self.identity[pid] = start
        return table

    def wait_worker(self, deadline):
        """Poll worker until exit, deadline, or cancellation."""
        poller = None
        if self.worker_pidfd is not None:
            poller = select.poll()
            poller.register(self.worker_pidfd, select.POLLIN)
        while True:
            rc = self.worker.poll()
            if rc is not None:
                return rc
            if _cancel_signum:
                self.cancelled_by = _cancel_signum
                return None
            now = time.monotonic()
            if now >= deadline:
                self.timed_out = True
                return None
            timeout_ms = max(1, min(50, int((deadline - now) * 1000)))
            if poller is not None:
                try:
                    poller.poll(timeout_ms)
                except InterruptedError:
                    pass
            else:
                time.sleep(min(0.05, timeout_ms / 1000.0))

    def _signal_worker_group(self, sig):
        """killpg(worker_pgid) only if the worker leader's identity
        (pid + recorded start-time, leader of its group) still
        verifies. A reaped/dead or unverifiable worker means the
        pgid may have been recycled: skip the group signal and let
        the verified per-pid / adopted sweep below do the work."""
        if self.worker is None or not self.worker_pgid:
            return False
        start = self.identity.get(self.worker.pid, 0)
        if not verify_group_leader(self.worker.pid, start):
            return False
        try:
            os.killpg(self.worker_pgid, sig)
        except (ProcessLookupError, PermissionError):
            pass
        return True

    def terminate_tree(self, grace_s):
        """Bounded TERM -> grace -> KILL over our owned tree, then sweep."""
        self.refresh_descendants()
        # Group first (catches members we did not snapshot), then pids
        # with verified identity.
        self._signal_worker_group(signal.SIGTERM)
        signal_identities(self.identity, signal.SIGTERM)

        deadline = time.monotonic() + grace_s
        while time.monotonic() < deadline:
            if self.worker.poll() is None:
                pass
            self.refresh_descendants()
            if not alive_identities(self.identity):
                break
            reap_adopted(self.worker)
            time.sleep(0.02)

        # Escalate.
        self._signal_worker_group(signal.SIGKILL)
        self.refresh_descendants()
        signal_identities(alive_identities(self.identity), signal.SIGKILL)

        deadline = time.monotonic() + 2.0
        while time.monotonic() < deadline:
            if self.worker.poll() is None:
                pass
            reap_adopted(self.worker)
            self.refresh_descendants()
            if not alive_identities(self.identity):
                break
            signal_identities(alive_identities(self.identity), signal.SIGKILL)
            time.sleep(0.02)

        # Final adoption sweep: anything reparented to this supervisor
        # is this target's descendant, whatever it did to its parent
        # chain, session or environment. Bounded rounds.
        for _ in range(5):
            reap_adopted(self.worker)
            self.refresh_descendants()
            live = alive_identities(self.identity)
            if not live:
                break
            signal_identities(live, signal.SIGTERM)
            time.sleep(0.2)
            live = alive_identities(self.identity)
            if live:
                signal_identities(live, signal.SIGKILL)
            time.sleep(0.05)
        reap_adopted(self.worker)
        if self.worker.poll() is None:
            try:
                self.worker.wait(timeout=2)
            except subprocess.TimeoutExpired:
                pass
        reap_adopted(self.worker)
        self.refresh_descendants()
        return not alive_identities(self.identity)

    def run(self):
        job = self.job
        t0 = time.monotonic()
        deadline = t0 + float(job.get("deadline_s") or 120)
        grace_s = float(job.get("grace_s") or 2.0)
        record = {"id": job["id"], "state": "finished",
                  "supervisor_pid": os.getpid(), "token": job.get("token", "")}
        try:
            self.start()
        except OSError as exc:
            record.update(status="spawn_error", error=str(exc),
                          worker_rc=None, cleanup_ok=True,
                          duration_ms=int((time.monotonic() - t0) * 1000))
            write_json_atomic(job["result_path"], record)
            return 0

        rc = self.wait_worker(deadline)
        reason = "exited"
        if rc is None:
            if self.timed_out:
                reason = "timeout"
            elif self.cancelled_by:
                reason = "cancelled"
            else:
                reason = "cancelled"
        # Whether the worker exited on its own or we are tearing it
        # down, descendants it left behind are still ours to clean:
        # daemonized services reparented to this subreaper.
        cleanup_ok = self.terminate_tree(grace_s if rc is None else 1.0)
        worker_rc = self.worker.poll()
        if worker_rc is None:
            cleanup_ok = False
        record.update(
            worker_pid=self.worker.pid, worker_pgid=self.worker_pgid,
            worker_rc=worker_rc, reason=reason,
            timed_out=self.timed_out, cancelled_by=self.cancelled_by,
            cleanup_ok=bool(cleanup_ok),
            duration_ms=int((time.monotonic() - t0) * 1000),
        )
        write_json_atomic(job["result_path"], record)
        return 0 if cleanup_ok else 3


def main(argv=None):
    ap = argparse.ArgumentParser()
    ap.add_argument("--job-file", required=True)
    a = ap.parse_args(argv)
    with open(a.job_file) as fh:
        job = json.load(fh)
    signal.signal(signal.SIGINT, _on_signal)
    signal.signal(signal.SIGTERM, _on_signal)
    # Ignore SIGHUP-driven death mid-cleanup of our own tree only if the
    # parent scheduler asks; default action would orphan the tree.
    signal.signal(signal.SIGHUP, _on_signal)
    if not become_subreaper():
        # Without subreaper semantics detached-descendant ownership
        # cannot be guaranteed; say so in the result rather than
        # silently weakening the boundary.
        job["subreaper_failed"] = True
    sup = Supervisor(job)
    rc = sup.run()
    if job.get("subreaper_failed"):
        # Still wrote a result; flag it for the scheduler.
        try:
            with open(job["result_path"]) as fh:
                record = json.load(fh)
            record["subreaper_failed"] = True
            write_json_atomic(job["result_path"], record)
        except Exception:
            pass
        return 4
    return rc


if __name__ == "__main__":
    sys.exit(main())
