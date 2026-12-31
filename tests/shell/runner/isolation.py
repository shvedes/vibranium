"""Private per-target execution environments.

Environment hygiene is *not* a sandbox: a process can still open
absolute paths or sockets it knows about. What this module guarantees
is that the runner never *hands* a test the invoking desktop session:
every XDG root, the runtime dir, the bus address, the display
variables and the Vibranium roots are private to the target, and
session-service discovery variables are dropped or pinned to private
endpoints. See ARCHITECTURE.md ("Isolation and its limits").
"""
from __future__ import annotations

import os
import signal
import subprocess
import time
from dataclasses import dataclass

# Variables copied from the invoking environment (tool resolution and
# terminal basics only). Everything else is constructed here.
ALLOWLIST = {"PATH", "TERM", "COLORTERM"}

# Session-service variables that must never reach a test: dropped,
# then replaced where a private endpoint is provided.
DROP = {
    "HOME", "XDG_CONFIG_HOME", "XDG_CACHE_HOME", "XDG_DATA_HOME",
    "XDG_STATE_HOME", "XDG_RUNTIME_DIR", "TMPDIR",
    "WAYLAND_DISPLAY", "DISPLAY", "HYPRLAND_INSTANCE_SIGNATURE",
    "DBUS_SESSION_BUS_ADDRESS", "DBUS_SYSTEM_BUS_ADDRESS",
    "QT_QPA_PLATFORMTHEME", "XDG_CURRENT_DESKTOP", "XDG_SESSION_TYPE",
    "DESKTOP_SESSION", "GSETTINGS_BACKEND", "GTK_THEME",
    "GTK2_RC_FILES", "GTK3_RC_FILES", "QT_STYLE_OVERRIDE",
    "PULSE_SERVER", "PIPEWIRE_RUNTIME_DIR", "PIPEWIRE_REMOTE",
    "SPA_PLUGIN_DIR", "CUPS_SERVER", "XAUTHORITY",
    "GST_REGISTRY", "GST_REGISTRY_FORK", "LIBVA_DRIVER_NAME",
    "SSH_AUTH_SOCK", "SESSION_MANAGER",
    # Native resolution must come from this run's artifact plan only.
    "VIBRANIUM_NATIVE_ROOT", "VIBRANIUM_NATIVE_CACHE",
    "VIBRANIUM_NATIVE_STATE", "VIBRANIUM_FILE_MANAGER_BACKEND",
    "VIBRANIUM_TEXT_EDITOR_BACKEND", "VIBRANIUM_MEDIA_PLAYER_BACKEND",
    "VIBRANIUM_AUDIO_SETTINGS_BACKEND", "VIBRANIUM_DAEMON_BACKEND",
    "VB_FILE_PICKER_PORTAL_BIN",
    "LD_LIBRARY_PATH", "LD_PRELOAD",
    "QML2_IMPORT_PATH", "QML_IMPORT_PATH", "QT_PLUGIN_PATH",
    "QT_QPA_PLATFORM_PLUGIN_PATH",
}

# The shared-library modules (Vibranium.Common.*) live under the
# checkout's src/ui-kit/ tree, mirroring the shell service's QML_IMPORT_PATH.
# Tests construct it here instead of inheriting the invoking session's,
# so a stray host value can never shadow the checkout copy.
_DEFAULT_REPO_ROOT = os.path.dirname(os.path.dirname(os.path.dirname(
    os.path.dirname(os.path.abspath(__file__)))))
REPO_QML_IMPORT_PATH = os.path.join(_DEFAULT_REPO_ROOT, "src", "ui-kit")


def repo_qml_import_path(repo_root=None):
    """QML import root for one checkout; explicit root wins over legacy derivation."""
    root = repo_root or os.environ.get("VB_REPO_ROOT") or _DEFAULT_REPO_ROOT
    return os.path.join(root, "src", "ui-kit")

PRIVATE_DIRS = ("home", "config", "cache", "state", "data", "run", "run/vibranium", "tmp", "work")


def make_private_root(parent, name):
    path = os.path.join(parent, name)
    os.makedirs(path, mode=0o700, exist_ok=True)
    try:
        os.chmod(path, 0o700)
    except OSError:
        pass
    for sub in PRIVATE_DIRS:
        sub_path = os.path.join(path, sub)
        os.makedirs(sub_path, mode=0o700, exist_ok=True)
        try:
            os.chmod(sub_path, 0o700)
        except OSError:
            pass
    return path


