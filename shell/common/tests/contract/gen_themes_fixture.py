#!/usr/bin/env python3
"""Capture a vibranium-themes checkout into the static suite's golden JSON fixture.

The static themes suite asserts its invariants against this captured snapshot
instead of reading a live themes tree. Pass `--themes-dir <checkout>` or set
`VB_THEMES_DIR` to regenerate from the external `shvedes/vibranium-themes`
repository (default: `themes/` next to the main repo root, if present).
Update the pinned fixture digest in static/themes.py in the same change.

Only files whose contents the suite parses (theme.info, colors.list,
neovim.lua) store text; every other regular file stores its relative path,
byte size and MD5 so the digest, count, extension and non-empty checks stay
exact without vendoring 519 MB of wallpapers.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[5]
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


def capture(themes: Path) -> dict:
    themes_out = {}
    for entry in c_sorted([e.name for e in themes.iterdir()
                           if not e.name.startswith(".")
                           and (e / "theme.info").is_file()]):
        theme_dir = themes / entry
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
        themes_out[entry] = {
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
        "themes": themes_out,
    }


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--themes-dir", default=None,
                    help="vibranium-themes checkout (default: VB_THEMES_DIR or themes/)")
    ap.add_argument("--check", action="store_true",
                    help="fail if the golden fixture differs from the themes source")
    args = ap.parse_args(argv)
    source = args.themes_dir or os.environ.get("VB_THEMES_DIR") or str(ROOT / "themes")
    source = Path(source).resolve()
    if not source.is_dir():
        print(f"themes source not found: {source}; pass --themes-dir or set "
              "VB_THEMES_DIR to a vibranium-themes checkout", file=sys.stderr)
        return 2
    text = json.dumps(capture(source), indent=2, ensure_ascii=False,
                      sort_keys=True) + "\n"
    if args.check:
        try:
            current = OUT.read_text(encoding="utf-8")
        except OSError as exc:
            print(f"themes fixture unavailable: {exc}")
            return 1
        if current != text:
            print("themes fixture differs from the themes source; run "
                  "gen_themes_fixture.py and update FIXTURE_MD5 in themes-test.py")
            return 1
        return 0
    OUT.parent.mkdir(parents=True, exist_ok=True)
    OUT.write_text(text, encoding="utf-8")
    print(f"wrote {OUT.relative_to(ROOT)} ({len(text)} bytes, "
          f"md5={hashlib.md5(text.encode('utf-8')).hexdigest()})")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
