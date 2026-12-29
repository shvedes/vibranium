#!/usr/bin/env python3
"""Suite: assets - the shipped SVGs are reachable, referenced and consistent.

shell/common/theme/Icons.qml is the only icon backend: a boot scan reads
every svg under shell/assets/icons, keys it on the basename, and
Icons.url(name) hands callers a recolored data: URL. Three contracts are
asserted: every referenced name has a shipped file, every shipped file
is referenced, and every shipped svg is loadable (non-empty, svg root,
closing tag, resolving symlinks).
"""
from __future__ import annotations

import argparse
import os
import re
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[4] / "tests" / "shell" / "lib"))
from harness_py import Harness  # noqa: E402
from source_analysis import Snapshot  # noqa: E402

RECORDED_SVG_COUNT = 248
RECORDED_SUBDIRS = "battery file hypr player weather"
RECORDED_SYMLINKS = 4
RECORDED_BATTERY = "battery-0\nbattery-1\nbattery-2\nbattery-3\nbattery-charging"
RECORDED_ORPHANS = ""
RECORDED_WEATHER_NAMES = """weather-clear-day
weather-clear-night
weather-drizzle
weather-fog-day
weather-fog-night
weather-overcast
weather-partly-cloudy-day
weather-partly-cloudy-night
weather-rain
weather-showers-day
weather-showers-night
weather-sleet
weather-snow
weather-snow-showers-day
weather-snow-showers-night
weather-thunderstorm"""