def sanitized_path(base_path, host_home=None):
    """Keep absolute, existing system PATH entries.

    Directories under the invoking user's home are dropped: the
    installed Vibranium generation links native binaries into
    ~/.local/bin, and a test must only resolve the run's artifact plan.
    """
    home = host_home or os.environ.get("HOME") or os.path.expanduser("~")
    entries = []
    for entry in (base_path or "").split(":"):
        if not entry or not os.path.isabs(entry) or not os.path.isdir(entry):
            continue
        if home and home != "/" and (entry == home or entry.startswith(home + os.sep)):
            continue
        if entry not in entries:
            entries.append(entry)
    for fallback in ("/usr/bin", "/bin", "/usr/local/bin"):
        if fallback not in entries:
            entries.append(fallback)
    return ":".join(entries)


def build_env(base_env, root, *, bus_address="", extra=None, no_color=True,
              repo_root=None):
    """Construct the environment for one target rooted at `root`."""
    env = {}
    for key in ALLOWLIST:
        if key in base_env:
            env[key] = base_env[key]
    env["PATH"] = sanitized_path(base_env.get("PATH", ""), base_env.get("HOME"))
    # Nothing from DROP survives, even if allowlisted by accident.
    for key in DROP:
        env.pop(key, None)

    env["HOME"] = os.path.join(root, "home")
    env["XDG_CONFIG_HOME"] = os.path.join(root, "config")
    env["XDG_CACHE_HOME"] = os.path.join(root, "cache")
    env["XDG_STATE_HOME"] = os.path.join(root, "state")
    env["XDG_DATA_HOME"] = os.path.join(root, "data")
    env["XDG_RUNTIME_DIR"] = os.path.join(root, "run")
    env["TMPDIR"] = os.path.join(root, "tmp")

    env["QT_QPA_PLATFORM"] = "offscreen"
    env["QML_IMPORT_PATH"] = repo_qml_import_path(repo_root)
    # No suite may write Python bytecode into the checkout: concurrent
    # targets would otherwise race the fresh-checkout integrity digest
    # in `qml/paths-presence` (see suites/qml/paths-presence-test.sh).
    env["PYTHONDONTWRITEBYTECODE"] = "1"
    if no_color:
        env["NO_COLOR"] = "1"
    env["TERM"] = "dumb"
    env["LANG"] = "C.UTF-8"
    env["LC_ALL"] = "C.UTF-8"
    env["TZ"] = "UTC"

    # Private service endpoints. The private session bus is started by
    # the scheduler per target; pointing PipeWire's runtime dir at the
    # private runtime dir means its socket simply does not exist.
    if bus_address:
        env["DBUS_SESSION_BUS_ADDRESS"] = bus_address
    env["PIPEWIRE_RUNTIME_DIR"] = os.path.join(root, "run")
    env["PULSE_SERVER"] = "unix:" + os.path.join(root, "run", "pulse", "native")

    # Vibranium roots: state/cache/runtime are per-target; the native
    # root is an empty private directory so an unprepared binary can
    # never resolve to the user's installed generation.
    env["VIBRANIUM_STATE"] = os.path.join(root, "state", "vibranium")
    env["VIBRANIUM_CACHE"] = os.path.join(root, "cache", "vibranium")
    env["VIBRANIUM_RUNTIME"] = os.path.join(root, "run", "vibranium")
    env["VIBRANIUM_NATIVE_ROOT"] = os.path.join(root, "native-root")
    env["VIBRANIUM_NATIVE_CACHE"] = os.path.join(root, "cache", "vibranium-native")
    env["VIBRANIUM_NATIVE_STATE"] = os.path.join(root, "state", "vibranium-native")

    if extra:
        env.update(extra)
    return env


# Host variables that change build outputs (and therefore artifact
# identity) when inherited. The environment is constructed from the
# allowlist, so these never arrive; they are stripped again after any
# caller-supplied `extra` as a belt-and-braces guarantee.
BUILD_FLAG_VARS = {
    "CFLAGS", "CXXFLAGS", "CPPFLAGS", "LDFLAGS", "LDLIBS", "CC", "CXX",
}


