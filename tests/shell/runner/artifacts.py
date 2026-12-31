"""Native artifact preparation: build once, publish atomically, reuse.

Reuses the production component Makefiles (metadata/fingerprint/
BUILD_DIR) — there is no competing compilation system. An artifact's
identity is the production `make fingerprint` output (paths relative
to the component, sources incl. shared libraries, compiler, flags,
package versions, component.mk) plus this artifact's declared make
variables/target selection. Equivalent requests resolve to one cache
entry; different make variables never merge.

Publication builds into a private staging directory on the cache
filesystem and renames it into place only after the declared outputs
exist. Entries are then made read-only: consumers execute them, they
do not mutate them (suites that need a writable copy copy it first,
see lib/nativebuild.sh). A per-run lease (pid + process start time)
pins entries against pruning by other runs; stale leases are only
discarded once their recorded process identity no longer matches a
live process. Concurrent preparation of one key serialises on an
flock; losers re-check under the lock and reuse the published tree.
"""
from __future__ import annotations

import argparse
import fcntl
import hashlib
import json
import os
import shutil
import stat
import subprocess
import sys
import time


def cache_root(explicit=None):
    root = explicit or os.environ.get("VB_TEST_ARTIFACT_CACHE") or os.path.join(
        os.environ.get("XDG_CACHE_HOME") or os.path.join(os.path.expanduser("~"), ".cache"),
        "vibranium", "test-artifacts")
    os.makedirs(root, exist_ok=True)
    return root


def _run(cmd, cwd=None):
    return subprocess.run(cmd, cwd=cwd, capture_output=True, text=True)


def fingerprint(component_dir, make_vars):
    cmd = ["make", "-s", "-C", component_dir, "fingerprint"]
    cmd += [f"{k}={v}" for k, v in sorted(make_vars.items())]
    res = _run(cmd)
    if res.returncode != 0:
        raise RuntimeError(f"make fingerprint failed in {component_dir}: {res.stderr.strip()}")
    digest = hashlib.sha256(res.stdout.encode()).hexdigest()
    return digest, res.stdout


def metadata(component_dir):
    res = _run(["make", "-s", "-C", component_dir, "metadata"])
    if res.returncode != 0:
        raise RuntimeError(f"make metadata failed in {component_dir}: {res.stderr.strip()}")
    out = {}
    for line in res.stdout.splitlines():
        if "=" in line:
            k, v = line.split("=", 1)
            out[k.strip()] = v.strip()
    return out


def _command_line(argv, first_line=False):
    try:
        res = _run(argv)
    except OSError:
        return "<unavailable>"
    if res.returncode != 0:
        return "<unavailable>"
    text = res.stdout.strip()
    if first_line:
        return text.splitlines()[0] if text else "<empty>"
    return text


def _cmake_fingerprint(component_dir, cmake_targets):
    """Stable identity for a CMake component: the component sources, the
    shared src/lib sources it compiles, the shared QML and icon trees it
    copies into the artifact, and the compiler/Qt/CMake versions. Mirrors
    the Make fingerprint's relevant inputs so shared-file or toolchain
    changes cannot reuse an old CMake artifact."""
    root = os.path.abspath(component_dir)
    repo = os.path.dirname(os.path.dirname(os.path.dirname(root)))
    trees = (
        (root, ""),
        (os.path.join(repo, "src", "lib"), "src/lib"),
        (os.path.join(repo, "src", "ui-kit", "Vibranium", "Common"), "src/ui-kit/Vibranium/Common"),
        (os.path.join(repo, "shell", "assets", "icons"), "shell/assets/icons"),
    )
    entries = {}
    for base, prefix in trees:
        if not os.path.isdir(base):
            continue
        for cur, dirs, names in os.walk(base):
            dirs[:] = sorted(d for d in dirs
                             if d not in (".git", "build", "__pycache__", "CMakeFiles"))
            for name in sorted(names):
                if name.endswith((".o", ".a", ".so", ".pyc")):
                    continue
                path = os.path.join(cur, name)
                rel = os.path.relpath(path, base)
                label = "component/" + rel if not prefix else prefix + "/" + rel
                entries[label] = path
    h = hashlib.sha256()
    for label in sorted(entries):
        h.update(label.encode("utf-8"))
        h.update(b"\0")
        try:
            with open(entries[label], "rb") as fh:
                for chunk in iter(lambda: fh.read(1024 * 1024), b""):
                    h.update(chunk)
        except OSError:
            h.update(b"<unreadable>")
        h.update(b"\0")
    cxx = os.environ.get("CXX") or "c++"
    h.update(("cxx=" + cxx
              + "\0machine=" + _command_line([cxx, "-dumpmachine"])
              + "\0version=" + _command_line([cxx, "--version"], first_line=True)
              + "\0cmake=" + _command_line(["cmake", "--version"], first_line=True)
              + "\0").encode("utf-8"))
    pkg_config = os.environ.get("PKG_CONFIG") or "pkg-config"
    for package in ("Qt6Core", "Qt6Gui", "Qt6Qml", "Qt6Quick", "Qt6DBus",
                    "Qt6Network", "Qt6Concurrent", "gio-2.0", "gio-unix-2.0",
                    "libsystemd", "libpulse"):
        h.update(("pkg:" + package + "="
                  + _command_line([pkg_config, "--modversion", package])
                  + "\0").encode("utf-8"))
    h.update(("cmake-targets=" + ",".join(cmake_targets)).encode("utf-8"))
    return h.hexdigest(), "\n".join(sorted(entries))