def awk_range(lines, start_re, end_re):
    """Lines in awk range-pattern cycles: on at start, off after end."""
    out = []
    active = False
    for ln in lines:
        if not active and re.search(start_re, ln):
            active = True
        if active:
            out.append(ln)
        if active and re.search(end_re, ln):
            active = False
    return out


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--shell-dir", default=None,
                    help="shell tree to analyze (default: the repo shell/)")
    args = ap.parse_args()

    if args.shell_dir:
        shell_dir = os.path.abspath(args.shell_dir)
    else:
        shell_dir = str(Path(__file__).resolve().parents[4] / "shell")
    icons_dir = os.path.join(shell_dir, "assets/icons")
    icons_qml = os.path.join(shell_dir, "common/theme/Icons.qml")
    weather_model = os.path.join(shell_dir, "services/weather/Model.js")

    t = Harness("assets", "shipped icons: resolvable, referenced, loadable, documented")
    snap = Snapshot.build(shell_dir)

    t.section("the resolution rule, taken from Icons.qml")
    t.file("the icon resolver exists", icons_qml)
    t.true("the icon directory exists", os.path.isdir(icons_dir))
    icons_src = snap.read_text(icons_qml)
    for label, needle in [
            ("it scans recursively for svg", "find "),
            ("with a name filter", "-name '*.svg'"),
            ("and keys each entry on the basename", 'b=${f##*/}'),
            ("and strips the .svg extension from that key", '${b%.svg}'),
            ("url() returns empty for an unknown name", 'if (raw === undefined) return ""'),
            ("the scan publishes the indexed set reactively",
             "root._raw = Object.assign({}, root._raw)")]:
        t.contains(label, needle, icons_src)

    svg_files = []
    for root, dirs, names in os.walk(icons_dir):
        dirs.sort()
        for name in sorted(names):
            if name.endswith(".svg"):
                svg_files.append(os.path.join(root, name))
    svg_files.sort()
    keys = sorted({os.path.basename(f)[:-len(".svg")] for f in svg_files})
    t.not_empty("the scan finds svg files", keys)
    t.count("no two svgs share a basename", str(len(svg_files)), str(len(keys)))
    t.empty("no key carries a directory prefix", [k for k in keys if "/" in k])
    t.true("a nested asset resolves by basename alone", "weather-clear-day" in keys)
    t.false("and not by its path", "weather/weather-clear-day" in keys)

    t.section("every referenced name resolves to a shipped file")
    url_re = re.compile(r'(?<![A-Za-z0-9_.])Icons\.url\([ \t]*"([A-Za-z0-9._-]+)"')
    url_names = sorted({m.group(1)
                        for _f, txt in snap.texts_for_suffixes((".qml", ".js"))
                        for m in url_re.finditer(txt)})
    t.not_empty("the tree calls Icons.url() with literal names", url_names)

    name_re = re.compile(r'(^|[^A-Za-z0-9_])name:[ \t]*"([A-Za-z0-9][A-Za-z0-9._-]*)"')
    icon_re = re.compile(r"(^|[^A-Za-z0-9_])(Icon|IconButton|IconImage)[ \t]*\{")
    sites = set()
    for full in snap.qml_files:
        depth = 0
        is_icon = {}
        for raw in snap.texts[full].splitlines():
            s = re.sub(r"//.*", "", raw)
            n_open, n_close = s.count("{"), s.count("}")
            for _ in range(n_open):
                depth += 1
                is_icon[depth] = 1 if icon_re.search(s) else 0
            if depth > 0 and is_icon.get(depth):
                for m in name_re.finditer(s):
                    sites.add((full, m.group(2)))
            for _ in range(n_close):
                if depth > 0:
                    depth -= 1
    sites_sorted = sorted(sites)
    icon_names = sorted({n for _f, n in sites_sorted})
    t.not_empty("the tree names icons on Icon blocks", icon_names)

    missing_url = sorted(set(url_names) - set(keys))
    t.empty("every Icons.url() literal is a shipped asset",
            "".join(n + " " for n in missing_url))
    missing_icon_parts = []
    for miss in sorted(set(icon_names) - set(keys)):
        files = [f for f, n in sites_sorted if n == miss][:2]
        missing_icon_parts.append(f"{miss} <- {' '.join(files)} ; ")
    t.empty("every name on an Icon block is a shipped asset",
            "".join(missing_icon_parts))

    t.section("no orphan assets")
    lit_re = re.compile(r'"([A-Za-z0-9][A-Za-z0-9._-]*)"')
    literals = {m.group(1)
                for _f, txt in snap.texts_for_suffixes((".qml", ".js", ".json", ".jsonc"))
                for m in lit_re.finditer(txt)}
    # Standalone apps scan this same shipped corpus at runtime (their
    # Icons shims read shell/assets/icons), so their literals count as
    # references too, as do the shared qml/ modules'.
    repo_root = os.path.dirname(os.path.abspath(shell_dir))
    for extra_root in (os.path.join(repo_root, "qml"), os.path.join(repo_root, "src")):
        for root, dirs, names in os.walk(extra_root):
            dirs[:] = [d for d in dirs if d != "build" and not d.startswith(".")]
            for name in names:
                if not name.endswith((".qml", ".js", ".json", ".jsonc")):
                    continue
                try:
                    with open(os.path.join(root, name), encoding="utf-8", errors="replace") as fh:
                        literals.update(m.group(1) for m in lit_re.finditer(fh.read()))
                except OSError:
                    continue
    orphans = sorted(set(keys) - literals)
    t.note(f"{len(orphans)} shipped svgs are referenced by no .qml/.js literal. "
           f"Paths: {' '.join(orphans)}")
    t.eq("no shipped svg is an orphan", RECORDED_ORPHANS, " ".join(orphans))

    t.file("the welcome's Open folder glyph is shipped",
           os.path.join(icons_dir, "file/file-folder.svg"))

    t.section("every svg is loadable")
    zero_byte = [os.path.relpath(f, icons_dir) for f in svg_files
                 if not os.path.islink(f) and os.path.getsize(f) == 0]
    t.empty("no svg is zero bytes", " ".join(zero_byte))
    t.true("at least the recorded icon set is shipped",
           len(svg_files) >= RECORDED_SVG_COUNT)
    no_root, no_close, bad_tail = [], [], []
    for f in svg_files:
        txt = snap.read_text(f)
        lines = txt.splitlines()
        first = lines[0] if lines else ""
        if not first.startswith("<svg"):
            no_root.append(os.path.relpath(f, icons_dir))
        if "</svg>" not in txt:
            no_close.append(os.path.relpath(f, icons_dir))
        nonblank = [ln for ln in lines if ln.strip(" \t\r")]
        last = nonblank[-1] if nonblank else ""
        if "</svg>" not in last:
            bad_tail.append(os.path.relpath(f, icons_dir))
    t.empty("every svg opens with an <svg> root element", " ".join(no_root))
    t.empty("every svg closes its root element", " ".join(no_close))
    t.empty("the closing tag is the last thing in the file", " ".join(bad_tail))

    links = []
    broken = []
    for root, _dirs, names in os.walk(icons_dir):
        for name in names:
            full = os.path.join(root, name)
            if os.path.islink(full):
                links.append(full)
                if not os.path.exists(full):
                    broken.append(os.path.relpath(full, icons_dir))
    links.sort()
    t.count("the symlink count is the recorded one",
            str(RECORDED_SYMLINKS), str(len(links)))
    t.empty("every symlinked icon resolves to a real file", " ".join(broken))
    t.not_empty("the symlinks resolve", links)

    t.section("the directory layout")
    all_dirs = []
    for root, dirs, _names in os.walk(icons_dir):
        dirs.sort()
        for d in dirs:
            if os.path.join(root, d) != icons_dir:
                all_dirs.append(d)
    subdirs = sorted(all_dirs)
    t.eq("the icon directory has exactly the documented subdirectories",
         RECORDED_SUBDIRS, " ".join(subdirs))
    t.count("the subdirectory count", "5", str(len(all_dirs)))
    for sub, label in [("battery", "battery/ holds the battery set"),
                       ("file", "file/ holds the file-type set"),
                       ("hypr", "hypr/ holds the hyprland set"),
                       ("player", "player/ holds the transport set"),
                       ("weather", "weather/ holds the weather set")]:
        names = [n for r, _d, ns in os.walk(os.path.join(icons_dir, sub))
                 for n in ns if n.endswith(".svg")]
        t.not_empty(label, names)

    t.section("the weather set is a contract between Model.js, disk and the README")
    t.file("the weather model exists", weather_model)
    model_lines = snap.read_text(weather_model).splitlines()
    weather_range = awk_range(model_lines, r"^function iconForWmoCode",
                              r"^// REQUIRED ICON SET")
    weather_returnable = sorted({m.group(0) for ln in weather_range
                                  for m in re.finditer(r"weather-[a-z-]+", ln)})
    t.eq("the functions return exactly the recorded names",
         RECORDED_WEATHER_NAMES, "\n".join(weather_returnable))
    t.count("which is sixteen names", "16", str(len(weather_returnable)))
    weather_on_disk = sorted({os.path.basename(f)[:-4] for f in svg_files
                              if os.path.dirname(f) == os.path.join(icons_dir, "weather")
                              and os.path.basename(f).startswith("weather-")})
    t.empty("every name the mappers return has an svg on disk",
            " ".join(sorted(set(weather_returnable) - set(keys))))
    t.eq("and the only weather-*.svg no mapper returns is the humidity glyph",
         "weather-droplet", " ".join(sorted(set(weather_on_disk) - set(weather_returnable))))
    weather_qml = snap.read_text(os.path.join(shell_dir, "services/weather/Weather.qml"))
    t.contains("weather-droplet is the humidity row, not a condition",
               'icon: "weather-droplet"', weather_qml)
    comment_lines = awk_range(model_lines, r"^// REQUIRED ICON SET", r"^// \(15 files")
    comment_line_no = next((i + 1 for i, ln in enumerate(model_lines)
                            if "REQUIRED ICON SET" in ln), 0)
    comment_names = {m.group(0) for ln in comment_lines
                     for m in re.finditer(r"weather-[a-z-]+", ln)}
    omitted = sorted(set(weather_returnable) - comment_names)
    t.note(f'services/weather/Model.js:{comment_line_no} still says "(15 files" '
           f"for a set of 16 - the comment omits "
           + "".join(n + " " for n in omitted))
    t.true("the omitted name is a real asset, so nothing renders empty",
           os.path.isfile(os.path.join(icons_dir, "weather/weather-rain.svg")))

    t.section("the battery set is complete and contiguous")
    battery_keys = sorted(k for k in keys if k.startswith("battery"))
    t.eq("the battery set is exactly 0..3 plus charging",
         RECORDED_BATTERY, "\n".join(battery_keys))
    t.count("which is five glyphs", "5", str(len(battery_keys)))
    missing_batt = [f"battery-{n}" for n in range(4) if f"battery-{n}" not in keys]
    t.empty("battery-0 through battery-3 are all present",
            "".join(n + " " for n in missing_batt))
    t.true("and battery-charging is present", "battery-charging" in keys)
    levels = "".join(re.match(r"^battery-([0-9])$", k).group(1) + " "
                     for k in battery_keys if re.match(r"^battery-([0-9])$", k))
    t.eq("the levels are 0 1 2 3 with no gap", "0 1 2 3 ", levels)

    return t.summary()


if __name__ == "__main__":
    sys.exit(main())
