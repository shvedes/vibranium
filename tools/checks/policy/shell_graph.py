#!/usr/bin/env python3
"""Policy-plane shell snapshot helpers built on the shared source_analysis."""
from __future__ import annotations

import os
import re
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from source_analysis import PIN, Snapshot  # noqa: E402

__all__ = ["PIN", "Snapshot", "shell_snapshot"]


def augment_common_symlinks(snap: Snapshot) -> Snapshot:
    """Include symlink forwarders and the boot VibraniumContext directory.

    The snapshot skips symlinks; imports naming an old Common path still
    resolve through the forwarder and are part of the declared surface.
    """
    for root, dirs, names in os.walk(snap.shell_dir):
        dirs.sort()
        for name in names:
            full = os.path.join(root, name)
            if os.path.islink(full) and name.endswith((".qml", ".js")):
                snap.exists.add(snap.rel(full))
    ctx_dir = os.path.join(snap.shell_dir, "boot", "VibraniumContext")
    if os.path.isdir(ctx_dir):
        for name in sorted(os.listdir(ctx_dir)):
            if name.endswith((".qml", ".js")) or name == "qmldir":
                snap.exists.add(f"shell/boot/VibraniumContext/{name}")
    return snap


def shell_snapshot(root: Path, shell_dir: str | None = None) -> Snapshot:
    base = Path(shell_dir).resolve() if shell_dir else (root / "shell")
    return augment_common_symlinks(Snapshot.build(str(base)))


def layer_files(snap: Snapshot, layer: str) -> int:
    """Count regular authored files plus symlink forwarders in one layer."""
    if layer == "composition":
        return len([f for f in snap.files if re.match(r"^shell/[^/]+\.(qml|js)$", f)])
    count = len([f for f in snap.files
                 if f.startswith(f"shell/{layer}/")
                 and (f.endswith(".qml") or f.endswith(".js"))])
    layer_root = os.path.join(snap.shell_dir, layer)
    for root, _dirs, names in os.walk(layer_root):
        for name in names:
            if name.endswith((".qml", ".js")) and os.path.islink(os.path.join(root, name)):
                count += 1
    return count
