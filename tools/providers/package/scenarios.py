#!/usr/bin/env python3
"""Package lifecycle scenarios for systemd container provider.

Fresh / upgrade / from-generation / remove / migrate / first-login / rollback
scenarios consume only built packages from the same workflow run. The container boundary is a disposable
systemd-nspawn or Podman/Docker container with private homes; the host is
never modified.

Each scenario returns a runner-compatible result dict:
  ``{"type": "result", "id": "package/<scenario>", "status": "OK"|"BLOCK"|"FAIL", ...}``
When the provider or package inputs are absent the status is BLOCK with an
explicit reason (gate debt, never SKIP or pass).
"""
from __future__ import annotations

import json
import shutil
import subprocess
from pathlib import Path

SCENARIOS = ("fresh", "upgrade", "from-generation", "remove", "migrate", "first-login", "rollback")
BLOCK_PROVIDER = "package provider unavailable (systemd container runtime or packages absent)"


def provider_available(packages_dir: Path) -> tuple[bool, str]:
    """Check provider binaries and same-run package inputs."""
    runtime = shutil.which("systemd-nspawn") or shutil.which("podman") or shutil.which("docker")
    if not runtime:
        return False, "no systemd-nspawn/podman/docker runtime available"
    manifest = packages_dir / "manifest.json"
    if not manifest.is_file():
        return False, "no package manifest in same-run build outputs"
    try:
        data = json.loads(manifest.read_text(encoding="utf-8"))
    except (OSError, ValueError) as exc:
        return False, f"invalid package manifest: {exc}"
    pkgs = data.get("packages", [])
    if not isinstance(pkgs, list) or not pkgs:
        return False, "no built packages in same-run build outputs"
    missing = [p for p in pkgs if not (packages_dir / p).is_file()]
    if missing:
        return False, f"missing package files: {', '.join(missing[:3])}"
    return True, runtime


def make_record(target_id: str, status: str, reason: str, *,
                duration_ms: int = 0) -> dict:
    return {
        "type": "result",
        "id": target_id,
        "level": "package",
        "plane": "behavior",
        "status": status,
        "reason": reason,
        "duration_ms": duration_ms,
        "passed": 1 if status == "OK" else 0,
        "failed": 1 if status in ("FAIL", "BLOCK") else 0,
        "skipped": 0,
        "total_checks": 1,
        "total_failed": 1 if status in ("FAIL", "BLOCK") else 0,
        "total_skipped": 0,
    }


def container_prefix(packages_dir: Path) -> list[str]:
    """Return the verified container-harness command prefix for this run."""
    script = Path(__file__).resolve().parent / "container.sh"
    return ["bash", str(script), str(packages_dir)]


def run_scenario(name: str, packages_dir: Path, *, command_prefix: list[str] | None = None,
                 dry_run: bool = False) -> dict:
    """Execute one package scenario in an isolated private root.

    When dry_run or no command_prefix is provided, validates the scenario
    contract and package inputs without mutating the host. Real container
    commands are supplied by the runner/CI harness via ``command_prefix``.
    """
    tid = f"package/{name}"
    if name not in SCENARIOS:
        return make_record(tid, "BLOCK", f"unknown package scenario {name!r}")
    ok, detail = provider_available(packages_dir)
    if not ok:
        return make_record(tid, "BLOCK", f"{BLOCK_PROVIDER}: {detail}")
    if dry_run or not command_prefix:
        return make_record(tid, "BLOCK",
                           f"{BLOCK_PROVIDER}: no verified container harness command for {name}")
    try:
        proc = subprocess.run(command_prefix + [name], stdout=subprocess.PIPE,
                              stderr=subprocess.STDOUT, text=True, check=False, timeout=900)
    except (OSError, subprocess.TimeoutExpired) as exc:
        return make_record(tid, "BLOCK", f"package scenario {name} could not run: {exc}")
    if proc.returncode != 0:
        return make_record(tid, "FAIL",
                           f"package scenario {name} failed (exit {proc.returncode}): "
                           f"{proc.stdout[-500:]}")
    reason = f"package scenario {name} passed in private container"
    if name == "upgrade":
        if (packages_dir / "previous").is_dir():
            reason += " (upgraded from staged previous version)"
        else:
            reason += " (reinstall when /packages/previous is not staged)"
    return make_record(tid, "OK", reason)
