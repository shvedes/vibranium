"""Dependency-aware, resource-aware scheduling and supervision.

The scheduler owns: the execution plan (targets + artifact builds),
concurrency/resource budgets, per-target private services (a session
bus), supervisor processes, and cancellation. It never cleans up a
target's descendants itself in the normal path — that is the
supervisor's boundary (see supervisor.py). The only scheduler-side
sweep is the run-level fallback for a supervisor that died without a
result, and it only touches processes demonstrably owned by this run
(threads/recorded pgid + this run's per-target token).
"""
from __future__ import annotations

import json
import os
import shutil
import signal
import subprocess
import sys
import tempfile
import time

# supervisor.py is import-safe in-process: its top level is imports,
# constants and definitions only (main is argv-driven and guarded
# by __main__), verified by importing it without side effects. The
# scheduler therefore reuses its single /proc identity implementation
# instead of carrying a second copy of proc parsing here.
from . import artifacts as artifacts_mod
from . import catalog as catalog_mod
from . import collector as collector_mod
from . import isolation as isolation_mod
from .supervisor import is_zombie, proc_stat, verify_group_leader, verify_pid_identity

# Canonical rmtree_force lives in artifacts.py (the single
# symlink/hardlink-safe implementation); this alias only preserves
# the historical `runner.scheduler.rmtree_force` import path.
rmtree_force = artifacts_mod.rmtree_force

_cancel = {"signum": 0, "at": 0.0}


def _on_signal(signum, _frame):
    if _cancel["signum"] == 0:
        _cancel["signum"] = signum
        _cancel["at"] = time.monotonic()


def effective_cpus():
    """ min(affinity, cgroup v1/v2 quota) — never bare nproc. """
    try:
        cpus = len(os.sched_getaffinity(0))
    except Exception:
        cpus = os.cpu_count() or 1
    quota = None
    try:
        with open("/sys/fs/cgroup/cpu.max") as fh:
            parts = fh.read().split()
        if parts and parts[0] != "max":
            quota = int(parts[0]) / int(parts[1])
    except Exception:
        pass
    if quota is None:
        try:
            with open("/sys/fs/cgroup/cpu/cpu.cfs_quota_us") as fh:
                q = int(fh.read())
            with open("/sys/fs/cgroup/cpu/cpu.cfs_period_us") as fh:
                p = int(fh.read())
            if q > 0 and p > 0:
                quota = q / p
        except Exception:
            pass
    if quota is not None and quota > 0:
        cpus = min(cpus, max(1, int(quota + 0.999)))
    return max(1, cpus)


def compiler_jobs(cpus):
    """Builds stay schedulable on a 2-CPU runner."""
    if cpus <= 2:
        return 1
    if cpus <= 4:
        return 2
    return 4


def budgets(cpus, jobs_opt):
    """Resource policy, with the quantities kept separate:

    - ``slots``: maximum concurrently executing tasks. The default is
      the effective CPU count (bounded 1..16); an explicit ``--jobs``
      replaces it, so the concurrency limit a user asks for is the
      limit they get. Slots are also the memory bound: at most this
      many suites (each a bounded supervisor tree) exist at once.
    - ``budget``: weighted CPU units. A task's weight is its
      *estimated simultaneous CPU consumption*, not its duration:
      most suites saturate roughly one core while waiting on
      animation clocks, polls and protocol handshakes, so they weigh
      1 however long they run; only measured multi-core workloads
      (the native File Manager backend run, media encode) weigh 2.
      Artifact builds weigh ``compiler_jobs(cpus)`` - the parallelism
      their make invocation will actually use - and remain serialised
      (one build at a time), so compilation cannot oversubscribe.
    - ``compiler_jobs`` (separate function): make -j for artifact
      builds, derived from effective CPUs only.

    An explicit ``--jobs`` may raise the weighted budget to at most
    2x effective CPUs; it never disables the accounting. Ready tasks
    that do not fit the remaining budget are skipped in favour of
    later ready tasks (backfilling), in longest-processing-time-first
    order, so a heavy task never head-of-line blocks the queue.
    """
    default_slots = min(max(cpus, 1), 16)
    slots = int(jobs_opt) if jobs_opt else default_slots
    if jobs_opt:
        budget = min(slots, max(2 * cpus, 1))
    else:
        budget = default_slots
    return slots, budget


def flatten(tid):
    # Derived filenames (per-target logs, artifact job files) must be
    # valid on every filesystem and acceptable to artifact uploaders:
    # artifact task ids carry a colon ("artifact:<name>") that
    # upload-artifact rejects outright, failing the whole upload.
    return tid.replace("/", "__").replace(":", "_")