def metadata_cmake(produces):
    """CMake components declare their outputs in the manifest."""
    exes = [os.path.basename(p) for p in (produces or [])
            if p.startswith("bin/")]
    return {"executables": " ".join(exes)}


def proc_starttime(pid):
    try:
        with open(f"/proc/{pid}/stat", "rb") as fh:
            data = fh.read()
        return int(data[data.rfind(b")") + 2:].split()[19])
    except Exception:
        return None


def lease_key(root, run_id, key, pid=None):
    pid = pid or os.getpid()
    leases = os.path.join(root, ".leases")
    os.makedirs(leases, exist_ok=True)
    path = os.path.join(leases, f"{run_id}-{key}.lease")
    tmp = path + f".tmp-{pid}"
    with open(tmp, "w") as fh:
        json.dump({"pid": pid, "start": proc_starttime(pid), "key": key}, fh)
    os.replace(tmp, path)
    return path


def release_lease(path):
    try:
        os.unlink(path)
    except OSError:
        pass


def _entry_pinned(root, key):
    leases = os.path.join(root, ".leases")
    if not os.path.isdir(leases):
        return False
    for name in os.listdir(leases):
        if not name.endswith(".lease") or f"-{key}.lease" not in name:
            continue
        path = os.path.join(leases, name)
        try:
            with open(path) as fh:
                rec = json.load(fh)
        except Exception:
            continue
        pid = rec.get("pid")
        # A lease recorded with start=None proves nothing about its
        # owner (proc_starttime(dead) is also None, so equality would
        # pin the entry forever); treat it as stale.
        if pid and rec.get("start") is not None \
                and proc_starttime(pid) == rec.get("start"):
            return True
        # Stale lease: its owner identity no longer exists.
        try:
            os.unlink(path)
        except OSError:
            pass
    return False


def rmtree_force(path):
    """Delete a tree that may contain read-only or mode-000 fixture
    directories: make everything owner-writable top-down first.
    (shutil.rmtree(ignore_errors=True, onerror=...) ignores the
    handler, which silently left such trees behind.)

    The single canonical implementation for the whole runner
    (symlink/hardlink-safe): the scheduler imports it from here.
    A symlink root is removed as a link itself; symlinked entries
    are never followed or chmodded through; hard-linked files
    (st_nlink > 1) are never chmodded, because chmod would change
    the shared inode under every name — making the parent
    directory writable lets the unlink proceed without touching
    the link target. Read-only published cache entries are
    handled the same way (directories become owner-writable)."""
    if not path:
        return
    # A test can replace its private root with a symlink. Remove the
    # link itself; never chmod or walk whatever it points at.
    if os.path.islink(path):
        try:
            os.unlink(path)
        except OSError:
            pass
        return
    if not os.path.isdir(path):
        return
    for _attempt in range(3):
        if not os.path.isdir(path):
            return
        _rmtree_once(path)
        if os.path.isdir(path) and _attempt < 2:
            time.sleep(0.1 * (_attempt + 1))


def _rmtree_once(path):
    stack = [path]
    while stack:
        cur = stack.pop()
        if os.path.islink(cur):
            continue
        try:
            os.chmod(cur, 0o700)
        except OSError:
            pass
        try:
            entries = list(os.scandir(cur))
        except OSError:
            continue
        for e in entries:
            try:
                if e.is_symlink():
                    # Never chmod through a link: qp mirrors symlink
                    # the live checkout, and following it would
                    # rewrite repository permissions.
                    continue
                if e.is_dir(follow_symlinks=False):
                    stack.append(e.path)
                elif e.stat(follow_symlinks=False).st_nlink <= 1:
                    os.chmod(e.path, 0o600)
            except OSError:
                pass
    shutil.rmtree(path, ignore_errors=True)


