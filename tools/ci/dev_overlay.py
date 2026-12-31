#!/usr/bin/env python3
"""Developer overlay and isolated run/session contracts for ``tools/ci/run``.

Implements issue #35 §3.5 developer-overlay behavior:

* ``overlay on <component>`` writes reversible systemd user drop-ins pointing
  a component's services at a developer checkout, with a copied settings store
  by default and a ``--live-data`` guard against unreleased migrations;
* ``overlay off`` removes only drop-ins managed by this tool;
* a durable three-strike counter removes a crash-looping overlay's drop-ins;
* ``run <app>`` and ``session`` build private home/config/state/dbus contracts
  with no live-desktop impact.

Systemd unit activation, compositor behavior and QML/ABI cache effects cannot
be proven headlessly; this module owns the command, state and contract so they
can be tested deterministically and documented honestly.
"""
from __future__ import annotations

import argparse
import fcntl
import json
import os
import re
import shlex
import shutil
import subprocess
import sys
from contextlib import contextmanager
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
MANAGED_MARKER = "# Managed by vb-dev overlay"
DROPIN_NAME = "10-vibranium-dev-overlay.conf"
UNIT_RE = re.compile(r"^[A-Za-z0-9@_.:-]+\.service$")

COMPONENT_UNITS = {
    "shell": ("vibranium-shell.service",),
    "daemon": ("vibranium.service",),
    "clipboard": ("vibranium-clipboard.service",),
    "audio": ("vibranium-audio.service",),
    "equalizer": ("vibranium-equalizer.service",),
    "update": ("vibranium-update.service",),
    "audio-settings": ("app-org.vibranium.AudioSettings.service",),
    "canvas": ("app-org.vibranium.Canvas.service",),
    "document-viewer": ("app-org.vibranium.DocumentViewer.service",),
    "file-manager": ("app-org.vibranium.FileManager.service",),
    "media-player": ("app-org.vibranium.MediaPlayer.service",),
    "mpd-player": ("app-org.vibranium.MpdPlayer.service",),
    "paint": ("app-org.vibranium.Paint.service",),
    "text-editor": ("app-org.vibranium.TextEditor.service",),
    "yt-music": ("app-org.vibranium.YtMusic.service",),
}


def live_state_dir() -> Path:
    value = os.environ.get("VIBRANIUM_STATE")
    if value:
        return Path(value)
    return Path(os.environ.get("XDG_STATE_HOME", str(Path.home() / ".local/state"))) / "vibranium"


def dev_state_dir() -> Path:
    return live_state_dir() / "dev-overlay"


def settings_dir() -> Path:
    return dev_state_dir() / "settings"


def dropin_root() -> Path:
    return Path(os.environ.get("XDG_CONFIG_HOME", str(Path.home() / ".config"))) / "systemd/user"


def state_path() -> Path:
    return dev_state_dir() / "state.json"


def strikes_path() -> Path:
    return dev_state_dir() / "strikes.json"


def read_json(path: Path, default: dict) -> dict:
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
        return data if isinstance(data, dict) else dict(default)
    except (OSError, ValueError):
        return dict(default)


