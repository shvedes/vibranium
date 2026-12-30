#!/usr/bin/env python3
"""Golden-fixture adapter for static/themes.py.

Holds the captured themes/ snapshot and the path predicates/accessors used by
the suite, so the assertions stay unchanged while no live theme tree is read.
The JSON is produced by gen_themes_fixture.py; no licence terms are inferred
from it (see docs/design/theme-licensing-inventory.md).
"""
from __future__ import annotations

import json
import os
import subprocess
import tempfile

FIXTURE_PATH = os.path.join(os.path.dirname(os.path.abspath(__file__)),
                            "fixtures", "themes-golden.json")
FIXTURE_MD5 = "b2302ea171143ae160fdff6b808b9b66"

GOLDEN = {}


def load(text):
    global GOLDEN
    GOLDEN = json.loads(text)
    return GOLDEN


def c_sorted(items):
    return sorted(items, key=lambda s: str(s).encode("utf-8", "surrogateescape"))


def split(path, themes_dir):
    rel = os.path.relpath(path, themes_dir).replace(os.sep, "/")
    parts = rel.split("/")
    theme = GOLDEN["themes"].get(parts[0]) if parts[0] != "." else None
    return theme, "/".join(parts[1:])


def record(path, themes_dir):
    if not path.startswith(themes_dir + os.sep):
        return None
    theme, rel = split(path, themes_dir)
    return theme["files"].get(rel) if theme else None


def is_dir(path, themes_dir):
    if path == themes_dir:
        return bool(GOLDEN)
    if path.startswith(themes_dir + os.sep):
        theme, rel = split(path, themes_dir)
        return bool(theme) and (rel == "" or any(f.startswith(rel + "/") for f in theme["files"]))
    return os.path.isdir(path)


def is_file(path, themes_dir):
    if path.startswith(themes_dir + os.sep):
        rec = record(path, themes_dir)
        return bool(rec and rec["size"] > 0)
    return os.path.isfile(path) and os.access(path, os.R_OK)


def size(path, themes_dir):
    if path.startswith(themes_dir + os.sep):
        rec = record(path, themes_dir)
        return rec["size"] if rec else 0
    return os.path.getsize(path)


def text(path, themes_dir):
    if path.startswith(themes_dir + os.sep):
        rec = record(path, themes_dir)
        return rec.get("text", "") if rec else ""
    return None


def is_nonempty(path, themes_dir):
    rec = record(path, themes_dir)
    return rec["size"] > 0 if rec else os.stat(path).st_size > 0


def walk(root, themes_dir):
    out = [(f"{theme}/{rel}", os.path.join(themes_dir, theme, rel))
           for theme, data in GOLDEN["themes"].items() for rel in data["files"]]
    out.sort(key=lambda rf: rf[0].encode("utf-8", "surrogateescape"))
    return out


def files(theme_dir, themes_dir):
    theme, _rel = split(theme_dir, themes_dir)
    return ([(rel, os.path.join(theme_dir, rel)) for rel in theme["files"]]
            if theme else [])


def backgrounds(theme_dir, themes_dir):
    theme, _rel = split(theme_dir, themes_dir)
    return c_sorted(theme["backgrounds"]) if theme else []


def digest(full, themes_dir, md5_file):
    rec = record(full, themes_dir)
    return rec["md5"] if rec else md5_file(full)


def lua_compile(path, lua_path, themes_dir, lua_text):
    """Compile a captured neovim.lua through luac -p from a scratch file."""
    if not path.startswith(themes_dir + os.sep):
        return subprocess.run([lua_path, "-p", path],
                              stdout=subprocess.DEVNULL,
                              stderr=subprocess.DEVNULL).returncode
    fd, tmp = tempfile.mkstemp(suffix=".lua",
                               dir=os.environ.get("TMPDIR", "/tmp"))
    os.close(fd)
    try:
        with open(tmp, "w", encoding="utf-8",
                  errors="surrogateescape") as fh:
            fh.write(lua_text)
        return subprocess.run([lua_path, "-p", tmp],
                              stdout=subprocess.DEVNULL,
                              stderr=subprocess.DEVNULL).returncode
    finally:
        os.unlink(tmp)