STAGING_TTL_S = 2 * 3600


def clean_stale_staging(root, component):
    """Drop abandoned private staging trees for one component.

    A cancelled or killed artifact build cannot remove its staging tree.
    Artifact builds are bounded by a 15-minute deadline, so a staging
    tree older than the TTL cannot belong to a live build. Only this
    component's trees are considered.
    """
    if not os.path.isdir(root):
        return []
    removed = []
    prefix = f".staging-{component}-"
    for name in os.listdir(root):
        if not name.startswith(prefix):
            continue
        path = os.path.join(root, name)
        try:
            if time.time() - os.path.getmtime(path) < STAGING_TTL_S:
                continue
        except OSError:
            continue
        rmtree_force(path)
        removed.append(name)
    return removed


def prune(root, component, keep=4):
    """Drop all but the newest `keep` entries; never a pinned one."""
    if not os.path.isdir(root):
        return []
    entries = []
    for name in os.listdir(root):
        if name.startswith(component + "-"):
            path = os.path.join(root, name)
            if os.path.isdir(path):
                entries.append((os.path.getmtime(path), name, path))
    entries.sort()
    removed = []
    for _mtime, name, path in entries[:max(0, len(entries) - keep)]:
        key = name[len(component) + 1:]
        if _entry_pinned(root, key):
            continue
        lockfd = _try_lock(os.path.join(root, ".locks", key + ".prune.lock"))
        if lockfd is None:
            continue
        try:
            if _entry_pinned(root, key):
                continue
            rmtree_force(path)
            removed.append(name)
        finally:
            os.close(lockfd)
    return removed


def _try_lock(path):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    fd = os.open(path, os.O_CREAT | os.O_RDWR, 0o644)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        os.close(fd)
        return None
    return fd


def _make_readonly(path):
    # A symlink root points outside the entry; walking it would
    # chmod the target tree.
    if os.path.islink(path):
        return
    for root, _dirs, files in os.walk(path):
        try:
            os.chmod(root, 0o555)
        except OSError:
            pass
        for name in files:
            fpath = os.path.join(root, name)
            try:
                st = os.lstat(fpath)
            except OSError:
                continue
            # A build may emit a symlink or hard link to a file outside
            # the entry. chmod follows both, so changing the mode here
            # would mutate the source the link points at.
            if stat.S_ISLNK(st.st_mode) or st.st_nlink > 1:
                continue
            try:
                os.chmod(fpath, 0o444 | (0o111 if st.st_mode & 0o111 else 0))
            except OSError:
                pass


def expected_outputs(produces, meta):
    """Declared outputs of a component, relative to its entry dir:
    the caller's `produces` when given, else the Makefile metadata's
    executables (bin/) and libraries (lib/)."""
    expected = list(produces or [])
    if not expected:
        for exe in (meta.get("executables") or "").split():
            expected.append(os.path.join("bin", exe))
        for lib in (meta.get("libraries") or "").split():
            expected.append(os.path.join("lib", lib))
    return expected


def published_executable(entry, artifact, repo_root):
    """Resolve the primary executable path under a published entry.

    The single implementation of artifact executable resolution:
    with exactly one declared output that output wins; otherwise the
    first Makefile-metadata executable under bin/. Falls back to the
    entry itself when neither is known. `artifact` is duck-typed
    (the catalog Artifact: .component, .produces)."""
    produces = list(getattr(artifact, "produces", []) or [])
    if len(produces) == 1:
        return os.path.join(entry, produces[0])
    try:
        meta = metadata(os.path.join(repo_root, artifact.component))
        exes = (meta.get("executables") or "").split()
        if exes:
            return os.path.join(entry, "bin", exes[0])
    except Exception:
        pass
    return entry


def _validate(entry, produces, meta):
    expected = expected_outputs(produces, meta)
    for rel in expected:
        path = os.path.join(entry, rel)
        if not os.path.isfile(path):
            return False, f"missing expected output {rel}"
        # Executable outputs (service binaries under bin/ and merged
        # unit binaries under tests/) must actually be executable;
        # library payloads (lib/) need only exist.
        if ("/bin/" in f"/{rel}" or "/tests/" in f"/{rel}") \
                and not os.access(path, os.X_OK):
            return False, f"expected output {rel} is not executable"
    return True, ""