class Task:
    def __init__(self, kind, tid, target=None, artifact=None):
        self.kind = kind                # "target" | "artifact"
        self.id = tid                   # target id or artifact:<name>
        self.target = target
        self.artifact = artifact
        self.estimate = (target.estimate_s if target else 30)
        self.weight = (target.weight if target else 1)
        self.exclusive = bool(target and target.exclusive)
        self.deps = set()               # task ids
        self.state = "pending"          # pending|running|done
        self.result = None              # collector record / artifact dict
        self.supervisor = None
        self.supervisor_starttime = 0  # /proc start-time recorded at launch
        self.started_record = None
        self.t0 = 0.0
        self.started_at = ""            # ISO timestamp at launch
        self.ready_since = 0.0          # monotonic when first ready
        self.job_file = None
        self.result_file = None
        self.log_path = None
        self.tsv_path = None
        self.private_root = None
        self.bus = None               # isolation.PrivateBus (pid+starttime)
        self.bus_pid = None           # mirrors bus.pid (kept for callers)
        self.bus_address = ""         # mirrors bus.address
        self.token = ""


class Scheduler:
    def __init__(self, catalog, selected_ids, *, profile, results_dir,
                 jobs_opt=None, cache_mode="reuse", cache_dir=None,
                 color=False, quiet=False, keep_work=False, run_id=None,
                 xfails=(), quarantines=(), skip_records=(), provenance=None,
                 prepare_only=False, plan_meta=None):
        self.catalog = catalog
        self.repo = catalog.repo_root
        self.selected = list(selected_ids)
        self.profile = profile
        self.results_dir = results_dir
        self.jobs_opt = jobs_opt
        self.cache_mode = cache_mode
        if cache_mode in ("off", "reuse-only"):
            # reuse-only never creates or mutates the cache directory.
            self.cache_dir = cache_dir or os.path.join(
                os.environ.get("XDG_CACHE_HOME") or os.path.join(os.path.expanduser("~"), ".cache"),
                "vibranium", "test-artifacts")
        else:
            self.cache_dir = artifacts_mod.cache_root(cache_dir)
        self.keep_work = keep_work
        self.xfails = list(xfails)
        self.quarantines = list(quarantines)
        self.skip_records = list(skip_records)
        self.run_id = run_id or f"run-{int(time.time())}-{os.getpid()}"
        self.cpus = effective_cpus()
        self.slots, self.budget = budgets(self.cpus, jobs_opt)
        self.compiler_jobs = compiler_jobs(self.cpus)
        self.artifact_entries = {}      # name -> entry path
        self.artifact_results = {}
        self.leases = []
        self.private_staging = []
        self.tasks = {}
        self.collector = None
        self.color = color
        self.quiet = quiet
        self.provenance = dict(provenance or {})
        self.prepare_only = bool(prepare_only)
        self.plan_meta = dict(plan_meta or {})
        # Private work roots live under a short scratch prefix, not
        # under the (potentially deep) results directory: several
        # suites create Unix sockets (Quickshell IPC, D-Bus, portal)
        # whose paths must stay under the 107-char sun_path limit.
        scratch_base = "/tmp" if os.path.isdir("/tmp") and os.access("/tmp", os.W_OK) else None
        self.scratch_root = tempfile.mkdtemp(prefix="vb-run-", dir=scratch_base)
        self._work_index = 0
        self._build_plan()

    # -- plan ----------------------------------------------------------
    def plan_target(self, tid):
        """Frozen plan entry for a target, if one was supplied."""
        return self.plan_meta.get(tid) or {}

    def quarantine_result(self, target, status, reason):
        """Apply an exact environment-scoped quarantine mapping to a result."""
        plan_adapter = self.plan_target(target.id).get("adapter") or target.adapter
        platform = catalog_mod.platform_key()
        image = self.provenance.get("image_digest") or "local"
        dependency = self.provenance.get("dependency_digest") or ""
        stable_image = ""
        if dependency:
            stable_image = dependency if dependency.startswith("sha256:") else f"sha256:{dependency}"
        quarantine = catalog_mod.find_quarantine(
            self.quarantines, target.id, plan_adapter, image, platform)
        if not quarantine and stable_image and stable_image != image:
            quarantine = catalog_mod.find_quarantine(
                self.quarantines, target.id, plan_adapter, stable_image, platform)
        if not quarantine:
            return status, reason
        return collector_mod.apply_quarantine(status, reason, quarantine)

    def record_meta(self, tid):
        """Provenance fields for one target's result records.

        Frozen plan metadata wins over catalog-derived fields; both are
        additive and optional so legacy catalogs keep working unchanged.
        """
        p = self.plan_target(tid)
        t = self.catalog.targets.get(tid)
        meta = t.provenance() if t is not None else {}
        for key in ("module", "level", "plane", "adapter", "owner"):
            val = p.get(key)
            if val:
                meta[key] = val
        meta["selection_reason"] = self.provenance.get("selection_reason", "")
        meta["plan_digest"] = self.provenance.get("plan_digest", "")
        return meta

    def _build_plan(self):
        # Transitive target dependencies of the selection.
        wanted = []
        seen = set()

        def include(tid):
            if tid in seen or tid not in self.catalog.targets:
                return
            seen.add(tid)
            t = self.catalog.targets[tid]
            for dep in t.needs:
                include(dep)
            wanted.append(tid)
            for aname in t.artifacts:
                atid = f"artifact:{aname}"
                if atid not in self.tasks:
                    art = self.catalog.artifacts[aname]
                    task = Task("artifact", atid, artifact=art)
                    task.estimate = 40
                    # A build's CPU reservation is the compiler
                    # parallelism it will actually run with.
                    task.weight = self.compiler_jobs
                    self.tasks[atid] = task
            if not self.prepare_only:
                task = Task("target", tid, target=t)
                task.deps = {f"artifact:{a}" for a in t.artifacts} | set(t.needs)
                self.tasks[tid] = task

        for tid in self.selected:
            include(tid)

    # -- environments --------------------------------------------------
    def _artifact_env(self, names=()):
        # Only the target's declared artifacts are exposed: leaking
        # every built artifact's env vars into every later target
        # would silently change which binary an undeclared target
        # resolves (its dev fallback vs a prepared artifact).
        env = {}
        for aname in names:
            if aname not in self.artifact_entries:
                continue
            entry = self.artifact_entries[aname]
            art = self.catalog.artifacts[aname]
            # Artifact ids are manifest module ids (e.g. "app/text-editor"),
            # while legacy behavior suites consume the component directory
            # basename (e.g. VB_TEST_ARTIFACT_TEXT_EDITOR). Publish both so
            # manifest-generated catalogs and legacy suites agree.
            env[f"VB_TEST_ARTIFACT_{aname.upper().replace('-', '_')}"] = entry
            component = art.component.rstrip("/").rsplit("/", 1)[-1]
            legacy_key = f"VB_TEST_ARTIFACT_{component.upper().replace('-', '_')}"
            if legacy_key not in env:
                env[legacy_key] = entry
            if art.entry_env_var:
                env[art.entry_env_var] = entry
            if art.env_var:
                env[art.env_var] = artifacts_mod.published_executable(
                    entry, art, self.repo)
            for var, rel in (getattr(art, "output_env", None) or {}).items():
                env[var] = os.path.join(entry, rel)
        return env

    def _target_argv(self, target):
        path = os.path.join(self.repo, target.file)
        if target.file.endswith(".test.mjs"):
            argv = ["node", path]
        elif target.file.endswith(".py"):
            argv = [sys.executable, path]
        elif target.file.endswith(".sh"):
            argv = ["bash", path]
        elif os.access(path, os.X_OK):
            argv = [path]
        else:
            argv = ["bash", path]
        return argv + list(target.args)

    # -- launching -----------------------------------------------------
    def _prepare_target_job(self, task):
        target = task.target
        flat = flatten(task.id)
        self._work_index += 1
        task.private_root = isolation_mod.make_private_root(
            self.scratch_root, f"t{self._work_index:04d}")
        task.log_path = os.path.join(self.results_dir, "logs", flat + ".log")
        task.tsv_path = os.path.join(task.private_root, "results.tsv")
        task.token = f"{self.run_id}:{task.id}:{os.getpid()}"
        open(task.tsv_path, "w").close()
        # The internal-counts sidecar is per-target/per-run state: never
        # let a stale summary from another target or run be consumed.
        try:
            os.remove(collector_mod.internal_counts_path(task.tsv_path))
        except OSError:
            pass

        # Every target gets its own session bus, not only the targets
        # that declare one: an undeclared target must not discover or
        # autolaunch the host bus either.
        task.bus = isolation_mod.start_private_bus(task.private_root)
        bus_address = task.bus.address
        task.bus_pid, task.bus_address = task.bus.pid, bus_address

        extra = {k: v.replace("{REPO}", self.repo) for k, v in target.env.items()}
        extra.update(self._artifact_env(target.artifacts))
        env = isolation_mod.build_env(
            os.environ, task.private_root, bus_address=bus_address, extra=extra,
            repo_root=self.repo)
        # The tested checkout's own CLI helpers are repository source, not
        # an installed generation. Host-home PATH entries stay dropped.
        env["PATH"] = os.path.join(self.repo, "bin") + os.pathsep + env["PATH"]
        env.update({
            # Repository-controlled source root: production sessions
            # export VIBRANIUM from the env file, and Paths.qml reads
            # the settings catalog through it. Without it the catalog
            # (and with it HyprlandSettings defaults) never loads.
            "VIBRANIUM": self.repo,
            "VB_REPO_ROOT": self.repo,
            "VB_TEST_LIB": os.path.join(self.repo, "tests/shell/lib"),
            "SHELL_TEST_RESULTS": task.tsv_path,
            "SHELL_TEST_CACHE_DIR": os.path.join(self.results_dir, ".shared-cache"),
            "VB_TEST_RUN_ID": self.run_id,
            "VB_TARGET_ID": task.id,
            "VB_TEST_TOKEN": task.token,
            "VB_TEST_ROOT": task.private_root,
            "PYTHONPATH": os.path.join(self.repo, "tests/shell"),
        })
        os.makedirs(os.path.dirname(task.log_path), exist_ok=True)
        os.makedirs(env["SHELL_TEST_CACHE_DIR"], exist_ok=True)
        jobdir = os.path.join(self.results_dir, ".jobs")
        os.makedirs(jobdir, exist_ok=True)
        task.job_file = os.path.join(jobdir, flat + ".job.json")
        task.result_file = os.path.join(jobdir, flat + ".result.json")
        job = {
            "id": task.id, "argv": self._target_argv(target), "env": env,
            "cwd": os.path.join(task.private_root, "work"),
            "log_path": task.log_path, "result_path": task.result_file,
            "deadline_s": float(target.deadline_s), "grace_s": 2.0,
            "token": task.token,
        }
        with open(task.job_file, "w") as fh:
            json.dump(job, fh)

    def _prepare_artifact_job(self, task):
        art = task.artifact
        flat = flatten(task.id)
        os.makedirs(os.path.join(self.results_dir, "logs"), exist_ok=True)
        task.log_path = os.path.join(self.results_dir, "logs", flat + ".log")
        task.token = f"{self.run_id}:{task.id}:{os.getpid()}"
        jobdir = os.path.join(self.results_dir, ".jobs")
        os.makedirs(jobdir, exist_ok=True)
        task.job_file = os.path.join(jobdir, flat + ".job.json")
        task.result_file = os.path.join(jobdir, flat + ".result.json")
        argv = [sys.executable, "-m", "runner.artifacts",
                os.path.join(self.repo, art.component),
                "--cache", self.cache_dir, "--jobs", str(self.compiler_jobs),
                "--mode", self.cache_mode, "--label", art.name, "--builder", art.builder]
        if self.cache_mode != "reuse-only":
            argv.append("--prune")
        for k, v in sorted(art.make_vars.items()):
            argv += ["--make-var", f"{k}={v}"]
        # Make targets may use the @BUILD@ placeholder; artifacts.py
        # replaces it with the staging build directory before invoking
        # make (unit binaries live under BUILD_DIR/tests).
        argv += [x for flag, items in (("--make-target", art.make_targets), ("--cmake-target", art.cmake_targets)) for tgt in items for x in (flag, tgt)]
        for prod in art.produces:
            argv += ["--produces", prod]
        # Builds run under the same isolation policy as targets
        # (build_build_env): private HOME under scratch, sanitized
        # system PATH, no host session/build-flag variables. Host
        # leakage here would change build outputs and break cache
        # equivalence. Make variables/targets above are the declared
        # identity inputs and are unchanged.
        self._work_index += 1
        task.private_root = isolation_mod.make_private_root(
            self.scratch_root, f"b{self._work_index:04d}")
        env = isolation_mod.build_build_env(
            os.environ, task.private_root, token=task.token,
            extra={"PYTHONPATH": os.path.join(self.repo, "tests/shell"),
                   "VB_REPO_ROOT": self.repo,
                   "VB_TEST_LIB": os.path.join(self.repo, "tests/shell/lib"),
                   "VB_SHARED_DIR": os.path.abspath(
                       os.path.join(self.results_dir, ".shared-libs"))})
        job = {
            "id": task.id, "argv": argv, "env": env,
            "cwd": self.repo, "log_path": task.log_path,
            "result_path": task.result_file,
            "deadline_s": 900, "grace_s": 3.0, "token": task.token,
        }
        with open(task.job_file, "w") as fh:
            json.dump(job, fh)

    def _launch(self, task):
        if task.kind == "artifact":
            self._prepare_artifact_job(task)
        else:
            self._prepare_target_job(task)
        task.t0 = time.monotonic()
        task.started_at = collector_mod.iso_now()
        task.state = "running"
        # The supervisor process itself also gets the build
        # environment policy (private HOME under this task's root,
        # sanitized PATH) instead of the host session environment.
        # Its worker's environment comes from the job file, built
        # separately for targets and artifact jobs.
        supervisor_env = isolation_mod.build_build_env(
            os.environ, task.private_root,
            extra={"PYTHONPATH": os.path.join(self.repo, "tests/shell")})
        task.supervisor = subprocess.Popen(
            [sys.executable, "-m", "runner.supervisor",
             "--job-file", task.job_file],
            cwd=self.repo, env=supervisor_env,
            stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL, start_new_session=True)
        # Record supervisor identity now (pid + /proc start-time) so
        # any later group signal can verify the leader before
        # signalling its pgid — a recycled pgid must never be hit.
        stat = proc_stat(task.supervisor.pid)
        task.supervisor_starttime = stat[2] if stat else 0

    def _signal_supervisor(self, task, sig):
        """Signal a task's supervisor with identity verification.

        Group signal (killpg on the supervisor's session/pgid, which
        equals its pid) only when the leader pid exists with the
        recorded start-time and a runner.supervisor cmdline. Failing
        that, a verified per-pid signal only. Unverifiable identity
        signals nothing and returns False (callers then fall back to
        the per-pid sweep / CRASH classification)."""
        sup = task.supervisor
        if sup is None:
            return False
        start = getattr(task, "supervisor_starttime", 0)
        if verify_group_leader(sup.pid, start, expect=b"runner.supervisor"):
            try:
                os.killpg(sup.pid, sig)
                return True
            except (ProcessLookupError, PermissionError):
                return False
        if verify_pid_identity(sup.pid, start, expect=b"runner.supervisor"):
            try:
                os.kill(sup.pid, sig)
                return True
            except (ProcessLookupError, PermissionError):
                return False
        return False

    # -- finishing -----------------------------------------------------
    def _read_result(self, task):
        try:
            with open(task.result_file) as fh:
                return json.load(fh)
        except Exception:
            return None

    def _last_json_line(self, path):
        try:
            with open(path, errors="replace") as fh:
                lines = fh.read().splitlines()
        except OSError:
            return None
        for line in reversed(lines):
            line = line.strip()
            if line.startswith("{"):
                try:
                    return json.loads(line)
                except Exception:
                    continue
        return None

    def _fallback_sweep(self, task):
        """Supervisor died without a result: clean only what this run
        demonstrably owns (recorded worker pgid and/or this target's
        unique token), bounded TERM->KILL. Signals are per-pid only,
        each re-verified against its recorded start-time.

        PGID membership is trusted only while the recorded worker
        leader (pid + start-time, in that pgid) still verifies: once
        the leader is gone the pgid may have been recycled by an
        unrelated group, so ownership then rests on the run token
        alone."""
        started = task.started_record or {}
        pgid = started.get("worker_pgid")
        worker_pid = started.get("worker_pid")
        worker_start = started.get("worker_starttime", 0)
        pgid_trusted = bool(
            pgid and worker_pid and worker_start
            and verify_pid_identity(worker_pid, worker_start, pgid=pgid))
        victims = {}   # pid -> starttime
        token = task.token.encode()
        for name in os.listdir("/proc"):
            if not name.isdigit():
                continue
            pid = int(name)
            if pid == os.getpid():
                continue
            stat = proc_stat(pid)
            if stat is None or not stat[2]:
                continue
            owned = bool(pgid_trusted and stat[1] == pgid)
            if not owned and token:
                try:
                    with open(f"/proc/{pid}/environ", "rb") as fh:
                        owned = token in fh.read()
                except OSError:
                    owned = False
            if owned:
                victims[pid] = stat[2]
        for sig, wait_s in ((signal.SIGTERM, 1.0), (signal.SIGKILL, 1.0)):
            for pid, start in victims.items():
                if not verify_pid_identity(pid, start):
                    continue
                try:
                    os.kill(pid, sig)
                except (ProcessLookupError, PermissionError):
                    pass
            deadline = time.monotonic() + wait_s
            while time.monotonic() < deadline:
                live = [p for p, s in victims.items()
                        if verify_pid_identity(p, s) and not is_zombie(p)]
                if not live:
                    break
                time.sleep(0.02)

    def _finish(self, task, supervisor_record):
        task.state = "done"
        duration_ms = int((time.monotonic() - task.t0) * 1000) if task.t0 else 0
        if task.kind == "artifact":
            parsed = self._last_json_line(task.log_path) or {}
            ok = bool(parsed.get("entry")) and supervisor_record is not None \
                and supervisor_record.get("worker_rc") == 0 \
                and parsed.get("status") not in ("failed", "invalid", "miss")
            err = parsed.get("error", "")
            if not ok and self.cache_mode == "reuse-only" and not err:
                err = "artifact cache miss (--reuse-only never builds)"
            task.result = {"status": "built" if ok else "failed",
                           "entry": parsed.get("entry"),
                           "artifact_status": parsed.get("status"),
                           "error": err[:2000] if not ok else "",
                           "compile_ms": parsed.get("compile_ms"),
                           "resolve_ms": parsed.get("resolve_ms"),
                           "duration_ms": duration_ms,
                           "started_at": task.started_at,
                           "finished_at": collector_mod.iso_now(),
                           "wait_ms": (int((task.t0 - task.ready_since) * 1000)
                                       if task.t0 and task.ready_since else 0)}
            self.artifact_results[task.artifact.name] = task.result
            if ok:
                self.artifact_entries[task.artifact.name] = parsed["entry"]
                if parsed.get("key") and self.cache_mode == "reuse":
                    self.leases.append(artifacts_mod.lease_key(
                        self.cache_dir, self.run_id, parsed["key"]))
                if parsed.get("status") == "built-private":
                    self.private_staging.append(parsed["entry"])
            self.collector.artifact_line(
                task.artifact.name, ok, parsed.get("status", "?"), duration_ms)
            self.collector.emit_artifact(
                {"id": task.artifact.name, **task.result})
            if not self.keep_work and task.private_root:
                artifacts_mod.rmtree_force(task.private_root)
            return

        target = task.target
        # Preserve the assertion transport alongside the log.
        if task.tsv_path and os.path.isfile(task.tsv_path):
            dest = task.log_path + ".results.tsv"
            try:
                shutil.copyfile(task.tsv_path, dest)
            except OSError:
                pass
        status, info = collector_mod.classify(
            supervisor_record=supervisor_record, tsv_path=task.tsv_path,
            xfails=self.xfails, target_id=target.id)
        if supervisor_record and supervisor_record.get("reason") == "cancelled" and _cancel["signum"]:
            status, info = "CANCELLED", {**info, "reason": f"cancelled by signal {_cancel['signum']}"}
        # Structured internal-check accounting from the wrapper
        # sidecar (native units, template engine, runner self-tests).
        # Fail closed: a malformed sidecar, wrapper rows exceeding the
        # harness rows they claim to summarize, or a wrapped suite
        # reporting zero internal checks can never pass silently.
        internal, ierr = collector_mod.read_internal_counts(task.tsv_path)
        internal_kw = {}
        if ierr:
            if status not in ("TIMEOUT", "CANCELLED"):
                status, info = "MALFORMED", {**info, "reason": ierr}
        elif internal is not None:
            wrapper_rows = internal["wrapper_rows"]
            wrapper_failed = internal["wrapper_failed_rows"]
            if (wrapper_rows > info.get("assertions", 0)
                    or wrapper_failed > info.get("failed", 0)):
                if status not in ("TIMEOUT", "CANCELLED"):
                    status, info = "MALFORMED", {**info, "reason":
                        "internal-counts sidecar claims more wrapper rows than the TSV contains"}
            elif internal["checks"] == 0 and status not in ("TIMEOUT", "CANCELLED"):
                status, info = "EMPTY", {**info, "reason":
                    "wrapped suite reported zero internal checks"}
            elif (internal["failed"] and status in ("OK", "XFAIL")
                    and status not in ("TIMEOUT", "CANCELLED")):
                # Internal failures are required failures: a wrapper
                # that exits 0 (or is waived at the TSV layer) while
                # reporting failed internal checks must never produce
                # an aggregate successful outcome.
                status, info = "FAIL", {**info, "reason":
                    f"{internal['failed']} internal check(s) failed"}
            internal_kw = {
                "internal_kind": internal["kind"],
                "internal_checks": internal["checks"],
                "internal_failed": internal["failed"],
                "internal_skipped": internal["skipped"],
                "wrapper_rows": wrapper_rows,
                "wrapper_failed_rows": wrapper_failed,
            }
        status, qreason = self.quarantine_result(
            target, status, info.get("reason", ""))
        if qreason != info.get("reason", ""):
            info["reason"] = qreason
        record = collector_mod.make_record(
            target.id, description=target.description, category=target.category,
            status=status,
            passed=info.get("passed", 0), failed=info.get("failed", 0),
            skipped=info.get("skipped", 0), notes=info.get("notes", 0),
            assertions=info.get("assertions", 0),
            duration_ms=supervisor_record.get("duration_ms", duration_ms) if supervisor_record else duration_ms,
            exit_code=info.get("exit_code"), reason=info.get("reason", ""),
            log=os.path.relpath(task.log_path, self.results_dir),
            artifacts=list(target.artifacts),
            started_at=task.started_at,
            wait_ms=(int((task.t0 - task.ready_since) * 1000)
                     if task.t0 and task.ready_since else 0),
            **self.record_meta(target.id), **internal_kw)
        task.result = record
        self.collector.emit(record)
        self._cleanup_private(task)

    def _cleanup_private(self, task):
        if getattr(task, "bus", None) is not None:
            isolation_mod.stop_private_bus(task.bus)
            task.bus = None
            task.bus_pid = None
        if not self.keep_work and task.private_root and os.path.isdir(task.private_root):
            artifacts_mod.rmtree_force(task.private_root)

    def _block_dependents(self, failed_task):
        for task in list(self.tasks.values()):
            if task.state != "pending" or task.kind != "target":
                continue
            if failed_task.id in task.deps:
                task.state = "done"
                art_err = ""
                if failed_task.kind == "artifact":
                    art_err = (failed_task.result or {}).get("error", "")
                reason = f"dependency {failed_task.id} failed"
                if art_err:
                    reason += f": {art_err.splitlines()[0][:400]}"
                record = collector_mod.make_record(
                    task.id, description=task.target.description,
                    category=task.target.category, status="BLOCK",
                    reason=reason,
                    artifacts=list(task.target.artifacts),
                    **self.record_meta(task.id))
                task.result = record
                self.collector.emit(record)

    # -- main loop -----------------------------------------------------
    def run(self):
        _cancel["signum"] = 0
        t_start = time.monotonic()
        os.makedirs(os.path.join(self.results_dir, "logs"), exist_ok=True)
        jsonl = os.path.join(self.results_dir, "results.jsonl")
        self.collector = collector_mod.Collector(
            jsonl, self.run_id, self.profile, color=self.color, quiet=self.quiet,
            provenance=self.provenance)
        for rec in self.skip_records:
            self.collector.emit(rec)

        signal.signal(signal.SIGINT, _on_signal)
        signal.signal(signal.SIGTERM, _on_signal)

        pending = set(self.tasks.values())
        running = []
        build_busy = False
        try:
            while pending or running:
                # _block_dependents marks direct dependents done without
                # access to this local set; prune them before planning so
                # a blocked target is never emitted twice.
                for task in list(pending):
                    if task.state == "done":
                        pending.discard(task)
                if _cancel["signum"]:
                    for task in running:
                        if task.supervisor and task.supervisor.poll() is None:
                            self._signal_supervisor(task, signal.SIGTERM)
                    break
                running_tasks = [t for t in running]
                used = sum(t.weight for t in running_tasks if t.state == "running")
                exclusive_running = any(t.exclusive for t in running_tasks)
                build_busy = any(t.kind == "artifact" for t in running_tasks)

                ready = []
                for task in pending:
                    if all(self.tasks[d].state == "done" and
                           (self.tasks[d].kind != "artifact" or
                            (self.tasks[d].result or {}).get("status") == "built") and
                           (self.tasks[d].kind != "target" or
                            (self.tasks[d].result or {}).get("status") in
                            ("OK", "XFAIL", "QUARANTINED_PASS"))
                           for d in task.deps):
                        ready.append(task)
                        if not task.ready_since:
                            task.ready_since = time.monotonic()
                # Failed deps that are targets: dependents already
                # blocked by _block_dependents; artifact failures too.
                ready.sort(key=lambda t: (-t.estimate, t.id))
                for task in ready:
                    if _cancel["signum"]:
                        break
                    if len(running) >= self.slots:
                        break
                    if used + task.weight > self.budget and running:
                        continue
                    if task.exclusive and running:
                        continue
                    if exclusive_running:
                        break
                    if task.kind == "artifact" and build_busy:
                        continue
                    if _cancel["signum"]:
                        break
                    # Compositor-dependent targets never run isolated;
                    # explicitly selecting them is a BLOCK, not a run
                    # against the host desktop.
                    if task.kind == "target" and ("compositor" in task.target.profiles
                                                  or "vibranium-shell" in task.target.services):
                        task.state = "done"
                        record = collector_mod.make_record(
                            task.id, description=task.target.description,
                            category=task.target.category, status="BLOCK",
                            reason="compositor-dependent target: no isolated compositor "
                                   "automation yet (deferred); not run against the host desktop",
                            artifacts=list(task.target.artifacts),
                            **self.record_meta(task.id))
                        task.result = record
                        self.collector.emit(record)
                        pending.discard(task)
                        continue
                    try:
                        self._launch(task)
                    except Exception as exc:
                        task.state = "done"
                        status, reason = self.quarantine_result(
                            task.target, "ERROR", f"launch failure: {exc}")
                        record = collector_mod.make_record(
                            task.id,
                            description=task.target.description if task.target else "",
                            category=task.target.category if task.target else "",
                            status=status, reason=reason,
                            **self.record_meta(task.id))
                        task.result = record
                        self.collector.emit(record)
                        pending.discard(task)
                        if task.kind == "artifact":
                            self._block_dependents(task)
                        continue
                    pending.discard(task)
                    running.append(task)
                    used += task.weight
                    if task.kind == "artifact":
                        build_busy = True
                    if task.exclusive:
                        exclusive_running = True

                # Poll running supervisors.
                finished_any = False
                for task in list(running):
                    rec = self._read_result(task)
                    if rec and rec.get("state") == "started":
                        task.started_record = rec
                    sup_rc = task.supervisor.poll() if task.supervisor else None
                    # Watchdog: supervisor/worker far past deadline.
                    deadline_s = (task.target.deadline_s if task.kind == "target" else 900)
                    overdue = task.t0 and (time.monotonic() - task.t0 > deadline_s + 60)
                    if sup_rc is None and overdue:
                        # Verified group/per-pid signal only: an
                        # unverifiable supervisor identity signals
                        # nothing here and is treated as crashed
                        # below (fallback sweep + CRASH path).
                        self._signal_supervisor(task, signal.SIGKILL)
                        try:
                            sup_rc = task.supervisor.wait(timeout=10)
                        except subprocess.TimeoutExpired:
                            sup_rc = -signal.SIGKILL
                    if sup_rc is None:
                        continue
                    final = self._read_result(task)
                    if final and final.get("state") == "finished":
                        self._finish(task, final)
                    else:
                        # Supervisor died unexpectedly: run-level
                        # fallback over demonstrably owned processes.
                        self._fallback_sweep(task)
                        if task.kind == "artifact":
                            self._finish(task, {"worker_rc": 1, "cleanup_ok": True})
                        else:
                            self._finish(task, None)
                    finished_any = True
                    running.remove(task)
                    if task.kind == "artifact" and (task.result or {}).get("status") != "built":
                        self._block_dependents(task)
                if not running and not ready and not finished_any and pending and not _cancel["signum"]:
                    # Nothing can become ready: remaining tasks depend
                    # on failed/blocked tasks that were not cascaded.
                    # Block them explicitly rather than losing them.
                    blocked_any = False
                    for task in list(pending):
                        bad = [d for d in task.deps
                               if self.tasks[d].state == "done" and
                               ((self.tasks[d].kind == "artifact" and
                                 (self.tasks[d].result or {}).get("status") != "built") or
                                (self.tasks[d].kind == "target" and
                                 (self.tasks[d].result or {}).get("status") not in
                                 ("OK", "XFAIL", "QUARANTINED_PASS")))]
                        if bad and task.kind == "target":
                            task.state = "done"
                            record = collector_mod.make_record(
                                task.id, description=task.target.description,
                                category=task.target.category, status="BLOCK",
                                reason=f"dependency not satisfied: {', '.join(sorted(bad))}",
                                artifacts=list(task.target.artifacts),
                                **self.record_meta(task.id))
                            task.result = record
                            self.collector.emit(record)
                            pending.discard(task)
                            blocked_any = True
                    if not blocked_any and pending:
                        # Deadlock guard (should not happen after
                        # validation); surface as infrastructure error.
                        for task in list(pending):
                            task.state = "done"
                            if task.kind == "target":
                                status, reason = self.quarantine_result(
                                    task.target, "ERROR",
                                    "unschedulable dependency plan")
                                record = collector_mod.make_record(
                                    task.id, description=task.target.description,
                                    category=task.target.category, status=status,
                                    reason=reason,
                                    artifacts=list(task.target.artifacts),
                                    **self.record_meta(task.id))
                                task.result = record
                                self.collector.emit(record)
                            pending.discard(task)
                if pending or running:
                    time.sleep(0.02)
        finally:
            # Cancellation drain: supervisors were signalled above;
            # give them a bounded window, then group-kill + fallback.
            if _cancel["signum"]:
                deadline = time.monotonic() + 15
                for task in list(running):
                    while task.supervisor and task.supervisor.poll() is None \
                            and time.monotonic() < deadline:
                        time.sleep(0.05)
                    if task.supervisor and task.supervisor.poll() is None:
                        self._signal_supervisor(task, signal.SIGKILL)
                for task in list(running):
                    if task.supervisor:
                        try:
                            task.supervisor.wait(timeout=5)
                        except Exception:
                            pass
                    rec = self._read_result(task)
                    self._fallback_sweep(task)
                    if rec and rec.get("state") == "finished":
                        if task.kind == "artifact":
                            self._finish(task, rec)
                        else:
                            # Classification under cancellation.
                            rec2 = dict(rec)
                            rec2["cancelled_by"] = _cancel["signum"]
                            self._finish(task, rec2)
                    elif task.kind == "artifact":
                        self._finish(task, {"worker_rc": 1, "cleanup_ok": True})
                    else:
                        # Emit CANCELLED without a supervisor record.
                        if task.kind == "target":
                            record = collector_mod.make_record(
                                task.id, description=task.target.description,
                                category=task.target.category, status="CANCELLED",
                                duration_ms=int((time.monotonic() - task.t0) * 1000) if task.t0 else 0,
                                reason=f"cancelled by signal {_cancel['signum']}",
                                log=os.path.relpath(task.log_path, self.results_dir) if task.log_path else "",
                                artifacts=list(task.target.artifacts),
                                **self.record_meta(task.id))
                            task.result = record
                            task.state = "done"
                            self.collector.emit(record)
                            self._cleanup_private(task)
                    running.remove(task)
                for task in list(pending):
                    task.state = "done"
                    if task.kind == "target":
                        record = collector_mod.make_record(
                            task.id, description=task.target.description,
                            category=task.target.category, status="CANCELLED",
                            reason=f"cancelled by signal {_cancel['signum']} before starting",
                            artifacts=list(task.target.artifacts),
                            **self.record_meta(task.id))
                        task.result = record
                        self.collector.emit(record)
                    pending.discard(task)
            for lease in self.leases:
                artifacts_mod.release_lease(lease)
            self.leases = []
            if self.cache_mode != "reuse":
                for path in self.private_staging:
                    artifacts_mod.rmtree_force(path)
            # Scratch cleanup.
            if not self.keep_work:
                artifacts_mod.rmtree_force(self.scratch_root)
                artifacts_mod.rmtree_force(os.path.join(self.results_dir, ".work"))
                artifacts_mod.rmtree_force(os.path.join(self.results_dir, ".shared-cache"))
                artifacts_mod.rmtree_force(os.path.join(self.results_dir, ".shared-libs"))
                artifacts_mod.rmtree_force(os.path.join(self.results_dir, ".jobs"))

        elapsed = time.monotonic() - t_start
        code = self.collector.finish(elapsed, _cancel["signum"], extra={
            "cpus_effective": self.cpus, "slots": self.slots,
            "budget_units": self.budget, "compiler_jobs": self.compiler_jobs,
            "cache_mode": self.cache_mode, "scratch_root": self.scratch_root,
            **{k: v for k, v in self.provenance.items() if v is not None},
            "artifacts": {k: {"status": v.get("artifact_status"),
                              "compile_ms": v.get("compile_ms"),
                              "resolve_ms": v.get("resolve_ms")}
                          for k, v in self.artifact_results.items()},
        })
        if self.prepare_only and any(
                (v or {}).get("status") != "built" for v in self.artifact_results.values()):
            code = 2
        if self.prepare_only and not self.artifact_results and self.tasks:
            code = 2
        if not self.quiet:
            sys.stdout.write(self.collector.summary_text(elapsed))
        return code
