#!/usr/bin/env python3
"""Check installed system versions against packaging/compatibility.toml."""
from __future__ import annotations

import argparse
import os
import re
import subprocess
import sys
import tomllib
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]


def norm_version(value: str) -> tuple:
    value = value.strip().lstrip("v")
    parts = []
    for piece in re.split(r"[.\-+:]", value):
        match = re.match(r"(\d+)", piece)
        parts.append(int(match.group(1)) if match else 0)
    return tuple(parts)


def installed_version(package: str) -> str | None:
    override = os.environ.get("VB_TEST_VERSION_" + package.upper().replace("-", "_"))
    if override is not None:
        return override
    try:
        proc = subprocess.run(["pacman", "-Q", package], capture_output=True,
                              text=True, check=False)
    except OSError:
        return None
    if proc.returncode != 0:
        return None
    fields = proc.stdout.strip().split()
    if len(fields) < 2:
        return None
    return fields[1].rsplit("-", 1)[0]


def check(compat_path: Path, launcher_path: Path | None = None) -> tuple[list[str], dict[str, str]]:
    try:
        data = tomllib.loads(compat_path.read_text(encoding="utf-8"))
    except (OSError, tomllib.TOMLDecodeError) as exc:
        return [f"cannot read compatibility file: {exc}"], {}
    table = data.get("compatibility")
    if not isinstance(table, dict):
        return ["compatibility file has no [compatibility] table"], {}
    errors: list[str] = []
    versions: dict[str, str] = {}
    for package, minimum in sorted(table.items()):
        minimum = str(minimum)
        current = installed_version(package)
        if current is None:
            errors.append(f"{package} is not installed (requires {minimum})")
            continue
        versions[package] = current
        if norm_version(current) < norm_version(minimum):
            errors.append(f"{package} {current} is older than required {minimum}")
    return errors, versions


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--file", default=str(ROOT / "packaging/compatibility.toml"))
    ap.add_argument("--launcher", default=None)
    ap.add_argument("--check", action="store_true")
    args = ap.parse_args(argv)
    if not args.check:
        ap.print_help()
        return 0
    errors, versions = check(Path(args.file), Path(args.launcher) if args.launcher else None)
    if errors:
        for error in errors:
            print(f"compatibility check failed: {error}", file=sys.stderr)
        print("Run 'Update system' first, then retry 'Update Vibranium'.", file=sys.stderr)
        return 1
    print("compatibility OK: " + ", ".join(f"{k} {v}" for k, v in versions.items()))
    return 0


if __name__ == "__main__":
    sys.exit(main())
