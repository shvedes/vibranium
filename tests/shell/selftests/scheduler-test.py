#!/usr/bin/env python3
"""Scheduler regressions: budgets, plans, dependency propagation,
cancellation with queued+active targets, and end-to-end mini runs
against synthetic targets in a scratch repo.
"""
import json
import os
import shutil
import signal
import stat
import sys
import tempfile
import threading
import time
import unittest

REPO = os.path.normpath(os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                     "..", "..", ".."))
sys.path.insert(0, os.path.join(REPO, "tests/shell"))

from runner import catalog as catalog_mod
from runner import isolation as isolation_mod
from runner.artifacts import rmtree_force
from runner.scheduler import Scheduler, budgets, compiler_jobs, flatten
from runner.supervisor import verify_group_leader, verify_pid_identity


class BudgetCase(unittest.TestCase):
    def test_compiler_jobs_schedulable_on_two_cpus(self):
        self.assertEqual(compiler_jobs(1), 1)
        self.assertEqual(compiler_jobs(2), 1)
        self.assertEqual(compiler_jobs(4), 2)
        self.assertEqual(compiler_jobs(16), 4)

    def test_explicit_jobs_never_disable_budgets(self):
        slots, budget = budgets(2, 100)
        self.assertEqual(slots, 100)
        self.assertLessEqual(budget, 4)   # at most 2x effective CPUs weighted
        slots, budget = budgets(16, None)
        self.assertEqual((slots, budget), (16, 16))
        slots, budget = budgets(2, None)
        self.assertEqual((slots, budget), (2, 2))


OK_SH = '#!/bin/bash\nprintf "PASS\\ts\\tok\\t\\n" >>"$SHELL_TEST_RESULTS"\n'
FAIL_SH = '#!/bin/bash\nprintf "FAIL\\ts\\tbad\\texpect: 1\\n" >>"$SHELL_TEST_RESULTS"\nexit 1\n'
HANG_SH = '#!/bin/bash\nsleep 60\n'


class RmtreeCase(unittest.TestCase):
    def test_rmtree_never_follows_or_chmods_links(self):
        root = tempfile.mkdtemp(prefix="vb-rmtree-test-")
        self.addCleanup(shutil.rmtree, root, ignore_errors=True)
        outside = os.path.join(root, "outside")
        os.makedirs(outside)
        sentinel = os.path.join(outside, "file.txt")
        with open(sentinel, "w") as fh:
            fh.write("keep\n")
        os.chmod(sentinel, 0o640)
        os.chmod(outside, 0o750)

        tree = os.path.join(root, "tree")
        os.makedirs(os.path.join(tree, "sub"))
        os.symlink(outside, os.path.join(tree, "link-dir"))
        os.link(sentinel, os.path.join(tree, "hard-file"))
        rmtree_force(tree)
        self.assertFalse(os.path.exists(tree))
        self.assertEqual(stat.S_IMODE(os.stat(outside).st_mode), 0o750)
        self.assertEqual(stat.S_IMODE(os.stat(sentinel).st_mode), 0o640,
                         "cleanup chmodded an outside file through a hard link")
        with open(sentinel) as fh:
            self.assertEqual(fh.read(), "keep\n")

    def test_rmtree_of_a_symlinked_root_removes_only_the_link(self):
        root = tempfile.mkdtemp(prefix="vb-rmtree-link-")
        self.addCleanup(shutil.rmtree, root, ignore_errors=True)
        outside = os.path.join(root, "outside")
        os.makedirs(outside)
        sentinel = os.path.join(outside, "file.txt")
        with open(sentinel, "w") as fh:
            fh.write("keep\n")
        os.chmod(outside, 0o755)
        os.chmod(sentinel, 0o640)
        link = os.path.join(root, "root-link")
        os.symlink(outside, link)
        rmtree_force(link)
        self.assertFalse(os.path.lexists(link))
        self.assertTrue(os.path.isdir(outside))
        self.assertEqual(stat.S_IMODE(os.stat(outside).st_mode), 0o755)
        self.assertEqual(stat.S_IMODE(os.stat(sentinel).st_mode), 0o640)


