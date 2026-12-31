#!/usr/bin/env python3
"""Synthetic per-target supervision regressions.

Each case launches runner.supervisor directly against a synthetic
worker and asserts on the supervisor's result record plus the fate of
processes the worker left behind (identified by pid files the workers
write). The cross-target cases are the mandatory ownership regression:
cleaning up one target must never touch another target's descendants.

Run standalone or through the runner (catalog id runner/supervisor).
"""
import json
import os
import shutil
import signal
import subprocess
import sys
import tempfile
import time
import unittest

REPO = os.path.normpath(os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                     "..", "..", ".."))
sys.path.insert(0, os.path.join(REPO, "tests/shell"))

WORKER = r'''
import os, signal, subprocess, sys, time
mode = sys.argv[1]
pidfile = sys.argv[2] if len(sys.argv) > 2 else ""

def spawn_detached():
    child = subprocess.Popen([sys.executable, "-c",
        "import os,sys,time; open(sys.argv[1],'w').write(str(os.getpid())); time.sleep(60)",
        pidfile], start_new_session=True, env=dict(os.environ))
    # Write now, in the parent: the worker exits right after this
    # and supervisor cleanup can kill the child before its
    # interpreter starts and writes the same pid itself.
    with open(pidfile, "w") as fh: fh.write(str(child.pid))
    return child.pid

def spawn_doublefork():
    # middle child forks the sleeper and exits; sleeper setsids itself
    mid = os.fork()
    if mid == 0:
        gc = os.fork()
        if gc == 0:
            os.setsid()
            with open(pidfile, "w") as fh: fh.write(str(os.getpid()))
            time.sleep(60)
            os._exit(0)
        os._exit(0)
    os.waitpid(mid, 0)

def spawn_envscrubbed():
    child = subprocess.Popen([sys.executable, "-c",
        "import os,sys,time; open(sys.argv[1],'w').write(str(os.getpid())); time.sleep(60)",
        pidfile], start_new_session=True, env={})
    with open(pidfile, "w") as fh: fh.write(str(child.pid))
    return child.pid

if mode == "ok":
    print("hello", flush=True)
elif mode == "fail":
    sys.exit(3)
elif mode == "hang":
    time.sleep(60)
elif mode == "term-ignore":
    signal.signal(signal.SIGTERM, signal.SIG_IGN)
    print("ready", flush=True)
    time.sleep(60)
elif mode == "detached":
    spawn_detached()
elif mode == "detached-hang":
    spawn_detached()
    print("spawned", flush=True)
    time.sleep(60)
elif mode == "doublefork":
    spawn_doublefork()
elif mode == "envscrubbed":
    spawn_envscrubbed()
elif mode == "fork-on-term":
    subprocess.Popen([sys.executable, sys.argv[3], pidfile],
                     start_new_session=True, env=dict(os.environ))
    time.sleep(60)
else:
    sys.exit(9)
'''

FORKER = r'''
import os, signal, sys, time
pidfile = sys.argv[1]

def on_term(*_a):
    gc = os.fork()
    if gc == 0:
        with open(pidfile + ".gc", "w") as fh:
            fh.write(str(os.getpid()))
        time.sleep(60)
        os._exit(0)
    os._exit(0)

signal.signal(signal.SIGTERM, on_term)
with open(pidfile, "w") as fh:
    fh.write(str(os.getpid()))
time.sleep(60)
'''


def pid_alive(pid):
    try:
        with open(f"/proc/{pid}/stat", "rb") as fh:
            data = fh.read()
        state = data[data.rfind(b")") + 2:].split()[0]
        return state != b"Z"
    except Exception:
        return False