def prepare(component_dir, *, cache=None, jobs=2, mode="reuse",
            make_vars=None, make_targets=None, produces=None, label="",
            builder="make", cmake_targets=None):
    """Resolve or build one artifact. Returns a result dict.

    mode:
      reuse      — cache allowed (reuse a valid published entry, else build);
      reuse-only — consume a valid published entry only; never build, prune,
                   stage or otherwise mutate the cache; a miss is a failure;
      cold       — never reuse; always build into a run-private directory;
      off        — like cold, no cache reads or writes.
    """
    if mode not in ("reuse", "reuse-only", "cold", "off"):
        raise ValueError(f"unknown artifact mode: {mode!r}")
    if builder not in ("make", "cmake"):
        raise ValueError(f"unknown builder: {builder!r}")
    make_vars = dict(make_vars or {})
    make_targets = list(make_targets or [])
    cmake_targets = list(cmake_targets or [])
    t0 = time.monotonic()
    if builder == "cmake":
        digest, fp_text = _cmake_fingerprint(component_dir, cmake_targets)
        meta = metadata_cmake(produces)
    else:
        digest, fp_text = fingerprint(component_dir, make_vars)
        meta = metadata(component_dir)
    comp_name = os.path.basename(os.path.abspath(component_dir))
    variant = hashlib.sha256(
        json.dumps({"b": builder, "v": make_vars, "t": make_targets,
                    "c": cmake_targets}, sort_keys=True).encode()
    ).hexdigest()[:12]
    if mode in ("cold", "off"):
        key = hashlib.sha256(f"{digest}|{variant}|cold|{os.getpid()}|{int(t0*1000)}".encode()).hexdigest()[:40]
        entry = None  # run-private, built below without cache
    else:
        full = hashlib.sha256(f"{digest}|{variant}".encode()).hexdigest()
        key = full[:40]
        entry = os.path.join(cache, f"{comp_name}-{key}") if cache else None

    base = {"component": comp_name, "label": label, "key": key,
            "fingerprint": fp_text}

    why = ""
    if entry and os.path.isdir(entry):
        ok, why = _validate(entry, produces, meta)
        if ok:
            return {**base, "status": "hit", "entry": entry,
                    "resolve_ms": int((time.monotonic() - t0) * 1000)}
        if mode == "reuse-only":
            # Never rename/delete cache contents in reuse-only mode:
            # an invalid entry is simply unusable, and no build follows.
            return {**base, "status": "miss", "entry": None, "error": why,
                    "resolve_ms": int((time.monotonic() - t0) * 1000)}
        # An invalid entry is never served; fall through and rebuild.
        # Keep it aside rather than deleting evidence under a peer run.
        broken = entry + f".invalid-{os.getpid()}"
        try:
            os.rename(entry, broken)
            entry = os.path.join(cache, f"{comp_name}-{key}")
        except OSError:
            entry = None

    if mode == "reuse-only":
        detail = f" ({why})" if entry else ": no published entry"
        return {**base, "status": "miss", "entry": None,
                "error": f"cache miss for key {key}{detail}",
                "resolve_ms": int((time.monotonic() - t0) * 1000)}

    if cache and mode == "reuse":
        clean_stale_staging(cache, os.path.basename(os.path.abspath(component_dir)))

    if mode == "reuse":
        lockdir = os.path.join(cache, ".locks")
        os.makedirs(lockdir, exist_ok=True)
        lockfd = os.open(os.path.join(lockdir, key + ".lock"),
                         os.O_CREAT | os.O_RDWR, 0o644)
        staging_parent = cache
    else:
        lockfd = None
        staging_parent = cache
        entry = None
    try:
        if lockfd is not None:
            fcntl.flock(lockfd, fcntl.LOCK_EX)
            if entry and os.path.isdir(entry):
                ok, why = _validate(entry, produces, meta)
                if ok:
                    return {**base, "status": "hit-locked", "entry": entry,
                            "resolve_ms": int((time.monotonic() - t0) * 1000)}
        staging = os.path.join(
            staging_parent,
            f".staging-{comp_name}-{key}-{os.getpid()}-{int(time.monotonic()*1000)%10**8}")
        shutil.rmtree(staging, ignore_errors=True)
        os.makedirs(staging)
        # The src/lib objects are compiled once for all artifacts (see
        # src/build/shared.mk); each staging tree gets its own copy of
        # the archives. The scheduler names one directory per run, so a
        # cold run still compiles everything itself.
        shared_dir = os.environ.get("VB_SHARED_DIR") or os.path.join(
            staging_parent if mode == "reuse" else staging, ".shared-libs")
        build_t0 = time.monotonic()
        if builder == "cmake":
            configure = ["cmake", "-S", component_dir, "-B", staging,
                         "-DCMAKE_BUILD_TYPE=Release"]
            res = _run(configure)
            if res.returncode == 0:
                build = ["cmake", "--build", staging, "-j", str(max(1, int(jobs)))]
                if cmake_targets:
                    build += ["--target", *cmake_targets]
                res = _run(build)
        else:
            cmd = ["make", "-s", "-C", component_dir, "-j", str(max(1, int(jobs))),
                   f"BUILD_DIR={staging}", f"VB_SHARED_DIR={shared_dir}"]
            cmd += [f"{k}={v}" for k, v in sorted(make_vars.items())]
            cmd += [t.replace("@BUILD@", staging) for t in make_targets]
            res = _run(cmd)
        if res.returncode != 0:
            shutil.rmtree(staging, ignore_errors=True)
            return {**base, "status": "failed", "entry": None,
                    "error": (res.stdout + res.stderr)[-4000:],
                    "compile_ms": int((time.monotonic() - build_t0) * 1000)}
        ok, why = _validate(staging, produces, meta)
        if not ok:
            shutil.rmtree(staging, ignore_errors=True)
            return {**base, "status": "invalid", "entry": None, "error": why,
                    "compile_ms": int((time.monotonic() - build_t0) * 1000)}
        compile_ms = int((time.monotonic() - build_t0) * 1000)
        if mode == "reuse" and entry:
            try:
                os.rename(staging, entry)
            except OSError:
                # A peer published first; both trees came from the
                # same inputs, so reuse theirs.
                shutil.rmtree(staging, ignore_errors=True)
                if not os.path.isdir(entry):
                    return {**base, "status": "failed", "entry": None,
                            "error": "publication race lost and no entry present",
                            "compile_ms": compile_ms}
            _make_readonly(entry)
            return {**base, "status": "built", "entry": entry,
                    "resolve_ms": int((time.monotonic() - t0) * 1000),
                    "compile_ms": compile_ms}
        return {**base, "status": "built-private", "entry": staging,
                "resolve_ms": int((time.monotonic() - t0) * 1000),
                "compile_ms": compile_ms}
    finally:
        if lockfd is not None:
            os.close(lockfd)