class IdentityCase(unittest.TestCase):
    """A recycled pid/pgid must never verify as a recorded process:
    group signals are gated on pid + start-time (+ pgid/cmdline)."""

    def test_starttime_mismatch_never_verifies(self):
        # /proc now shows pid 4242 started at 999 in its own group —
        # a different process reusing the recorded pid/pgid.
        fake_stat = lambda pid: (1, 4242, 999)
        fake_cmd = lambda pid: b"python3\x00-m\x00runner.supervisor\x00"
        self.assertFalse(verify_pid_identity(
            4242, 111, stat_reader=fake_stat, cmdline_reader=fake_cmd))
        self.assertFalse(verify_group_leader(
            4242, 111, expect=b"runner.supervisor",
            stat_reader=fake_stat, cmdline_reader=fake_cmd))

    def test_missing_recorded_starttime_is_unverifiable(self):
        fake_stat = lambda pid: (1, 4242, 999)
        for recorded in (0, None):
            self.assertFalse(verify_pid_identity(
                4242, recorded, stat_reader=fake_stat))

    def test_group_leader_requires_pgid_and_cmdline(self):
        wrong_pgid = lambda pid: (1, 1111, 555)
        self.assertFalse(verify_group_leader(4242, 555, stat_reader=wrong_pgid))
        leader_stat = lambda pid: (1, 4242, 555)
        wrong_cmd = lambda pid: b"sleep\x0060\x00"
        self.assertFalse(verify_group_leader(
            4242, 555, expect=b"runner.supervisor",
            stat_reader=leader_stat, cmdline_reader=wrong_cmd))
        right_cmd = lambda pid: b"python3\x00-m\x00runner.supervisor\x00--job-file\x00x\x00"
        self.assertTrue(verify_group_leader(
            4242, 555, expect=b"runner.supervisor",
            stat_reader=leader_stat, cmdline_reader=right_cmd))

    def test_unreadable_proc_never_verifies(self):
        self.assertFalse(verify_pid_identity(
            4242, 555, stat_reader=lambda pid: None))


class BuildEnvCase(unittest.TestCase):
    def test_hostile_host_env_never_reaches_a_build(self):
        parent = tempfile.mkdtemp(prefix="vb-buildenv-test-")
        self.addCleanup(shutil.rmtree, parent, ignore_errors=True)
        root = isolation_mod.make_private_root(parent, "build")
        hostile = {
            "PATH": "/home/victim/bin:/usr/bin", "HOME": "/fake-home",
            "CFLAGS": "-O0", "CXXFLAGS": "-O0",
            "CPPFLAGS": "-I/victim", "LDFLAGS": "-L/victim",
            "LDLIBS": "-lvictim", "LD_PRELOAD": "/victim/evil.so",
            "LD_LIBRARY_PATH": "/victim/lib", "CC": "victim-cc",
            "WAYLAND_DISPLAY": "victim", "DISPLAY": ":99",
            "DBUS_SESSION_BUS_ADDRESS": "unix:path=/victim/bus",
        }
        env = isolation_mod.build_build_env(hostile, root, token="tok")
        for key in ("CFLAGS", "CXXFLAGS", "CPPFLAGS", "LDFLAGS", "LDLIBS",
                    "LD_PRELOAD", "LD_LIBRARY_PATH", "CC",
                    "WAYLAND_DISPLAY", "DISPLAY", "DBUS_SESSION_BUS_ADDRESS"):
            self.assertNotIn(key, env, f"{key} leaked into the build env")
        self.assertEqual(env["HOME"], os.path.join(root, "home"))
        self.assertTrue(os.path.isdir(env["HOME"]))
        self.assertEqual(env["VB_TEST_TOKEN"], "tok")
        entries = env["PATH"].split(":")
        self.assertNotIn("/home/victim/bin", entries)
        self.assertIn("/usr/bin", entries)