def build_build_env(base_env, root, *, token="", extra=None):
    """Construct the environment for one artifact (native build) job.

    Same single policy as `build_env` (ALLOWLIST + sanitized PATH,
    private HOME/XDG/TMPDIR under `root`), specialised for builds:
    the repo's `src/commands/` is deliberately NOT prepended to PATH. Builds
    invoke the production Makefiles, which resolve `make`, the
    compiler and `pkg-config` from the system PATH; repo `src/commands/`
    holds user-facing helpers that could shadow system tools.
    (Target jobs get repo `src/commands/` prepended by the scheduler for
    suite-helper resolution — a different contract.)

    No host session variables and no build-affecting variables
    (LD_*, CFLAGS/CXXFLAGS/CPPFLAGS/LDFLAGS/LDLIBS, CC/CXX) survive:
    they would change build outputs and break cache equivalence,
    because the artifact fingerprint hashes the declared make
    variables, not whatever the host happened to export. The run
    token is kept so the scheduler's demonstrably-owned fallback can
    still recognise build descendants if a supervisor dies.
    """
    env = {}
    for key in ALLOWLIST:
        if key in base_env:
            env[key] = base_env[key]
    env["PATH"] = sanitized_path(base_env.get("PATH", ""), base_env.get("HOME"))
    env["TERM"] = "dumb"
    env["LANG"] = "C.UTF-8"
    env["LC_ALL"] = "C.UTF-8"
    env["TZ"] = "UTC"
    env["NO_COLOR"] = "1"
    # Same bytecode policy as target jobs: artifact builds must not
    # leave __pycache__ in the checkout either.
    env["PYTHONDONTWRITEBYTECODE"] = "1"

    for sub in ("home", "config", "cache", "state", "data", "run", "tmp"):
        path = os.path.join(root, sub)
        os.makedirs(path, mode=0o700, exist_ok=True)
        try:
            os.chmod(path, 0o700)
        except OSError:
            pass
    env["HOME"] = os.path.join(root, "home")
    env["XDG_CONFIG_HOME"] = os.path.join(root, "config")
    env["XDG_CACHE_HOME"] = os.path.join(root, "cache")
    env["XDG_STATE_HOME"] = os.path.join(root, "state")
    env["XDG_DATA_HOME"] = os.path.join(root, "data")
    env["XDG_RUNTIME_DIR"] = os.path.join(root, "run")
    env["TMPDIR"] = os.path.join(root, "tmp")

    if token:
        env["VB_TEST_TOKEN"] = token
    if extra:
        env.update(extra)
    for key in list(env):
        if key in BUILD_FLAG_VARS or key.startswith("LD_"):
            del env[key]
    return env


@dataclass
class PrivateBus:
    """Identity of one per-target private session bus daemon."""

    address: str = ""
    pid: int | None = None
    starttime: int = 0


def start_private_bus(private_root):
    """Start a private session bus under `private_root/run`.

    Returns a PrivateBus carrying the daemon pid and its /proc
    start-time, recorded now so the daemon can be identity-verified
    before it is signalled later (a recycled pid must never be
    killed on the strength of an old pid number alone).
    """
    runtime = os.path.join(private_root, "run")
    os.makedirs(runtime, exist_ok=True)
    sock = os.path.join(runtime, "bus")
    if len(sock) > 100:
        sock = "/tmp/vb-bus-" + str(os.getpid()) + "-" + str(int(time.time() * 1000) % 10**7)
    try:
        res = subprocess.run(
            ["dbus-daemon", "--session", f"--address=unix:path={sock}",
             "--fork", "--print-address=1", "--print-pid=1"],
            capture_output=True, text=True, timeout=10, check=False)
        lines = [ln.strip() for ln in res.stdout.splitlines() if ln.strip()]
        if res.returncode == 0 and len(lines) >= 2:
            pid = int(lines[1])
            starttime = 0
            # The daemon exists as soon as its pid was printed; allow
            # a brief settle for /proc visibility.
            from .supervisor import proc_stat  # lazy: see stop_private_bus
            for _ in range(10):
                stat = proc_stat(pid)
                if stat is not None:
                    starttime = stat[2]
                    break
                time.sleep(0.01)
            return PrivateBus(address=lines[0], pid=pid, starttime=starttime)
    except Exception:
        pass
    return PrivateBus()


def stop_private_bus(bus):
    """Stop a private bus only if its recorded identity still verifies.

    The pid must still exist with the recorded start-time and a
    dbus-daemon cmdline; anything unverifiable (recycled pid,
    unknown start-time) is left alone rather than signalled.
    """
    if bus is None or not bus.pid:
        return
    # Lazy import: supervisor.py is a standalone -m entry point with
    # no import-time side effects, but isolation stays importable
    # (e.g. isolation-test) without coupling to it at load time. The
    # identity helpers themselves live in exactly one place.
    from .supervisor import verify_pid_identity
    if not verify_pid_identity(bus.pid, bus.starttime, expect=b"dbus-daemon"):
        return
    try:
        os.kill(bus.pid, signal.SIGTERM)
        deadline = time.monotonic() + 2
        while time.monotonic() < deadline:
            if not verify_pid_identity(bus.pid, bus.starttime, expect=b"dbus-daemon"):
                return
            time.sleep(0.02)
        if verify_pid_identity(bus.pid, bus.starttime, expect=b"dbus-daemon"):
            os.kill(bus.pid, signal.SIGKILL)
    except (ProcessLookupError, PermissionError):
        pass