def main(argv=None):
    ap = argparse.ArgumentParser(description="Prepare one native artifact")
    ap.add_argument("component_dir")
    ap.add_argument("--cache", default=None)
    ap.add_argument("--jobs", type=int, default=2)
    ap.add_argument("--mode", choices=["reuse", "reuse-only", "cold", "off"], default="reuse")
    ap.add_argument("--builder", choices=["make", "cmake"], default="make")
    ap.add_argument("--make-var", action="append", default=[])
    ap.add_argument("--make-target", action="append", default=[])
    ap.add_argument("--cmake-target", action="append", default=[])
    ap.add_argument("--produces", action="append", default=[])
    ap.add_argument("--label", default="")
    ap.add_argument("--prune", action="store_true", help="prune old entries after success")
    a = ap.parse_args(argv)
    make_vars = {}
    for item in a.make_var:
        if "=" in item:
            k, v = item.split("=", 1)
            make_vars[k] = v
    try:
        result = prepare(a.component_dir, cache=cache_root(a.cache), jobs=a.jobs,
                         mode=a.mode, make_vars=make_vars,
                         make_targets=a.make_target, produces=a.produces,
                         label=a.label, builder=a.builder,
                         cmake_targets=a.cmake_target)
    except Exception as exc:  # fingerprint/metadata failure
        print(json.dumps({"status": "failed", "error": str(exc)}))
        return 1
    if a.prune and result.get("status") in ("hit", "hit-locked", "built"):
        root = cache_root(a.cache)
        prune(root, os.path.basename(os.path.abspath(a.component_dir)))
        clean_stale_staging(root, os.path.basename(os.path.abspath(a.component_dir)))
    print(json.dumps(result, sort_keys=True))
    return 0 if result.get("entry") else 1


if __name__ == "__main__":
    sys.exit(main())
