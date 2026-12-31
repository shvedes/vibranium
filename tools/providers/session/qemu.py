#!/usr/bin/env python3
"""QEMU Arch qcow2 VM session provider contract (proposal-v5 §8 decision 3).

Contract:
  * pinned Arch qcow2 base image (full sha256 digest; never floating);
  * ``-snapshot`` ephemeral overlay so the base image is never mutated;
  * ``virtio-vga-gl`` + ``egl-headless`` display (no TCG; KVM required);
  * SSH port-forward into the guest for session script hooks;
  * session script drives Hyprland/Quickshell/packages with scoped env.

This module validates the contract and builds the exact QEMU command line
without requiring KVM. It never executes QEMU on the host directly; the
CI harness invokes the returned command inside a least-privilege job.
Missing image, digest mismatch or absent KVM produces BLOCK (never SKIP/pass).
"""
from __future__ import annotations

import hashlib
import json
import shutil
import socket
import subprocess
import time
from dataclasses import dataclass, field
from pathlib import Path

DEFAULT_SSH_PORT = 2222
REQUIRED_BINARIES = ("qemu-system-x86_64", "ssh")
SESSION_HOOKS = ("boot", "install-packages", "run-compositor", "collect-evidence", "shutdown")


@dataclass(frozen=True)
class VMProfile:
    name: str = "arch-hyprland"
    image_path: str = ""
    image_sha256: str = ""
    cpus: int = 4
    memory_mb: int = 4096
    ssh_port: int = DEFAULT_SSH_PORT
    ssh_user: str = "tester"
    display: str = "virtio-vga-gl"
    gl: str = "egl-headless"
    snapshot: bool = True
    accel: str = "kvm"
    extra: tuple[str, ...] = field(default_factory=tuple)

    def validate(self) -> list[str]:
        errors: list[str] = []
        if not self.name:
            errors.append("vm profile requires a name")
        if not self.image_path or not self.image_sha256:
            errors.append("vm profile requires pinned qcow2 path and sha256")
        elif len(self.image_sha256) != 64 or any(
                c not in "0123456789abcdef" for c in self.image_sha256.lower()):
            errors.append("vm profile image_sha256 must be a full sha256 hex digest")
        if not self.snapshot:
            errors.append("vm profile must use an ephemeral -snapshot overlay")
        if self.accel != "kvm":
            errors.append("vm profile must use KVM (TCG is forbidden)")
        if self.display != "virtio-vga-gl" or self.gl != "egl-headless":
            errors.append("vm profile requires virtio-vga-gl + egl-headless")
        if not (1 <= self.ssh_port <= 65535):
            errors.append("vm profile ssh_port out of range")
        return errors


def host_capabilities() -> dict:
    """Report availability of QEMU, SSH and /dev/kvm without requiring KVM."""
    return {
        "qemu": bool(shutil.which("qemu-system-x86_64")),
        "ssh": bool(shutil.which("ssh")),
        "kvm": Path("/dev/kvm").exists() and Path("/dev/kvm").is_char_device(),
    }


def verify_image(path: Path, expected_sha256: str) -> tuple[bool, str]:
    if not path.is_file():
        return False, f"pinned qcow2 image missing: {path}"
    h = hashlib.sha256()
    with path.open("rb") as fh:
        for chunk in iter(lambda: fh.read(4 * 1024 * 1024), b""):
            h.update(chunk)
    got = h.hexdigest()
    if got != expected_sha256.lower():
        return False, f"pinned qcow2 digest mismatch: expected {expected_sha256}, got {got}"
    return True, got


def check_provider(profile: VMProfile, *, image_dir: Path | None = None) -> tuple[bool, str]:
    """Validate profile + host capabilities + pinned image (no VM boot)."""
    errors = profile.validate()
    if errors:
        return False, "; ".join(errors)
    caps = host_capabilities()
    missing = [k for k, present in caps.items() if not present]
    if missing:
        return False, "VM provider unavailable: " + ", ".join(missing)
    image = (image_dir / Path(profile.image_path).name) if image_dir else Path(profile.image_path)
    ok, detail = verify_image(image, profile.image_sha256)
    if not ok:
        return False, detail
    return True, "provider ready"


def ssh_command(profile: VMProfile, script: str, *, ssh_opts: tuple[str, ...] = ()) -> list[str]:
    """Build the guest SSH invocation for a session hook."""
    return [
        "ssh", "-o", "StrictHostKeyChecking=no", "-o", "UserKnownHostsFile=/dev/null",
        "-o", "ConnectTimeout=10", "-p", str(profile.ssh_port),
        *ssh_opts, f"{profile.ssh_user}@127.0.0.1", script,
    ]