def write_json(path: Path, data: dict) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_name(path.name + f".tmp-{os.getpid()}")
    tmp.write_text(json.dumps(data, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    os.replace(tmp, path)


@contextmanager
def overlay_lock():
    base = dev_state_dir()
    base.mkdir(parents=True, exist_ok=True)
    with (base / "overlay.lock").open("a+", encoding="utf-8") as handle:
        fcntl.flock(handle, fcntl.LOCK_EX)
        try:
            yield
        finally:
            fcntl.flock(handle, fcntl.LOCK_UN)


def daemon_reload() -> None:
    if os.environ.get("VB_DEV_NO_SYSTEMCTL") == "1":
        return
    if shutil.which("systemctl"):
        subprocess.run(["systemctl", "--user", "daemon-reload"],
                       check=False, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)


def component_units(component: str) -> tuple[str, ...]:
    if component.startswith("unit:") and UNIT_RE.fullmatch(component[5:]):
        return (component[5:],)
    if component in COMPONENT_UNITS:
        return COMPONENT_UNITS[component]
    raise ValueError(
        f"unknown overlay component {component!r}; use one of "
        + ", ".join(sorted(COMPONENT_UNITS))
        + ", or unit:<name>.service"
    )


def _package_unit_file(checkout: Path, unit: str) -> Path | None:
    for candidate in (
        checkout / "packaging/systemd/user" / unit,
        Path("/usr/lib/systemd/user") / unit,
    ):
        if candidate.is_file():
            return candidate
    return None


def _dev_executable(checkout: Path, unit: str) -> str:
    """Resolve the checkout-side command for a systemd-activated unit."""
    if unit == "vibranium-shell.service":
        qs = shutil.which("quickshell")
        if not qs:
            raise RuntimeError("quickshell not found on PATH; shell overlay needs a Quickshell binary")
        return f"{qs} -p {checkout / 'shell'}"
    unit_file = _package_unit_file(checkout, unit)
    if unit_file is None:
        raise RuntimeError(f"no unit definition found for {unit}")
    exec_start = ""
    for line in unit_file.read_text(encoding="utf-8").splitlines():
        if line.startswith("ExecStart="):
            exec_start = line.partition("=")[2].strip()
    tokens = exec_start.split()
    if not tokens:
        raise RuntimeError(f"unit {unit} declares no ExecStart")
    if "vb-session-launch" in tokens[0] and "--exec" in tokens:
        # Package units route through the dispatcher; the developer binary
        # lives in the checkout's bin/ or component build folder.
        idx = tokens.index("--exec")
        binary = tokens[idx + 1] if idx + 1 < len(tokens) else ""
    else:
        binary = tokens[0].rsplit("/", 1)[-1]
    if not binary:
        raise RuntimeError(f"unit {unit} declares no executable")
    candidates = [
        checkout / "bin" / binary,
        checkout / "src/commands" / binary,
    ]
    for root in (checkout / "src/services", checkout / "src/apps", checkout / "src/tools"):
        if root.is_dir():
            candidates.extend(sorted(root.glob(f"*/build/{binary}")))
            candidates.extend(sorted(root.glob(f"*/build/bin/{binary}")))
    for candidate in candidates:
        if candidate.is_file() and os.access(candidate, os.X_OK):
            return str(candidate)
    raise RuntimeError(
        f"no developer binary for {unit} ({binary}) under {checkout}; "
        "build it in the checkout before enabling the overlay"
    )


def _qml_import_path(checkout: Path) -> str:
    # QML_IMPORT_PATH lists root folders containing the `Vibranium` namespace,
    # not the namespace folder itself.
    roots = [checkout / "src/ui-kit", checkout / "qml"]
    return ":".join(str(p) for p in roots if p.is_dir()) or str(checkout / "src/ui-kit")


def _checkout_env(checkout: Path, state: Path) -> dict[str, str]:
    return {
        "VIBRANIUM": str(checkout),
        "VIBRANIUM_PATH": str(checkout / "src/commands"),
        "QS_CONFIG_PATH": str(checkout / "shell"),
        "QML_IMPORT_PATH": _qml_import_path(checkout),
        "VIBRANIUM_STATE": str(state),
    }


def _dropin_content(component: str, unit: str, checkout: Path, exec_line: str,
                    state: Path, live_state: Path) -> str:
    runner = checkout / "tools/ci/run"
    # ExecStopPost inherits the service Environment below, where VIBRANIUM_STATE
    # points at the copied settings directory. Strikes and recovery state live
    # with the real overlay state, so the command restores that path explicitly.
    live_state_q = str(live_state).replace("\\", "\\\\").replace('"', '\\"').replace("$", "\\$").replace("`", "\\`")
    strike_cmd = (
        f'bash -c \'[[ "${{SERVICE_RESULT:-}}" == success && "${{EXIT_STATUS:-0}}" == 0 ]] '
        f'&& exit 0; export VIBRANIUM_STATE="{live_state_q}"; exec bash {shlex.quote(str(runner))} overlay strike '
        f'{shlex.quote(component)} --unit {shlex.quote(unit)}\''
    )
    lines = [
        f"{MANAGED_MARKER} ({component})",
        "# Generated by tools/ci/run overlay on; remove with 'vb-dev overlay off'.",
        "",
        "[Unit]",
        "# A crash-looping developer service is removed after 3 failed starts.",
        "StartLimitBurst=3",
        "StartLimitIntervalSec=120",
        "",
        "[Service]",
        "ExecStart=",
        f"ExecStart={exec_line}",
    ]
    for key, value in _checkout_env(checkout, state).items():
        lines.append(f"Environment={key}={value}")
    lines += [
        "Environment=VB_DEV_OVERLAY=1",
        f"Environment=VB_DEV_OVERLAY_COMPONENT={component}",
        f"ExecStopPost={strike_cmd}",
        "",
    ]
    return "\n".join(lines)


def _dropin_path(unit: str) -> Path:
    return dropin_root() / f"{unit}.d" / DROPIN_NAME


def _remove_dropin(path: Path) -> bool:
    if not path.is_file():
        return False
    if MANAGED_MARKER not in path.read_text(encoding="utf-8"):
        raise RuntimeError(f"refusing to delete unmanaged drop-in: {path}")
    path.unlink()
    parent = path.parent
    if parent.is_dir() and not any(parent.iterdir()):
        parent.rmdir()
    return True


def _copy_settings(target: Path) -> list[str]:
    target.mkdir(parents=True, exist_ok=True)
    live = live_state_dir()
    copied: list[str] = []
    for name in ("settings.json", "theme.name", "package-channel"):
        src = live / name
        if src.is_file():
            shutil.copy2(src, target / name)
            copied.append(name)
    cfg_src = Path(os.environ.get("XDG_CONFIG_HOME", str(Path.home() / ".config"))) / "vibranium"
    if cfg_src.is_dir():
        shutil.copytree(cfg_src, target / "config", dirs_exist_ok=True)
        copied.append("config/vibranium")
    # Updates started from an overlaid shell inherit this copied state dir.
    # Record where the live overlay state lives so they can still detect that
    # an overlay is active and refuse to overwrite it or save a channel here.
    (target / ".vb-dev-overlay-state").write_text(str(state_path()) + "\n", encoding="utf-8")
    return copied


def _require_migrations_released(checkout: Path, live_data: bool) -> None:
    if not live_data:
        return
    pending = _unreleased_migrations(checkout)
    if pending:
        raise RuntimeError(
            "--live-data refused: checkout has unreleased migration(s): "
            + ", ".join(pending)
            + "; omit --live-data for copied settings or migrate first"
        )


def _unreleased_migrations(checkout: Path) -> list[str]:
    checkout_migrations = checkout / "migrations"
    if not checkout_migrations.is_dir():
        return []
    applied = live_state_dir() / "migrations"
    pending = []
    for script in sorted(checkout_migrations.glob("*.sh")):
        if not (applied / script.name).is_file():
            pending.append(script.name)
    return pending


def overlay_on(component: str, checkout: Path, live_data: bool, restart: bool = False) -> int:
    units = component_units(component)
    if not checkout.is_dir() or not (checkout / "packaging/compatibility.toml").is_file():
        raise RuntimeError(f"not a Vibranium developer checkout: {checkout}")
    _require_migrations_released(checkout, live_data)
    exec_lines = {unit: _dev_executable(checkout, unit) for unit in units}
    with overlay_lock():
        state = read_json(state_path(), {})
        if state.get("active") and (
            state.get("component") != component
            or state.get("checkout") != str(checkout)
        ):
            raise RuntimeError(
                f"developer overlay is already active for {state.get('component')!r}; "
                "run 'vb-dev overlay off' first"
            )
        target_settings = live_state_dir() if live_data else settings_dir()
        copied: list[str] = []
        if not live_data:
            copied = _copy_settings(target_settings)
        written: list[str] = []
        for unit, exec_line in exec_lines.items():
            path = _dropin_path(unit)
            if path.is_file() and MANAGED_MARKER not in path.read_text(encoding="utf-8"):
                raise RuntimeError(f"refusing to overwrite unmanaged drop-in: {path}")
            path.parent.mkdir(parents=True, exist_ok=True)
            tmp = path.with_name(path.name + f".tmp-{os.getpid()}")
            tmp.write_text(
                _dropin_content(component, unit, checkout, exec_line,
                                target_settings, live_state_dir()),
                encoding="utf-8",
            )
            os.replace(tmp, path)
            written.append(str(path))
        state.update({
            "active": True,
            "component": component,
            "checkout": str(checkout),
            "live_data": bool(live_data),
            "settings_dir": str(target_settings),
            "copied_settings": copied,
            "units": list(units),
            "dropins": written,
        })
        write_json(state_path(), state)
        strikes = read_json(strikes_path(), {})
        if component in strikes:
            strikes.pop(component, None)
            write_json(strikes_path(), strikes)
    daemon_reload()
    print(f"overlay on: {component} ({len(written)} drop-in(s), checkout {checkout})")
    if live_data:
        print("live data enabled: no unreleased migrations in checkout")
    else:
        print(f"settings copied to {target_settings}")
    if restart and shutil.which("systemctl") and os.environ.get("VB_DEV_NO_SYSTEMCTL") != "1":
        subprocess.run(["systemctl", "--user", "restart", *units], check=False)
        print("restarted: " + ", ".join(units))
    else:
        print("restart required to apply: " + ", ".join(units))
    print("caveat: drop-ins cover systemd-activated services only; direct-Exec D-Bus "
          "services and compositor-exec'd Quickshell require 'vb-dev session'")
    return 0


def overlay_off() -> int:
    removed: list[str] = []
    with overlay_lock():
        state = read_json(state_path(), {})
        for path in state.get("dropins", []):
            if _remove_dropin(Path(path)):
                removed.append(path)
        # Also sweep any managed drop-ins from a partial previous removal.
        root = dropin_root()
        if root.is_dir():
            for path in root.glob(f"*.d/{DROPIN_NAME}"):
                if path.is_file() and MANAGED_MARKER in path.read_text(encoding="utf-8"):
                    _remove_dropin(path)
                    removed.append(str(path))
        for path in (state_path(), strikes_path(), dev_state_dir() / "recovery.txt"):
            path.unlink(missing_ok=True)
        if state.get("settings_dir"):
            (Path(state["settings_dir"]) / ".vb-dev-overlay-state").unlink(missing_ok=True)
    daemon_reload()
    print(f"overlay off: removed {len(removed)} drop-in(s)")
    return 0


def overlay_strike(component: str, unit: str | None = None) -> int:
    limit = int(os.environ.get("VB_DEV_OVERLAY_STRIKE_LIMIT", "3"))
    removed = False
    with overlay_lock():
        strikes = read_json(strikes_path(), {})
        count = int(strikes.get(component, 0)) + 1
        strikes[component] = count
        write_json(strikes_path(), strikes)
        state = read_json(state_path(), {})
        if state.get("active") and state.get("component") == component and count >= limit:
            targets = state.get("dropins", [])
            if unit:
                targets = [p for p in targets if Path(p).parent.name == f"{unit}.d"]
            for path in targets:
                _remove_dropin(Path(path))
            state["active"] = False
            state["dropins"] = []
            state["removed_after_strikes"] = count
            state["removed_reason"] = "crash-loop: 3 failed starts"
            write_json(state_path(), state)
            note = dev_state_dir() / "recovery.txt"
            note.write_text(
                f"developer overlay for {component} removed after {count} failed starts; "
                "package runtime left intact\n",
                encoding="utf-8",
            )
            removed = True
    if removed:
        daemon_reload()
        print(f"overlay strike {component}: {count}/{limit}; removed crash-looping overlay")
    else:
        print(f"overlay strike {component}: {count}/{limit}")
    return 0


def overlay_status() -> int:
    state = read_json(state_path(), {})
    strikes = read_json(strikes_path(), {})
    if state.get("active"):
        print(f"active: {state.get('component')} checkout={state.get('checkout')} "
              f"live_data={state.get('live_data')}")
    else:
        print("active: none")
    print("strikes: " + (json.dumps(strikes, sort_keys=True) if strikes else "{}"))
    return 0


def _isolated_root(name: str) -> Path:
    return dev_state_dir() / name


def _isolated_env(checkout: Path, root: Path, mode: str, live_data: bool) -> dict[str, str]:
    _require_migrations_released(checkout, live_data)
    home = root / "home"
    config = root / "config"
    state = root / "state"
    cache = root / "cache"
    runtime = root / "runtime"
    for directory in (home, config, state, cache, runtime):
        directory.mkdir(parents=True, exist_ok=True)
    # XDG_RUNTIME_DIR must be 0700 for Wayland/pipe-wire clients.
    os.chmod(runtime, 0o700)
    skel = checkout / "data/skel/config"
    if skel.is_dir() and not any(config.iterdir()):
        shutil.copytree(skel, config, dirs_exist_ok=True)
    if not live_data:
        for name in ("settings.json", "theme.name"):
            src = live_state_dir() / name
            if src.is_file():
                shutil.copy2(src, state / name)
    env = _checkout_env(checkout, live_state_dir() if live_data else state)
    env.update({
        "HOME": str(home),
        "XDG_CONFIG_HOME": str(config),
        "XDG_STATE_HOME": str(state),
        "XDG_CACHE_HOME": str(cache),
        "XDG_RUNTIME_DIR": str(runtime),
        "QML_DISK_CACHE_PATH": str(cache / "vibranium/qml/dev"),
        "VB_DEV_MODE": mode,
        "VB_DEV_ISOLATED": "1",
    })
    # With a private XDG_RUNTIME_DIR, a relative WAYLAND_DISPLAY (normally a
    # socket name inside the host runtime dir) would point at the private dir
    # and fail to connect. Resolve it to the absolute host socket path.
    wayland = os.environ.get("WAYLAND_DISPLAY")
    host_runtime = os.environ.get("XDG_RUNTIME_DIR")
    if wayland and not wayland.startswith("/") and host_runtime:
        env["WAYLAND_DISPLAY"] = str(Path(host_runtime) / wayland)
    elif wayland:
        env["WAYLAND_DISPLAY"] = wayland
    # Never inherit the resident session bus or generation roots.
    for key in ("DBUS_SESSION_BUS_ADDRESS", "VIBRANIUM_NATIVE_ROOT", "VB_PACKAGE_MODE"):
        env.pop(key, None)
    return env


def dev_run_env(app: str, checkout: Path, live_data: bool) -> dict[str, str]:
    return _isolated_env(checkout, _isolated_root("run") / app, "run", live_data)


def session_env(checkout: Path, live_data: bool) -> dict[str, str]:
    env = _isolated_env(checkout, _isolated_root("session"), "session", live_data)
    env.update({"VB_DEV_PRIVATE_DBUS": "1", "VB_DEV_PRIVATE_HOME": "1"})
    return env


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    sub = ap.add_subparsers(dest="command", required=True)
    on = sub.add_parser("overlay-on")
    on.add_argument("component")
    on.add_argument("--checkout", default=os.environ.get("VB_DEV_CHECKOUT", str(REPO_ROOT)))
    on.add_argument("--live-data", action="store_true")
    on.add_argument("--restart", action="store_true")
    sub.add_parser("overlay-off")
    sub.add_parser("overlay-status")
    strike = sub.add_parser("overlay-strike")
    strike.add_argument("component")
    strike.add_argument("--unit", default=None)
    run = sub.add_parser("run-env")
    run.add_argument("app")
    run.add_argument("--checkout", default=os.environ.get("VB_DEV_CHECKOUT", str(REPO_ROOT)))
    run.add_argument("--live-data", action="store_true")
    sess = sub.add_parser("session-env")
    sess.add_argument("--checkout", default=os.environ.get("VB_DEV_CHECKOUT", str(REPO_ROOT)))
    sess.add_argument("--live-data", action="store_true")
    args = ap.parse_args(argv)
    try:
        if args.command == "overlay-on":
            return overlay_on(args.component, Path(args.checkout).resolve(),
                              args.live_data, args.restart)
        if args.command == "overlay-off":
            return overlay_off()
        if args.command == "overlay-status":
            return overlay_status()
        if args.command == "overlay-strike":
            return overlay_strike(args.component, args.unit)
        if args.command == "run-env":
            env = dev_run_env(args.app, Path(args.checkout).resolve(), args.live_data)
            print("\n".join(f"{k}={v}" for k, v in sorted(env.items())))
            return 0
        if args.command == "session-env":
            env = session_env(Path(args.checkout).resolve(), args.live_data)
            print("\n".join(f"{k}={v}" for k, v in sorted(env.items())))
            return 0
    except (RuntimeError, ValueError) as exc:
        print(f"vb-dev: {exc}", file=sys.stderr)
        return 1
    return 2


if __name__ == "__main__":
    raise SystemExit(main())