class MiniRunCase(unittest.TestCase):
    def _repo(self):
        root = tempfile.mkdtemp(prefix="vb-sched-test-")
        self.addCleanup(shutil.rmtree, root, ignore_errors=True)
        # The scheduler launches `python3 -m runner.supervisor` with
        # PYTHONPATH=<repo>/tests/shell; link the real package in.
        os.makedirs(os.path.join(root, "tests"))
        os.symlink(os.path.join(REPO, "tests/shell"),
                   os.path.join(root, "tests/shell"))
        for name, body in (("ok.sh", OK_SH), ("fail.sh", FAIL_SH), ("hang.sh", HANG_SH)):
            with open(os.path.join(root, name), "w") as fh:
                fh.write(body)
        return root

    def _target(self, tid, fname, **kw):
        base = dict(id=tid, file=fname, description=tid, category="static-data",
                    mechanisms=["bash"], capabilities=["filesystem"],
                    services=[], artifacts=[], isolation="target",
                    deadline_s=kw.pop("deadline_s", 30), estimate_s=kw.pop("estimate_s", 1),
                    profiles=["headless"])
        base.update(kw)
        return catalog_mod.Target(**base)

    def _catalog(self, root, targets):
        cat = catalog_mod.Catalog(path="catalog.toml", repo_root=root)
        cat.targets = {t.id: t for t in targets}
        cat.profiles = {"headless": {"description": ""}}
        return cat

    def _records(self, results_dir):
        recs = []
        with open(os.path.join(results_dir, "results.jsonl")) as fh:
            for line in fh:
                r = json.loads(line)
                if r.get("type") == "result":
                    recs.append(r)
        return {r["id"]: r for r in recs}

    def test_ok_fail_and_failed_dependency_blocks(self):
        root = self._repo()
        targets = [
            self._target("x/ok", "ok.sh"),
            self._target("x/bad", "fail.sh"),
            self._target("x/child", "ok.sh", needs=["x/bad"]),
        ]
        results = os.path.join(root, "results")
        sched = Scheduler(self._catalog(root, targets), ["x/ok", "x/bad", "x/child"],
                          profile="headless", results_dir=results, jobs_opt=2)
        code = sched.run()
        recs = self._records(results)
        self.assertEqual(recs["x/ok"]["status"], "OK")
        self.assertEqual(recs["x/bad"]["status"], "FAIL")
        self.assertEqual(recs["x/child"]["status"], "BLOCK")
        # BLOCK (dependency) is infrastructure-class and beats FAIL.
        self.assertEqual(code, 2)

    def test_artifact_job_passes_output_selection(self):
        root = self._repo()
        target = self._target("x/one", "ok.sh", artifacts=["a"])
        cat = self._catalog(root, [target])
        cat.artifacts = {"a": catalog_mod.Artifact(
            name="a", component="src/apps/text-editor",
            produces=["tests/te-unit"],
            make_targets=["@BUILD@/tests/te-unit"])}
        results = os.path.join(root, "results")
        sched = Scheduler(cat, ["x/one"], profile="headless",
                          results_dir=results, jobs_opt=1)
        task = sched.tasks["artifact:a"]
        sched._prepare_artifact_job(task)
        with open(task.job_file) as fh:
            argv = json.load(fh)["argv"]
        self.assertEqual(argv[argv.index("--make-target") + 1],
                         "@BUILD@/tests/te-unit")
        self.assertEqual(argv[argv.index("--produces") + 1], "tests/te-unit")

    def test_derived_filenames_are_upload_safe(self):
        # Artifact task ids carry a colon ("artifact:<name>"); derived
        # log/job filenames must not, or upload-artifact rejects the
        # whole results artifact on the hosted runner.
        self.assertEqual(flatten("artifact:file-manager"),
                         "artifact_file-manager")
        self.assertEqual(flatten("qml/calendar-graph"), "qml__calendar-graph")
        root = self._repo()
        target = self._target("x/one", "ok.sh", artifacts=["a"])
        cat = self._catalog(root, [target])
        cat.artifacts = {"a": catalog_mod.Artifact(
            name="a", component="src/apps/text-editor",
            produces=["tests/te-unit"],
            make_targets=["@BUILD@/tests/te-unit"])}
        sched = Scheduler(cat, ["x/one"], profile="headless",
                          results_dir=os.path.join(root, "results"),
                          jobs_opt=1)
        task = sched.tasks["artifact:a"]
        sched._prepare_artifact_job(task)
        for path in (task.log_path, task.job_file, task.result_file):
            self.assertNotIn(":", os.path.basename(path))

    def test_failed_artifact_blocks_dependent_exactly_once(self):
        root = self._repo()
        comp = os.path.join(root, "comp")
        os.makedirs(comp)
        with open(os.path.join(comp, "Makefile"), "w") as fh:
            fh.write("all:\n\t@exit 1\n"
                     "metadata:\n\t@printf 'executables=x\\n'\n"
                     "fingerprint:\n\t@printf 'src=1\\n'\n")
        target = self._target("x/dep", "ok.sh", artifacts=["a"])
        cat = self._catalog(root, [target])
        cat.artifacts = {"a": catalog_mod.Artifact(
            name="a", component="comp", produces=[])}
        results = os.path.join(root, "results")
        sched = Scheduler(cat, ["x/dep"], profile="headless",
                          results_dir=results, jobs_opt=1)
        code = sched.run()
        rows = []
        with open(os.path.join(results, "results.jsonl")) as fh:
            for line in fh:
                rec = json.loads(line)
                if rec.get("type") == "result":
                    rows.append((rec["id"], rec["status"]))
        self.assertEqual(code, 2)
        self.assertEqual(rows, [("x/dep", "BLOCK")])

    def test_failed_artifact_never_runs_unmanaged_fallback_binary(self):
        # A suite that would fall back to an unmanaged dev-build binary
        # must never execute it when the declared artifact build fails:
        # the scheduler BLOCKs the target instead of launching it, so
        # the fallback binary's marker is never written.
        root = self._repo()
        comp = os.path.join(root, "comp")
        os.makedirs(comp)
        with open(os.path.join(comp, "Makefile"), "w") as fh:
            fh.write("all:\n\t@exit 1\n"
                     "metadata:\n\t@printf 'executables=x\\n'\n"
                     "fingerprint:\n\t@printf 'src=1\\n'\n")
        marker = os.path.join(root, "unmanaged-ran.marker")
        unmanaged = os.path.join(
            root, "src", "apps", "fake", "build", "bin", "vb-fake")
        os.makedirs(os.path.dirname(unmanaged))
        with open(unmanaged, "w") as fh:
            fh.write("#!/bin/bash\nprintf 'ran\\n' > '%s'\n" % marker)
        os.chmod(unmanaged, 0o755)
        # Suite in the pre-fix shape: declared env var or, failing
        # that, the unmanaged dev-build binary above.
        with open(os.path.join(root, "unmanaged.sh"), "w") as fh:
            fh.write("#!/bin/bash\n"
                     'BIN="${VB_FAKE_BIN:-%s}"\n' % unmanaged
                     + '"$BIN"\n'
                     + 'printf "PASS\\ts\\tsuite-ran\\t\\n" '
                       '>>"$SHELL_TEST_RESULTS"\n')
        # Precondition: the fallback binary really is there to run.
        self.assertTrue(os.access(unmanaged, os.X_OK))
        target = self._target("x/unmanaged", "unmanaged.sh", artifacts=["a"])
        cat = self._catalog(root, [target])
        cat.artifacts = {"a": catalog_mod.Artifact(
            name="a", component="comp", env_var="VB_FAKE_BIN", produces=[])}
        results = os.path.join(root, "results")
        sched = Scheduler(cat, ["x/unmanaged"], profile="headless",
                          results_dir=results, jobs_opt=1)
        code = sched.run()
        rows = []
        with open(os.path.join(results, "results.jsonl")) as fh:
            for line in fh:
                rec = json.loads(line)
                if rec.get("type") == "result":
                    rows.append((rec["id"], rec["status"]))
        self.assertEqual(code, 2)
        self.assertEqual(rows, [("x/unmanaged", "BLOCK")])
        self.assertTrue(os.path.isfile(unmanaged))
        self.assertFalse(os.path.exists(marker),
                         "unmanaged dev-build binary was executed")

    def test_cancellation_records_queued_and_active(self):
        root = self._repo()
        targets = [
            self._target("x/hang", "hang.sh", deadline_s=60, estimate_s=10),
            self._target("x/queued", "ok.sh", deadline_s=60, estimate_s=1),
        ]
        results = os.path.join(root, "results")

        def cancel_soon():
            time.sleep(1.2)
            os.kill(os.getpid(), signal.SIGTERM)

        t = threading.Thread(target=cancel_soon)
        t.start()
        sched = Scheduler(self._catalog(root, targets), ["x/hang", "x/queued"],
                          profile="headless", results_dir=results, jobs_opt=1)
        code = sched.run()
        t.join(timeout=5)
        recs = self._records(results)
        self.assertEqual(code, 143)
        self.assertEqual(recs["x/hang"]["status"], "CANCELLED")
        self.assertEqual(recs["x/queued"]["status"], "CANCELLED")

    def test_internal_sidecar_accounting_fails_closed(self):
        # A wrapper reporting failed internal checks must never
        # aggregate to success, even when its own exit/rows are clean;
        # zero-check and malformed sidecars fail closed too. The
        # healthy control passes and is not double-counted.
        cases = [
            ("internal-failed",
             '{"kind":"native","checks":10,"failed":3,"skipped":0,'
             '"wrapper_rows":1,"wrapper_failed_rows":0}',
             "FAIL", 1, 3),
            ("zero-checks",
             '{"kind":"native","checks":0,"failed":0,"skipped":0,'
             '"wrapper_rows":1,"wrapper_failed_rows":0}',
             "EMPTY", 2, None),
            ("missing-field",
             '{"kind":"native","checks":10,"failed":0,"skipped":0,'
             '"wrapper_rows":1}',
             "MALFORMED", 2, None),
            ("healthy",
             '{"kind":"native","checks":10,"failed":0,"skipped":0,'
             '"wrapper_rows":1,"wrapper_failed_rows":0}',
             "OK", 0, 10),
        ]
        for name, payload, want_status, want_code, want_total in cases:
            with self.subTest(case=name):
                root = self._repo()
                body = ('#!/bin/bash\n'
                        'printf "PASS\\ts\\twrapper\\t\\n" >>"$SHELL_TEST_RESULTS"\n'
                        f"printf '%s' '{payload}' "
                        '>\"${SHELL_TEST_RESULTS}.internal.json\"\n')
                with open(os.path.join(root, "wrapped.sh"), "w") as fh:
                    fh.write(body)
                results = os.path.join(root, "results")
                sched = Scheduler(
                    self._catalog(root, [self._target("x/wrapped", "wrapped.sh")]),
                    ["x/wrapped"], profile="headless", results_dir=results,
                    jobs_opt=1)
                code = sched.run()
                rec = self._records(results)["x/wrapped"]
                self.assertEqual(code, want_code, rec)
                self.assertEqual(rec["status"], want_status, rec)
                if want_total is not None:
                    if want_status == "OK":
                        self.assertEqual(rec["total_checks"], want_total, rec)
                    else:
                        self.assertEqual(rec["total_failed"], want_total, rec)

    def test_quarantine_is_environment_scoped_and_non_blocking(self):
        root = self._repo()
        targets = [
            self._target("x/bad", "fail.sh", adapter="bash-contract",
                         module="x", level="contract", plane="behavior",
                         owner="app/x"),
        ]
        cat = self._catalog(root, targets)
        entry = {
            "target": "x/bad", "owner": "@maintainer",
            "issue": "https://github.com/shvedes/vibranium/issues/1",
            "evidence": "run 1 job 2", "created": "2026-01-01",
            "expires": "2026-01-10", "platform": catalog_mod.platform_key(),
            "adapter": "bash-contract", "image": "sha256:abc",
        }
        results = os.path.join(root, "results")
        sched = Scheduler(cat, ["x/bad"], profile="headless", results_dir=results,
                          jobs_opt=1, quarantines=[entry],
                          provenance={"image_digest": "sha256:abc"})
        code = sched.run()
        recs = self._records(results)
        self.assertEqual(code, 0)
        self.assertEqual(recs["x/bad"]["status"], "QUARANTINED_FAIL")
        self.assertIn("quarantined target", recs["x/bad"]["reason"])
        # An environment-scoped entry does not apply to another image.
        results2 = os.path.join(root, "results2")
        sched2 = Scheduler(cat, ["x/bad"], profile="headless", results_dir=results2,
                           jobs_opt=1, quarantines=[entry],
                           provenance={"image_digest": "sha256:other"})
        code2 = sched2.run()
        recs2 = self._records(results2)
        self.assertEqual(code2, 1)
        self.assertEqual(recs2["x/bad"]["status"], "FAIL")

    def test_timeout_status(self):
        root = self._repo()
        targets = [self._target("x/hang", "hang.sh", deadline_s=1)]
        results = os.path.join(root, "results")
        sched = Scheduler(self._catalog(root, targets), ["x/hang"],
                          profile="headless", results_dir=results, jobs_opt=1)
        code = sched.run()
        recs = self._records(results)
        self.assertEqual(recs["x/hang"]["status"], "TIMEOUT")
        self.assertEqual(code, 2)


def main():
    loader = unittest.defaultTestLoader
    suite = unittest.TestSuite()
    suite.addTests(loader.loadTestsFromTestCase(BudgetCase))
    suite.addTests(loader.loadTestsFromTestCase(RmtreeCase))
    suite.addTests(loader.loadTestsFromTestCase(IdentityCase))
    suite.addTests(loader.loadTestsFromTestCase(BuildEnvCase))
    suite.addTests(loader.loadTestsFromTestCase(MiniRunCase))
    result = unittest.TextTestRunner(verbosity=2).run(suite)
    out = os.environ.get("SHELL_TEST_RESULTS", "")
    # Fail closed on a zero-case run: success with no cases
    # executed demonstrates nothing.
    ok = result.wasSuccessful() and result.testsRun > 0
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
        with open(out, "a") as fh:
            fh.write(f"{status}\tsummary\tscheduler regressions\t{result.testsRun} cases\n")
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