class SupervisorCase(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="vb-sup-test-")
        self.worker = os.path.join(self.tmp, "worker.py")
        with open(self.worker, "w") as fh:
            fh.write(WORKER)
        self.forker = os.path.join(self.tmp, "forker.py")
        with open(self.forker, "w") as fh:
            fh.write(FORKER)
        self.counter = 0

    def tearDown(self):
        # Best effort: nothing the supervisor was asked to own should
        # survive; if a bug leaves one, kill it by recorded pid file.
        for name in os.listdir(self.tmp):
            if name.endswith(".pid"):
                try:
                    pid = int(open(os.path.join(self.tmp, name)).read())
                    if pid_alive(pid):
                        os.kill(pid, signal.SIGKILL)
                except Exception:
                    pass
        shutil.rmtree(self.tmp, ignore_errors=True)

    def launch(self, mode, deadline=10, grace=0.6, pidfile_name="child.pid",
               extra_argv=None, env_token="tok"):
        self.counter += 1
        tag = f"{mode}-{self.counter}"
        pidfile = os.path.join(self.tmp, pidfile_name)
        log = os.path.join(self.tmp, tag + ".log")
        result = os.path.join(self.tmp, tag + ".result.json")
        jobfile = os.path.join(self.tmp, tag + ".job.json")
        argv = extra_argv or [sys.executable, self.worker, mode, pidfile]
        token = f"{tag}-{env_token}-{os.getpid()}"
        env = {"PATH": os.environ.get("PATH", "/usr/bin:/bin"),
               "VB_TEST_TOKEN": token}
        job = {"id": tag, "argv": argv, "env": env, "cwd": self.tmp,
               "log_path": log, "result_path": result,
               "deadline_s": deadline, "grace_s": grace, "token": token}
        with open(jobfile, "w") as fh:
            json.dump(job, fh)
        proc = subprocess.Popen(
            [sys.executable, "-m", "runner.supervisor", "--job-file", jobfile],
            cwd=REPO, env={"PATH": env["PATH"], "PYTHONPATH": os.path.join(REPO, "tests/shell")},
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
            start_new_session=True)
        return proc, result, pidfile, job

    def result(self, proc, result_path, timeout=20):
        proc.wait(timeout=timeout)
        with open(result_path) as fh:
            return json.load(fh)

    def child_pid(self, pidfile, timeout=5):
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            if os.path.isfile(pidfile):
                try:
                    return int(open(pidfile).read())
                except ValueError:
                    pass
            time.sleep(0.02)
        self.fail(f"worker never wrote pidfile {pidfile}")

    def test_01_successful_worker(self):
        proc, res, _pf, _j = self.launch("ok")
        rec = self.result(proc, res)
        self.assertEqual(rec["worker_rc"], 0)
        self.assertTrue(rec["cleanup_ok"])

    def test_02_failing_worker(self):
        proc, res, _pf, _j = self.launch("fail")
        rec = self.result(proc, res)
        self.assertEqual(rec["worker_rc"], 3)
        self.assertTrue(rec["cleanup_ok"])

    def test_03_hanging_worker_times_out(self):
        proc, res, _pf, _j = self.launch("hang", deadline=0.6)
        rec = self.result(proc, res)
        self.assertTrue(rec["timed_out"])
        self.assertTrue(rec["cleanup_ok"])

    def test_04_sigterm_ignoring_worker_is_killed(self):
        proc, res, _pf, _j = self.launch("term-ignore", deadline=0.8, grace=0.5)
        rec = self.result(proc, res)
        self.assertTrue(rec["timed_out"])
        self.assertTrue(rec["cleanup_ok"])
        self.assertFalse(pid_alive(rec["worker_pid"]))

    def test_05_detached_child(self):
        proc, res, pf, _j = self.launch("detached")
        child = self.child_pid(pf)
        rec = self.result(proc, res)
        self.assertEqual(rec["worker_rc"], 0)
        self.assertTrue(rec["cleanup_ok"])
        self.assertFalse(pid_alive(child), "detached child survived its target")

    def test_06_double_forked_child(self):
        proc, res, pf, _j = self.launch("doublefork")
        child = self.child_pid(pf)
        rec = self.result(proc, res)
        self.assertTrue(rec["cleanup_ok"])
        self.assertFalse(pid_alive(child), "double-forked child survived")

    def test_07_environment_scrubbed_detached_child(self):
        proc, res, pf, _j = self.launch("envscrubbed")
        child = self.child_pid(pf)
        rec = self.result(proc, res)
        self.assertTrue(rec["cleanup_ok"])
        self.assertFalse(pid_alive(child), "env-scrubbed child survived")

    def test_08_09_cross_target_ownership(self):
        # Two concurrent targets. A exits at once leaving a detached
        # sleeper; B stays active (its worker hangs) with its own
        # detached slee, so B must be untouched by A's cleanup.
        proc_a, res_a, pf_a, _ja = self.launch("detached", pidfile_name="a.pid")
        proc_b, res_b, pf_b, _jb = self.launch("detached-hang", pidfile_name="b.pid", deadline=30)
        child_a = self.child_pid(pf_a)
        child_b = self.child_pid(pf_b)
        rec_a = self.result(proc_a, res_a)
        self.assertTrue(rec_a["cleanup_ok"])
        self.assertFalse(pid_alive(child_a), "target A descendant survived A cleanup")
        self.assertTrue(pid_alive(child_b),
                        "target B descendant was killed by target A cleanup (cross-target kill!)")
        proc_b.send_signal(signal.SIGTERM)
        rec_b = self.result(proc_b, res_b)
        self.assertTrue(rec_b["cleanup_ok"])
        self.assertFalse(pid_alive(child_b), "target B descendant survived B cleanup")

    def test_10_interruption_cleans_active_worker(self):
        proc2, res2, _pf2, _j2 = self.launch("hang", deadline=30)
        time.sleep(0.4)
        proc2.send_signal(signal.SIGTERM)
        rec = self.result(proc2, res2)
        self.assertEqual(rec.get("cancelled_by"), signal.SIGTERM)
        self.assertTrue(rec["cleanup_ok"])
        self.assertFalse(pid_alive(rec["worker_pid"]))

    def test_11_supervisor_failure_fallback(self):
        # Kill the supervisor itself: descendants escape to init. The
        # scheduler's demonstrably-owned fallback (recorded pgid +
        # unique token) must still find and clean this run's child,
        # and only this run's child.
        proc, res, pf, job = self.launch("detached-hang", pidfile_name="esc.pid", env_token="escapeme", deadline=30)
        child = self.child_pid(pf)
        # Wait for the started record so the fallback has an identity.
        deadline = time.monotonic() + 5
        started = None
        while time.monotonic() < deadline:
            if os.path.isfile(res):
                try:
                    started = json.load(open(res))
                    if started.get("state") == "started":
                        break
                except Exception:
                    pass
            time.sleep(0.02)
        self.assertIsNotNone(started)
        proc.kill()  # SIGKILL the supervisor: no result will be written
        proc.wait(timeout=5)
        self.assertTrue(pid_alive(child), "fixture broken: child should have escaped")
        from runner.scheduler import Scheduler
        fake = type("T", (), {})()
        fake.started_record = started
        fake.token = job["token"]
        Scheduler.__new__(Scheduler)._fallback_sweep(fake)
        self.assertFalse(pid_alive(child), "fallback sweep missed the escaped descendant")

    def test_13_descendant_forks_during_termination(self):
        pidfile = os.path.join(self.tmp, "fot.pid")
        proc, res, pf, _j = self.launch(
            "fork-on-term", deadline=1.0, grace=0.8, pidfile_name="fot.pid",
            extra_argv=[sys.executable, self.worker, "fork-on-term", pidfile,
                        self.forker])
        self.child_pid(pf)
        gcfile = pidfile + ".gc"
        deadline = time.monotonic() + 10
        grandchild = None
        while time.monotonic() < deadline:
            if os.path.isfile(gcfile):
                try:
                    grandchild = int(open(gcfile).read())
                    break
                except ValueError:
                    pass
            time.sleep(0.02)
        self.assertIsNotNone(grandchild, "the TERM handler never forked a grandchild")
        rec = self.result(proc, res)
        self.assertTrue(rec["cleanup_ok"])
        self.assertFalse(pid_alive(grandchild),
                         "a grandchild forked during termination survived")

    def test_12_repeated_cancellation(self):
        for i in range(3):
            proc, res, _pf, _j = self.launch("hang", deadline=30,
                                             pidfile_name=f"rep{i}.pid")
            time.sleep(0.25)
            proc.send_signal(signal.SIGTERM)
            rec = self.result(proc, res)
            self.assertTrue(rec["cleanup_ok"], f"round {i}: cleanup incomplete")
            self.assertFalse(pid_alive(rec["worker_pid"]))

    def test_14_worker_group_requires_verified_identity(self):
        # killpg(worker_pgid) must be skipped when the worker leader's
        # recorded start-time no longer verifies (recycled pid/pgid
        # or already reaped): the per-pid/adopted sweep covers those.
        import types
        from unittest import mock

        import runner.supervisor as sup_mod

        sup = sup_mod.Supervisor({"id": "identity"})
        sup.worker = types.SimpleNamespace(pid=424242)
        sup.worker_pgid = 424242
        sup.identity = {424242: 111}
        with mock.patch.object(sup_mod, "proc_stat",
                               return_value=(1, 424242, 999)), \
             mock.patch("os.killpg") as killpg:
            self.assertFalse(sup._signal_worker_group(signal.SIGTERM))
            killpg.assert_not_called()
        with mock.patch.object(sup_mod, "proc_stat",
                               return_value=(1, 424242, 111)), \
             mock.patch("os.killpg") as killpg:
            self.assertTrue(sup._signal_worker_group(signal.SIGTERM))
            killpg.assert_called_once_with(424242, signal.SIGTERM)
        sup.identity = {424242: 0}   # never recorded: unverifiable
        with mock.patch.object(sup_mod, "proc_stat",
                               return_value=(1, 424242, 111)), \
             mock.patch("os.killpg") as killpg:
            self.assertFalse(sup._signal_worker_group(signal.SIGKILL))
            killpg.assert_not_called()

    def test_spawn_failure(self):
        proc, res, _pf, _j = self.launch("ok", extra_argv=["/nonexistent/vb-nope-binary"])
        rec = self.result(proc, res)
        self.assertEqual(rec.get("status"), "spawn_error")


def main():
    suite = unittest.defaultTestLoader.loadTestsFromTestCase(SupervisorCase)
    runner = unittest.TextTestRunner(verbosity=2, stream=sys.stdout)
    result = runner.run(suite)
    out = os.environ.get("SHELL_TEST_RESULTS", "")
    # Fail closed on a zero-case run: success with no cases
    # executed demonstrates nothing.
    ok = result.wasSuccessful() and result.testsRun > 0
    if not ok:
        for test, trace in result.failures + result.errors:
            print(f"FAIL: {test}\n{trace}", flush=True)
    if out:
        status = "PASS" if ok else "FAIL"
        try:
            from runner.collector import write_internal_counts
            write_internal_counts(
                out, kind="selftest", checks=result.testsRun,
                failed=len(result.failures) + len(result.errors),
                skipped=len(result.skipped), wrapper_rows=1,
                wrapper_failed_rows=0 if ok else 1)
        except OSError:
            pass
        detail = f"{result.testsRun} supervisor cases, {len(result.failures)} failures, {len(result.errors)} errors"
        with open(out, "a") as fh:
            fh.write(f"{status}\tsummary\tper-target supervisor regressions\t{detail}\n")
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