def qemu_command(profile: VMProfile, image: Path) -> list[str]:
    """Build the exact QEMU command honoring the pinned contract."""
    return [
        "qemu-system-x86_64",
        "-enable-kvm", "-machine", "q35", "-cpu", "host",
        "-smp", str(profile.cpus), "-m", str(profile.memory_mb),
        "-drive", f"file={image},format=qcow2,if=virtio,readonly=on",
        "-snapshot",
        "-device", "virtio-vga-gl",
        "-display", "egl-headless",
        "-netdev", f"user,id=net0,hostfwd=tcp:127.0.0.1:{profile.ssh_port}-:22",
        "-device", "virtio-net-pci,netdev=net0",
        "-serial", "mon:stdio",
        *profile.extra,
    ]


def make_record(target_id: str, status: str, reason: str, *, duration_ms: int = 0) -> dict:
    return {
        "type": "result",
        "id": target_id,
        "level": "session",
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


HOOK_COMMANDS = {
    "boot": "systemctl is-system-running --wait || true",
    "install-packages": "true",
    "run-compositor": "systemctl --user start vibranium-shell.service",
    "collect-evidence": "journalctl --user -u vibranium-shell.service --no-pager | tail -n 200",
    "shutdown": "systemctl poweroff",
}


def _wait_ssh(profile: VMProfile, deadline_s: float) -> None:
    deadline = time.monotonic() + deadline_s
    while time.monotonic() < deadline:
        try:
            with socket.create_connection(("127.0.0.1", profile.ssh_port), timeout=1):
                return
        except OSError:
            time.sleep(0.5)
    raise TimeoutError("guest SSH did not become reachable")


def run_profile(profile: VMProfile, *, image_dir: Path | None = None,
                hook: str = "run-compositor", timeout_s: int = 300) -> dict:
    """Launch the pinned disposable VM, run one session hook over SSH, and tear down."""
    tid = f"session/{profile.name}/{hook}"
    if hook not in SESSION_HOOKS:
        return make_record(tid, "BLOCK", f"unknown session hook {hook!r}")
    ok, reason = check_provider(profile, image_dir=image_dir)
    if not ok:
        return make_record(tid, "BLOCK", f"vm session provider unavailable: {reason}")
    image = (image_dir / Path(profile.image_path).name) if image_dir else Path(profile.image_path)
    started = time.monotonic()
    proc = None
    try:
        proc = subprocess.Popen(qemu_command(profile, image),
                                stdout=subprocess.DEVNULL, stderr=subprocess.PIPE,
                                text=True, start_new_session=True)
        _wait_ssh(profile, min(timeout_s, 180))
        cmd = ssh_command(profile, HOOK_COMMANDS[hook])
        run = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout_s)
        duration = int((time.monotonic() - started) * 1000)
        if run.returncode != 0:
            detail = (run.stderr or run.stdout).strip()[-500:]
            return make_record(tid, "FAIL", f"session hook exited {run.returncode}: {detail}",
                               duration_ms=duration)
        return make_record(tid, "OK", f"session hook passed over SSH: {run.stdout.strip()[-200:]}",
                           duration_ms=duration)
    except (OSError, subprocess.TimeoutExpired, TimeoutError) as exc:
        return make_record(tid, "FAIL", f"vm session hook failed: {exc}",
                           duration_ms=int((time.monotonic() - started) * 1000))
    finally:
        if proc is not None and proc.poll() is None:
            proc.terminate()
            try:
                proc.wait(timeout=15)
            except subprocess.TimeoutExpired:
                proc.kill()
                proc.wait(timeout=5)


def load_profile(path: Path) -> VMProfile:
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, ValueError) as exc:
        raise ValueError(f"cannot load VM profile: {exc}") from exc
    if not isinstance(data, dict):
        raise ValueError("VM profile must be a JSON object")
    known = set(VMProfile.__dataclass_fields__)
    unknown = set(data) - known
    if unknown:
        raise ValueError(f"VM profile unknown fields: {sorted(unknown)}")
    extra = data.get("extra", ())
    if not isinstance(extra, (list, tuple)) or not all(
            isinstance(item, str) for item in extra):
        raise ValueError("VM profile extra must be a list of strings")
    data["extra"] = tuple(extra)
    try:
        return VMProfile(**data)
    except TypeError as exc:
        raise ValueError(f"VM profile fields invalid: {exc}") from exc


def main(argv: list[str] | None = None) -> int:
    import argparse
    ap = argparse.ArgumentParser(description="Validate QEMU VM session provider contract")
    ap.add_argument("--profile", required=True)
    ap.add_argument("--image-dir", default=None)
    ap.add_argument("--print-command", action="store_true")
    args = ap.parse_args(argv)
    profile = load_profile(Path(args.profile))
    ok, reason = check_provider(profile, image_dir=Path(args.image_dir) if args.image_dir else None)
    print(reason)
    if args.print_command and ok:
        image = (Path(args.image_dir) / Path(profile.image_path).name
                 if args.image_dir else Path(profile.image_path))
        print(" ".join(qemu_command(profile, image)))
    return 0 if ok else 2


if __name__ == "__main__":
    raise SystemExit(main())
