#!/usr/bin/env python3
"""Read the single-source repository-relative path homes.

Authority: default/path-constants.conf, one KEY=relative/path line per home.
Python consumers (ownership, manifest, package staging) share this reader so
the path homes have exactly one owner.
"""
from __future__ import annotations

from pathlib import Path

CONF_REL = "default/path-constants.conf"


def load(root: Path) -> dict[str, str]:
    """Return path constants for *root*, preserving the file's key order."""
    path = Path(root) / CONF_REL
    values: dict[str, str] = {}
    for raw in path.read_text(encoding="utf-8").splitlines():
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        key, sep, value = line.partition("=")
        if not sep or not key.strip() or not value.strip():
            raise ValueError(f"{path}: expected KEY=relative/path, got {raw!r}")
        key, value = key.strip(), value.strip()
        if key in values:
            raise ValueError(f"{path}: duplicate key {key!r}")
        if value.startswith("/") or ".." in Path(value).parts:
            raise ValueError(f"{path}: path must be repository-relative: {value!r}")
        values[key] = value
    return values
