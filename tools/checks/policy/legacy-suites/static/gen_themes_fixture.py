#!/usr/bin/env python3
"""Capture the shipped themes/ tree into the static suite's golden JSON fixture.

The static themes suite asserts its invariants against this captured snapshot
instead of reading live themes/, so theme extraction can proceed later without
changing the policy check. Re-run after an intentional change to themes/ and
update the pinned fixture digest in static/themes.py in the same change.

Only files whose contents the suite parses (theme.info, colors.list,
neovim.lua) store text; every other regular file stores its relative path,
byte size and MD5 so the digest, count, extension and non-empty checks stay
exact without vendoring 519 MB of wallpapers.
"""
from __future__ import annotations

import hashlib
import json
import os
from pathlib import Path

ROOT = Path(__file__).resolve().parents[5]
THEMES = ROOT / "themes"
OUT = Path(__file__).resolve().parent / "fixtures" / "themes-golden.json"
TEXT_FILES = {"theme.info", "colors.list", "neovim.lua"}


def c_sorted(items):
    return sorted(items, key=lambda s: s.encode("utf-8", "surrogateescape"))


def walk_files(root: Path):
    out = []
    for dirpath, _dirs, names in os.walk(root, followlinks=False):
        for name in names:
            full = Path(dirpath) / name
            if full.is_symlink() or not full.is_file():
                continue
            rel = full.relative_to(root).as_posix()
            out.append((rel, full))
    return sorted(out, key=lambda rf: rf[0].encode("utf-8", "surrogateescape"))


def capture() -> dict:
    themes = {}
    for entry in c_sorted([e.name for e in THEMES.iterdir()
                           if not e.name.startswith(".")
                           and e.is_dir() and not e.is_symlink()]):
        theme_dir = THEMES / entry
        files = {}
        backgrounds = []
        for rel, full in walk_files(theme_dir):
            parts = rel.split("/")
            if ".git" in parts or ".github" in parts:
                continue
            data = full.read_bytes()
            record = {"md5": hashlib.md5(data).hexdigest(), "size": len(data)}
            if parts[-1] in TEXT_FILES:
                record["text"] = data.decode("utf-8", errors="surrogateescape")
            files[rel] = record
            if len(parts) == 2 and parts[0] == "backgrounds":
                backgrounds.append(parts[1])
        themes[entry] = {
            "backgrounds": c_sorted(backgrounds),
            "files": files,
            "uninstalled": (theme_dir / ".uninstalled").exists(),
        }
    return {
        "schema": 1,
        "source": "themes/",
        "text_files": sorted(TEXT_FILES),
        "note": ("Golden facts captured from the shipped themes/ tree by "
                 "gen_themes_fixture.py. Text is stored only for files the "
                 "static suite parses; wallpapers and other assets are "
                 "recorded by path, byte size and MD5."),
        "themes": themes,
    }


def main() -> int:
    import sys
    text = json.dumps(capture(), indent=2, ensure_ascii=False,
                      sort_keys=True) + "\n"
    if "--check" in sys.argv[1:]:
        try:
            current = OUT.read_text(encoding="utf-8")
        except OSError as exc:
            print(f"themes fixture unavailable: {exc}")
            return 1
        if current != text:
            print("themes fixture differs from live themes/; run "
                  "gen_themes_fixture.py and update FIXTURE_MD5 in themes.py")
            return 1
        return 0
    OUT.parent.mkdir(parents=True, exist_ok=True)
    OUT.write_text(text, encoding="utf-8")
    print(f"wrote {OUT.relative_to(ROOT)} ({len(text)} bytes, "
          f"md5={hashlib.md5(text.encode('utf-8')).hexdigest()})")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
