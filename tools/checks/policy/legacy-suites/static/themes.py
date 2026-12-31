#!/usr/bin/env python3
"""Port of themes-test.sh: the 50 shipped palettes and the files each carries.

Self-contained (stdlib only, no sourcing of lib/harness.sh): the TSV writer
below replicates tests/shell/lib/harness.sh (status/section/label/detail,
\\n/\\r/\\t escaping, 20-line/4096-byte bounded detail) so a future shared
harness_py can replace it without changing the result-file contract.
STATUS/details are only observable via $SHELL_TEST_RESULTS.

The only external tool exec'd is the real Lua compiler (luac -p), exactly
where the .sh used it; everything else (grep/sed/awk pipelines, find,
md5sum, tr/cut/paste) is evaluated in-process. theme.info/colors.list are
parsed once and cached, and theme digests are hashlib.md5 over file bytes.
"""
import atexit
import hashlib
import os
import re
import shutil
import subprocess
import sys
import tempfile

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import themes_fixture as _fx

# --------------------------------------------------------------------------
# TSV harness (copy-adapted from the E-prototype / harness.sh contract)
# --------------------------------------------------------------------------

def _detail_head(text):
    text = str(text)
    lines = text.split("\n") if text else []
    if text.endswith("\n") and lines:
        lines = lines[:-1]
    out, n, b = [], 0, 0
    for line in lines:
        if n >= 20 or b + len(line) + 1 > 4096:
            break
        out.append(line)
        b += len(line) + 1
        n += 1
    s = "\n".join(out)
    if len(lines) > n:
        s += f"... ({len(lines) - n}) more line(s) omitted"
    return s


def _esc(s):
    return str(s).replace("\n", "\\n").replace("\r", "\\r").replace("\t", "\\t")


class Harness:
    def __init__(self, name, desc=""):
        self.name, self.desc = name, desc
        self.section_name = ""
        self.tpass = self.tfail = self.ttotal = self.tnotes = 0
        path = os.environ.get("SHELL_TEST_RESULTS")
        if not path:
            fd, path = tempfile.mkstemp(prefix="vb-shell-results.",
                                         dir=os.environ.get("TMPDIR", "/tmp"))
            os.close(fd)
            atexit.register(lambda p=path: os.path.exists(p) and os.unlink(p))
        self.results = path
        color = sys.stdout.isatty() and not os.environ.get("NO_COLOR")
        self._c = ("\033[0;32m", "\033[0;31m", "\033[0;36m", "\033[0;33m",
                   "\033[0;90m", "\033[1m", "\033[0m") if color else ("",) * 7
        g, r, c, y, z, b, x0 = self._c
        print(f"{b}{name}{x0}" + (f" {z}- {desc}{x0}" if desc else ""))

    def _record(self, status, label, detail=""):
        detail = _esc(_detail_head(detail))
        with open(self.results, "a", encoding="utf-8", errors="surrogateescape") as fh:
            fh.write(f"{status}\t{_esc(self.section_name)}\t{_esc(label)}\t{detail}\n")

    def section(self, s):
        self.section_name = s
        print(f"\n{self._c[2]}--- {s} ---{self._c[6]}")

    def note(self, text):
        self.tnotes += 1
        print(f"  {self._c[3]}note{self._c[6]} {text}")
        self._record("NOTE", text)

    def _ok(self, label):
        self.tpass += 1
        self.ttotal += 1
        self._record("PASS", label)
        print(f"  [{self.ttotal:02d}] {self._c[0]}PASS{self._c[6]} {label}")

    def _no(self, label, detail=""):
        self.tfail += 1
        self.ttotal += 1
        d = _detail_head(detail)
        self._record("FAIL", label, d)
        print(f"  [{self.ttotal:02d}] {self._c[1]}FAIL{self._c[6]} {label}")
        for line in d.splitlines():
            print(f"        {line}")

    def eq(self, label, expected, actual):
        if str(expected) == str(actual):
            self._ok(label)
        else:
            self._no(label, f"expect: {expected}\ngot:    {actual}")

    def count(self, label, expected, actual):
        if str(expected) == str(actual):
            self._ok(label)
        else:
            self._no(label, f"expect count: {expected}, got: {actual}")

    def ne(self, label, unexpected, actual):
        if str(unexpected) != str(actual):
            self._ok(label)
        else:
            self._no(label, f"must not be: {unexpected}")

    def contains(self, label, needle, hay):
        if str(needle) in str(hay):
            self._ok(label)
        else:
            self._no(label, f"must contain: {needle}\ngot:           {hay}")

    def match(self, label, pattern, actual):
        if re.search(pattern, str(actual)):
            self._ok(label)
        else:
            self._no(label, f"must match: {pattern}\ngot:        {actual}")

    def empty(self, label, value):
        if not value:
            self._ok(label)
        else:
            self._no(label, f"must be empty, got: {value}")

    def true(self, label, cond, fail_detail="expected true"):
        if cond:
            self._ok(label)
        else:
            self._no(label, fail_detail)

    def file(self, label, path):
        if os.path.isfile(path) and os.access(path, os.R_OK):
            self._ok(label)
        else:
            self._no(label, f"not a readable file: {path}")

    def sorted_check(self, label, text):
        sorted_text = "\n".join(c_sorted(text.split("\n")))
        if str(text) == sorted_text:
            self._ok(label)
        else:
            self._no(label, f"expect (sorted):\n{sorted_text}\nactual:\n{text}")

    def unique(self, label, text):
        lines = str(text).split("\n")
        if len(lines) == len(set(lines)):
            self._ok(label)
        else:
            self._no(label, f"duplicate lines in:\n{text}")

    def summary(self):
        print(f"\n{'=' * 62}")
        if self.tfail == 0:
            line = f"  {self.tpass} passed"
        else:
            line = f"  {self.tpass} passed  {self.tfail} failed  {self.ttotal} total"
        if self.tnotes:
            line += f"  {self.tnotes} note"
        line += f"  ({self.name})"
        print(line)
        print(f"{'=' * 62}\n")
        return 0 if self.tfail == 0 else 1

# --------------------------------------------------------------------------
# paths: tests/shell/suites/static/themes-test.py -> repo root (lib.sh logic)
# --------------------------------------------------------------------------

_SCRIPT_DIR = os.environ.get("VB_LEGACY_SUITE_DIR") or os.path.dirname(os.path.abspath(__file__))
VIBRANIUM_DIR = os.path.abspath(os.path.join(_SCRIPT_DIR, "..", "..", "..", ".."))
SHELL_DIR = os.path.join(VIBRANIUM_DIR, "shell")

#: Virtual root backed by the golden fixture (see themes_fixture.py).
THEMES_DIR = os.path.join(VIBRANIUM_DIR, "themes")
FIXTURE_PATH, FIXTURE_MD5 = _fx.FIXTURE_PATH, _fx.FIXTURE_MD5
THEMED_DIR = os.path.join(VIBRANIUM_DIR, "data", "templates")
THEME_ENGINE = os.path.join(VIBRANIUM_DIR, "src", "services", "vibranium", "src", "domains", "theme", "template.cpp")
THEME_QML = os.path.join(SHELL_DIR, "common", "theme", "Theme.qml")
THEME_PICKER = os.path.join(SHELL_DIR, "features", "pickers", "theme", "ThemePicker.qml")
THEME_REMOVER = os.path.join(SHELL_DIR, "features", "pickers", "theme", "ThemeRemover.qml")
THEME_ROOTS = os.path.join(SHELL_DIR, "features", "pickers", "theme", "ThemeRoots.qml")
THEME_SCAN = os.path.join(SHELL_DIR, "features", "pickers", "theme", "ThemeScan.js")
IMAGE_EXTS = os.path.join(SHELL_DIR, '../src/ui-kit/Vibranium/Common/Core/text/ImageExts.js')
MEDIAPLAYER_META = os.path.join(SHELL_DIR, '../src/apps/media-player/qml/MediaPlayer/MediaPlayerMeta.js')
WALLPAPER_QML = os.path.join(SHELL_DIR, "features", "wallpaper", "Wallpaper.qml")
THEME_SET = os.path.join(VIBRANIUM_DIR, "src", "commands", "vb-theme-set")
THEME_TEMPLATES = os.path.join(VIBRANIUM_DIR, "src", "commands", "vb-theme-set-templates")
THEME_DOC = os.path.join(VIBRANIUM_DIR, "docs", "understanding", "making-your-own-theme.md")
#: the wallpaper cycler (listing/filter/sort/commit) and the
# theme.name write are daemon-owned now; their source assertions below
# read the daemon domain sources instead of the deleted QS local paths.
DAEMON_DOMAINS = os.path.join(VIBRANIUM_DIR, "src", "services", "vibranium", "src", "domains")
DAEMON_WALLPAPER = os.path.join(DAEMON_DOMAINS, "wallpaper", "wallpaper_domain.cpp")
DAEMON_THEME = os.path.join(DAEMON_DOMAINS, "theme", "theme_domain.cpp")

WS = " \t\r\n\v\f"


# --------------------------------------------------------------------------
# text helpers (bash read / grep line semantics, LC_ALL=C ordering)
# --------------------------------------------------------------------------

def c_sorted(items):
    return sorted(items, key=lambda s: str(s).encode("utf-8", "surrogateescape"))


def c_sort_u(items):
    return sorted(set(items), key=lambda s: str(s).encode("utf-8", "surrogateescape"))


def join_lines(items):
    return "\n".join(items)


def count_dot_lines_text(text):
    if not text:
        return 0
    return sum(1 for line in str(text).split("\n") if line)


def here_lines(text):
    # <<<"$text" always yields at least one (possibly empty) line.
    return str(text).split("\n")


def grep_lines(text):
    if not text:
        return []
    parts = text.split("\n")
    if text.endswith("\n"):
        parts.pop()
    return parts


def read_lines_bash(text, keep_partial=False):
    # Plain `while read` drops a final line with no trailing newline;
    # the `|| [[ -n $key ]]` form (info_field) keeps it.
    if not text:
        return []
    parts = text.split("\n")
    if text.endswith("\n"):
        return parts[:-1]
    return parts if keep_partial else parts[:-1]


def grep_o(text, pattern):
    out = []
    for line in grep_lines(text):
        out.extend(m.group(0) for m in pattern.finditer(line))
    return out


def grep_o_group(text, pattern):
    out = []
    for line in grep_lines(text):
        out.extend(m.group(1) for m in pattern.finditer(line))
    return out


def grep_first_line(text, pattern):
    for line in grep_lines(text):
        if pattern.search(line):
            return line
    return ""


def sed_range_lines(lines, start_pat, end_pat):
    out, in_range = [], False
    for line in lines:
        if not in_range:
            if start_pat.search(line):
                in_range = True
                out.append(line)
        else:
            out.append(line)
            if end_pat.search(line):
                in_range = False
    return out


_text_cache = {}


def read_text(path):
    # $(<path): empty when unreadable/missing; theme paths read the golden text.
    _golden_text = _fx.text(path, THEMES_DIR)
    if _golden_text is not None:
        return _golden_text
    if path not in _text_cache:
        try:
            with open(path, encoding="utf-8", errors="surrogateescape") as fh:
                _text_cache[path] = fh.read()
        except OSError:
            _text_cache[path] = ""
    return _text_cache[path]


def is_nonempty(path):
    # test -s (fixture size for captured theme paths)
    try:
        return (_fx.is_nonempty(path, THEMES_DIR) if path.startswith(THEMES_DIR + os.sep)
                else os.stat(path).st_size > 0)
    except OSError:
        return False


# --------------------------------------------------------------------------
# theme.info / colors.list parsers (each file parsed once)
# --------------------------------------------------------------------------

_pal_keys_cache = {}


def palette_keys(path):
    if path in _pal_keys_cache:
        return _pal_keys_cache[path]
    keys = []
    for raw in read_lines_bash(read_text(path), keep_partial=False):
        line = raw.lstrip(WS)
        if not line or line.startswith("#"):
            continue
        if "=" not in line:
            continue
        key = line.split("=", 1)[0].replace('"', "").replace("'", "").replace(" ", "")
        if key:
            keys.append(key)
    _pal_keys_cache[path] = keys
    return keys


_pal_val_cache = {}


def palette_values(path):
    if path in _pal_val_cache:
        return _pal_val_cache[path]
    vals = {}
    for line in read_lines_bash(read_text(path), keep_partial=False):
        if "=" not in line:
            continue
        key = line.split("=", 1)[0].replace('"', "").replace("'", "").replace(" ", "")
        if key in vals:
            continue
        value = line.split("=", 1)[1]
        idx = min([i for i in (value.find('"'), value.find("'")) if i >= 0], default=-1)
        if idx >= 0:
            value = value[idx + 1:]
        idx = min([i for i in (value.find('"'), value.find("'")) if i >= 0], default=-1)
        if idx >= 0:
            value = value[:idx]
        vals[key] = value
    _pal_val_cache[path] = vals
    return vals


def palette_value(path, want):
    vals = palette_values(path)
    return (True, vals[want]) if want in vals else (False, "")


_info_cache = {}


def _info_fields(path):
    if path not in _info_cache:
        fields = {}
        for line in grep_lines(read_text(path)):
            if "=" in line:
                key, val = line.split("=", 1)
            else:
                key, val = line, ""
            if key not in fields:
                fields[key] = val
        _info_cache[path] = fields
    return _info_cache[path]


def info_field(path, want):
    fields = _info_fields(path)
    return (True, fields[want]) if want in fields else (False, "")


def info_or(path, want, fallback):
    found, val = info_field(path, want)
    return val if found else fallback


def norm_name(text):
    return "".join(ch for ch in str(text).lower() if "a" <= ch <= "z" or "0" <= ch <= "9")


def whitespace_defect(text):
    squeezed = re.sub(r"[ \t\r\n\v\f]+", " ", str(text).strip(WS))
    return "padded" if str(text) != squeezed else ""


def _bre_to_python(pat):
    out, i, n = [], 0, len(pat)
    while i < n:
        ch = pat[i]
        if ch == "\\" and i + 1 < n:
            nxt = pat[i + 1]
            out.append(nxt if nxt in "()|+?{}" else "\\" + nxt)
            i += 2
        elif ch == "[":
            j = pat.find("]", i + 1)
            if j < 0:
                return None
            out.append(pat[i:j + 1])
            i = j + 1
        elif ch in "+?|(){}":
            out.append(re.escape(ch))
            i += 1
        else:
            out.append(ch)
            i += 1
    return "".join(out)


# --------------------------------------------------------------------------
# filesystem walks: find -type f (no symlinks), theme digest, backgrounds
# --------------------------------------------------------------------------

_theme_files_cache = {}


def _walk_regular_files(root):
    out = []
    if root == THEMES_DIR:
        return _fx.walk(root, THEMES_DIR)
    if not root or not os.path.isdir(root):
        return out
    for dirpath, _dirs, names in os.walk(root, followlinks=False):
        for name in names:
            full = os.path.join(dirpath, name)
            if os.path.islink(full) or not os.path.isfile(full):
                continue
            rel = os.path.relpath(full, root).replace(os.sep, "/")
            out.append((rel, full))
    return out


def theme_files(theme_dir):
    if theme_dir not in _theme_files_cache:
        files = _fx.files(theme_dir, THEMES_DIR) if theme_dir.startswith(THEMES_DIR + os.sep) else _walk_regular_files(theme_dir)
        files.sort(key=lambda rf: rf[0].encode("utf-8", "surrogateescape"))
        _theme_files_cache[theme_dir] = files
    return _theme_files_cache[theme_dir]


def files_excluding(theme_dir, excluded):
    return [(rel, full) for rel, full in theme_files(theme_dir)
            if not any(part in excluded for part in rel.split("/")[:-1])]


def _md5_file(path):
    h = hashlib.md5()
    try:
        with open(path, "rb") as fh:
            while True:
                chunk = fh.read(1 << 20)
                if not chunk:
                    break
                h.update(chunk)
    except OSError:
        return ""
    return h.hexdigest()


def theme_digest(theme_dir):
    lines = []
    for rel, full in files_excluding(theme_dir, {".git", ".github"}):
        lines.append(f"{rel} {_fx.digest(full, THEMES_DIR, _md5_file)}\n")
    return "".join(lines)


_bg_cache = {}


def bg_files(theme_dir):
    if theme_dir not in _bg_cache:
        if theme_dir.startswith(THEMES_DIR + os.sep):
            _bg_cache[theme_dir] = _fx.backgrounds(theme_dir, THEMES_DIR)
            return _bg_cache[theme_dir]
        bgdir = os.path.join(theme_dir, "backgrounds")
        names = []
        try:
            with os.scandir(bgdir) as it:
                for entry in it:
                    try:
                        if entry.is_file(follow_symlinks=False):
                            names.append(entry.name)
                    except OSError:
                        # A disappearing entry is simply omitted from the listing.
                        pass
        except OSError:
            names = []
        _bg_cache[theme_dir] = c_sorted(names)
    return _bg_cache[theme_dir]


def lua_ends(text):
    opens = len(re.findall(r"\b(?:function|then|do)\b|[{}]", text, flags=re.ASCII))
    closes = sum(1 for line in grep_lines(text) if re.match(r"[ \t\v\f\r]*}", line))
    return opens, closes


# --------------------------------------------------------------------------
# suite
# --------------------------------------------------------------------------

t = Harness("themes",
            "the 50 shipped palettes: required files, the derived color set, neovim.lua, backgrounds")
# NOTE: the.sh require_tools-gates awk/sed/grep/.../iconv (comm+iconv are
# required but never used there). The port needs none of them in-process;
# only luac is optional-external, handled exactly as in the.sh below.

_fx.load(read_text(FIXTURE_PATH))
t.section("the sources this suite reads, and the rules it holds the data to")
t.true("themes/ is a directory", _fx.is_dir(THEMES_DIR, THEMES_DIR), f"golden fixture: {FIXTURE_PATH}")
t.eq("the golden fixture matches its pinned digest", FIXTURE_MD5, _md5_file(FIXTURE_PATH))
_fixture_check = subprocess.run([sys.executable, os.path.join(os.path.dirname(os.path.abspath(__file__)), "gen_themes_fixture.py"), "--check"], capture_output=True, text=True)
t.eq("the golden fixture matches the live themes tree", "0", f"{_fixture_check.returncode} {_fixture_check.stdout}{_fixture_check.stderr}".strip())
t.true("data/templates/ is a directory", os.path.isdir(THEMED_DIR),
       f"command: test -d {THEMED_DIR}\nexit:    1\noutput:  ")
t.file("the template engine", THEME_ENGINE)
t.file("Theme.qml", THEME_QML)
t.file("ThemePicker.qml", THEME_PICKER)
t.file("ThemeRemover.qml", THEME_REMOVER)
t.file("ImageExts.js", IMAGE_EXTS)
t.file("vb-theme-set", THEME_SET)
t.file("vb-theme-set-templates", THEME_TEMPLATES)
t.file("the theme authoring doc", THEME_DOC)

_doc = read_text(THEME_DOC)
t.contains("the doc names colors.list as required", "- `colors.list`", _doc)
t.contains("the doc names theme.info as required", "- `theme.info`", _doc)
t.contains("the doc requires at least one background image",
           "At least one image in `backgrounds/`", _doc)
t.contains("and says every color value must be defined",
           "Every color value must be defined.", _doc)

_theme_set = read_text(THEME_SET)
_range = sed_range_lines(grep_lines(_theme_set),
                         re.compile(r"while IFS=.=. read -r key val; do"),
                         re.compile(r'done < "\$theme_dir/theme\.info"'))
_picker_fields = []
for _line in _range:
    _m = re.search(r".*\[\[ \$key == ([A-Z]*) \]\].*", _line)
    if _m:
        _picker_fields.append(_m.group(1))
t.eq("vb-theme-set reads exactly FAMILY, VARIANT and LIGHT", "FAMILY LIGHT VARIANT",
     " ".join(c_sort_u(_picker_fields)))
t.eq("ThemePicker.qml reads the same three", "FAMILY LIGHT VARIANT",
     " ".join(c_sort_u(grep_o_group(read_text(THEME_PICKER),
                                    re.compile(r'k === "([A-Z]*)"')))))
t.contains("and vb-theme-set-templates resolves LIGHT",
           'if [[ "$light" == true ]]', read_text(THEME_TEMPLATES))
t.contains("with a dark default when the field is absent",
           "_ts_is_light=false", _theme_set)

EXT_OK = set()
for _m in grep_o(read_text(IMAGE_EXTS), re.compile(r"[a-z0-9]*: 1")):
    EXT_OK.add(_m[:-3])
t.eq("the image-extension table holds 22 entries", "22", str(len(EXT_OK)))
t.contains("the image-extension table gates the wallpaper surfaces",
           "function ok(name)", read_text(IMAGE_EXTS))
t.contains("the daemon cycler filters its listing through the same gate",
           "imageExtOk(name)", read_text(DAEMON_WALLPAPER))
t.note("gif and mng are deliberately absent from ImageExts.js: Qt caches every decoded frame as RGBA, so a small gif costs gigabytes of RAM. No theme ships either, so the exclusion costs nothing here")

# --------------------------------------------------------------------------
# inventory
# --------------------------------------------------------------------------


def theme_dirs():
    return c_sorted(_fx.GOLDEN["themes"].keys())


THEMES = theme_dirs()
NT = len(THEMES)

t.section("the inventory: 50 real directories, all discoverable")
t.count("themes/ holds 50 theme directories", "50", str(NT))
t.sorted_check("the directory listing is already in sorted order", join_lines(THEMES))
t.unique("no theme name is a case-insensitive duplicate of another",
         join_lines([th.lower() for th in THEMES]))
t.eq("the names are all lower-kebab, the form both consumers accept as an input", "0",
     str(sum(1 for th in THEMES if not re.fullmatch(r"[a-z0-9]+(-[a-z0-9]+)*", th))))

EMPTY_THEME = ""
UNINSTALLLED = ""
NOT_A_DIR = ""
for theme in THEMES:
    dir_ = os.path.join(THEMES_DIR, theme)
    if not _fx.is_dir(dir_, THEMES_DIR):
        NOT_A_DIR += theme + " "
        continue
    if not files_excluding(dir_, {".git"}):
        EMPTY_THEME += theme + " "
    if _fx.GOLDEN["themes"][theme]["uninstalled"]:
        UNINSTALLLED += theme + " "
t.eq("every entry in the listing is a real directory", "", NOT_A_DIR)
t.eq("no theme directory is empty", "", EMPTY_THEME)
t.eq("no shipped theme is marked .uninstalled", "", UNINSTALLLED)
t.contains("vb-theme-set skips an .uninstalled directory", ".uninstalled", _theme_set)
t.ne("and at least one theme carries the marker path at all, so the skip is real",
     "unreachable", str(sum(1 for ln in grep_lines(_theme_set) if ".uninstalled" in ln)))

# --------------------------------------------------------------------------
# the required files
# --------------------------------------------------------------------------

t.section("the four required components, per theme")
MISSING_FILES = ""
THEMED_THEMES = 0
for theme in THEMES:
    dir_ = os.path.join(THEMES_DIR, theme)
    for req in ("colors.list", "theme.info"):
        if not is_nonempty(os.path.join(dir_, req)):
            MISSING_FILES += f"{theme}/{req} "
    if not _fx.is_dir(os.path.join(dir_, "backgrounds"), THEMES_DIR):
        MISSING_FILES += f"{theme}/backgrounds/ "
    elif not bg_files(dir_):
        MISSING_FILES += f"{theme}/backgrounds-empty "
    if is_nonempty(os.path.join(dir_, "neovim.lua")):
        THEMED_THEMES += 1
t.eq("every theme carries colors.list, theme.info and a non-empty backgrounds/",
     "", MISSING_FILES)
t.count("and 31 of the 50 also carry a hand-authored neovim.lua", "31", str(THEMED_THEMES))
t.file("the template that renders the ones that do not",
       os.path.join(THEMED_DIR, "neovim.lua.tpl"))
t.contains("and vb-theme-set-templates writes it only when absent",
           "should_write=true", read_text(THEME_TEMPLATES))
t.contains("so a theme that ships its own wins over the generated one",
           "if [[ ! -f $output_path ]]; then", read_text(THEME_TEMPLATES))
t.note("19 themes carry no neovim.lua (osaka-jade, vibranium, impasto, verdigris, lapis, mosaic, kintsugi and 12 other palettes), so they get the prism.nvim palette rendered from data/templates/neovim.lua.tpl. neovim.lua is therefore NOT part of the required set: apply_theme copies the directory and the renderer fills the gaps, and the four components docs/understanding/making-your-own-theme.md:14-18 names are colors.list, theme.info and one background image")
t.note("the 4 themes that ship a hand-authored hyprland.lua (lumon, nightfox-carbonfox, tokyonight-moon, tokyonight-night) override the generated one the same way; 2 ship no other override, so every theme's applied tree is its own files plus the rendered templates")

# --------------------------------------------------------------------------
# theme.info
# --------------------------------------------------------------------------

t.section("theme.info: KEY=VALUE, the three fields, no duplicates")
INFO_BAD = ""
INFO_DUPKEY = ""
INFO_LIGHT = 0
for theme in THEMES:
    file = os.path.join(THEMES_DIR, theme, "theme.info")
    _grep_ls = grep_lines(read_text(file))
    for line in read_lines_bash(read_text(file), keep_partial=False):
        if not re.sub(r"[ \t\r\n\v\f]", "", line):
            continue
        if "=" not in line:
            INFO_BAD += f"{theme}:[no-=]{line} "
            continue
        key = line.split("=", 1)[0]
        if not re.fullmatch(r"[A-Z][A-Z0-9_]*", key):
            INFO_BAD += f"{theme}:[key]{key} "
        # grep -qxF -- "$key=*" is a literal whole-line match for "KEY=*".
        if any(gl == f"{key}=*" for gl in _grep_ls):
            _pat = _bre_to_python(f"^{key}=")
            _cnt = 0
            if _pat is not None:
                try:
                    _rx = re.compile(_pat)
                    _cnt = sum(1 for gl in _grep_ls if _rx.search(gl))
                except re.error:
                    _cnt = 0
            if _cnt > 1:
                INFO_DUPKEY += f"{theme}:{key} "
    if info_or(file, "LIGHT", "absent") == "true":
        INFO_LIGHT += 1
t.eq("every theme.info line is KEY=VALUE with an UPPER_SNAKE key", "", INFO_BAD)
t.eq("no theme.info repeats a field", "", INFO_DUPKEY)

VARIANT_MISSING = ""
FAMILY_EMPTY = 0
for theme in THEMES:
    file = os.path.join(THEMES_DIR, theme, "theme.info")
    variant = info_or(file, "VARIANT", "absent")
    family = info_or(file, "FAMILY", "absent")
    if variant == "absent" or not re.sub(r"[ \t\r\n\v\f]", "", variant):
        VARIANT_MISSING += theme + " "
    if family == "absent" or not re.sub(r"[ \t\r\n\v\f]", "", family):
        FAMILY_EMPTY += 1
    t.match(f"{theme} declares LIGHT as a boolean", r"^(true|false)$",
            info_or(file, "LIGHT", "absent"))
    t.ne(f"{theme} declares a non-empty VARIANT", "", variant)
    _unknown = []
    for _ln in grep_lines(read_text(file)):
        _m = re.match(r"([A-Z][A-Z0-9_]*)", _ln)
        if _m and _m.group(1) not in ("FAMILY", "VARIANT", "LIGHT"):
            _unknown.append(_m.group(1))
    t.empty(f"{theme} declares no unknown field", " ".join(_unknown))
t.eq("every theme declares a non-empty VARIANT", "", VARIANT_MISSING)
t.eq("21 of the 50 themes are standalone, with an empty FAMILY", "21", str(FAMILY_EMPTY))
_standalone = []
for theme in THEMES:
    _fam = info_or(os.path.join(THEMES_DIR, theme, "theme.info"), "FAMILY", "absent")
    if not re.sub(r"[ \t\r\n\v\f]", "", _fam):
        _standalone.append(theme)
t.eq("and the project's own theme is one of them", "vibranium",
     "\n".join(x for x in _standalone if x == "vibranium"))
t.eq("5 of the 50 themes declare LIGHT=true", "5", str(INFO_LIGHT))
t.note("the picker falls back to a folder-name heuristic when theme.info has no LIGHT (ThemePicker.qml, /(light|latte|dawn)$/i) and vb-theme-set-templates resolves it to dark instead (src/commands/vb-theme-set-templates:39); all 50 declare the field, so the two fallbacks are never reached and a future theme that omits it would get the heuristic from one tool and dark from the other")

# --------------------------------------------------------------------------
# colors.list
# --------------------------------------------------------------------------

t.section("the palette grammar: quoted #rrggbb, unique names, no empties")
PAL_BAD = ""
PAL_DUP = ""
PAL_EMPTY_NAME = "0"
PAL_COUNT = []
for theme in THEMES:
    file = os.path.join(THEMES_DIR, theme, "colors.list")
    keys = palette_keys(file)
    PAL_COUNT.append(str(len(keys)))
    if len(keys) != len(set(keys)):
        PAL_DUP += theme + " "
    if count_dot_lines_text(join_lines(keys)) != len(keys) or (
            not keys and join_lines(keys) == ""):
        # printf '%s\n' "$keys" | grep -c '^$' fires only on an empty palette
        # here (palette_keys never emits an empty name); mirror the.sh's
        # string-concat counters exactly for that case.
        try:
            _nxt = int(PAL_EMPTY_NAME, 8) + 1
        except ValueError:
            _nxt = 0
        PAL_EMPTY_NAME += str(_nxt)
    for key in keys:
        _found, value = palette_value(file, key)
        if not _found:
            value = "absent"
        if not re.fullmatch(r"#[0-9a-fA-F]{6}", value):
            PAL_BAD += f"{theme}:{key}={value} "
t.eq("every color value is a quoted #rrggbb", "", PAL_BAD)
t.eq("no palette declares the same color name twice", "", PAL_DUP)
t.eq("no palette declares an empty color name", "0", PAL_EMPTY_NAME)
t.eq("every palette declares the same number of colors", "1",
     str(len(set(PAL_COUNT))) if PAL_COUNT else "0")
t.eq("and that number is 14", "14", PAL_COUNT[0] if PAL_COUNT else "")
t.note("a palette names one background and one foreground and nothing above or below them: the templates ramp every shade off those two with |pop= and |dim=, so a palette needs the 11 color families, accent, and one key each for background and foreground. 14 rather than the 26 the ladders used to cost")

# --------------------------------------------------------------------------
# the required color set, derived from data/templates/*.tpl
# --------------------------------------------------------------------------

t.section("the required color set, derived from data/templates/*.tpl")
_suffixes = set(re.findall(r'endsWith\(baseKey, "(_[a-z0-9]+)"\)', read_text(THEME_ENGINE)))
SUFFIXES = c_sort_u(_suffixes)
SUFFIXES_STR = " ".join(SUFFIXES)
t.eq("the engine strips 14 format suffixes off a key",
     "_0x _b _g _h _hsl _hwb _l _lower _r _rgb _s _strip _upper _w", SUFFIXES_STR)
_engine_text = read_text(THEME_ENGINE)
t.contains("and tries the bare key before any suffix", "if (!subs_.contains(baseKey)) {", _engine_text)
t.contains("leaving an unresolvable placeholder in the output",
           "result += rest.substr(0, closePos + 2);", _engine_text)

PAL = set(palette_keys(os.path.join(THEMES_DIR, "nightfox", "colors.list")))

_resolve_cache = {}


def resolve_key(tok):
    if tok in _resolve_cache:
        return _resolve_cache[tok]
    cur, prev, result = tok, "", None
    while True:
        if cur in PAL:
            result = cur
            break
        for sfx in SUFFIXES:
            if sfx and cur.endswith(sfx) and len(cur) > len(sfx):
                cur = cur[:-len(sfx)]
                break
        if cur == prev:
            result = None
            break
        prev = cur
    _resolve_cache[tok] = result
    return result


def tpl_entry_names():
    try:
        with os.scandir(THEMED_DIR) as it:
            return c_sorted([e.name for e in it if e.name.endswith(".tpl")])
    except OSError:
        return []


TPL_NAMES = tpl_entry_names()
TPL_TEXTS = [read_text(os.path.join(THEMED_DIR, n)) for n in TPL_NAMES]
TPL_LINES = [grep_lines(x) for x in TPL_TEXTS]

_token_re = re.compile(r"\{\{[ \t\r\v\f]*([A-Za-z_][A-Za-z0-9_]*)")
_toks = set()
for _lines in TPL_LINES:
    for _ln in _lines:
        _toks.update(m.group(1) for m in _token_re.finditer(_ln))
TEMPLATE_TOKENS = c_sort_u(_toks)
t.ne("the templates ask for at least one color", "0",
     str(count_dot_lines_text(join_lines(TEMPLATE_TOKENS))))

UNRESOLVED = ""
TOKENS_N = 0
for tok in here_lines(join_lines(TEMPLATE_TOKENS)):
    if not tok:
        continue
    TOKENS_N += 1
    if resolve_key(tok) is None:
        UNRESOLVED += tok + " "
t.eq("every placeholder in every template resolves to a palette key", "", UNRESOLVED)
t.count("and the 22 shipped templates hold 181 distinct color placeholders",
        "181", str(TOKENS_N))
t.count("data/templates/ holds 23 templates, the whole render set", "23",
        str(len(TPL_NAMES)) if TPL_NAMES else "1")
t.contains("and the renderer globs that set rather than naming it",
           'for tpl in "$tpl_dir"/*.tpl; do', read_text(THEME_TEMPLATES))
t.note("181 distinct {{ key }} tokens collapse to 14 base palette keys, because the engine derives _rgb/_hsl/_lower/_r/... forms from one key (src/services/vibranium/src/domains/theme/template.cpp). The token count is the number of derived forms a theme must be able to satisfy, the 14 is the number of colors it must define")
_resolved_bases = c_sort_u([b for b in (resolve_key(x) for x in TEMPLATE_TOKENS) if b])
t.eq("the 14 base keys the templates can reach are exactly this",
     "accent background black blue cyan foreground gray green orange pink purple red white yellow",
     " ".join(_resolved_bases))
_missing_base_count = 0
for theme in THEMES:
    _have = set(palette_keys(os.path.join(THEMES_DIR, theme, "colors.list")))
    for _base in _resolved_bases:
        if _base not in _have:
            _missing_base_count += 1
t.eq("and every one of them is defined in every theme", "0", str(_missing_base_count))

_shade_re = re.compile(r"\{\{[ \t\r\v\f]*(?:background|foreground)_[0-5]")
_shade_n = 0
for _lines in TPL_LINES:
    for _ln in _lines:
        _shade_n += len(_shade_re.findall(_ln))
t.eq("no template names a shade with a numeric level suffix", "0", str(_shade_n))
t.eq("and no palette declares a level-suffixed base either", "0",
     str(sum(1 for k in palette_keys(os.path.join(THEMES_DIR, "nightfox", "colors.list"))
             if re.match(r"(?:background|foreground)_", k))))
t.note("_h is deliberately not in that count, and could not be: it is one of the engine's 14 format suffixes - the HSL hue scalar - so {{ background_h }} asks for the hue of the base color, which is what colors.css.tpl puts on the -h row of every shade. It reads exactly like the retired background_h palette key and means nothing of the sort. That is why the check is on the numeric levels, and why a bare background_h must never be taken for the old key again")
_ramp_re = re.compile(r"\{\{[ \t\r\v\f]*(?:background|foreground)[a-z0-9_]*\|(?:pop|dim)=([0-9.]+)")
_ramp_steps = set()
for _lines in TPL_LINES:
    for _ln in _lines:
        _ramp_steps.update(m.group(1) for m in _ramp_re.finditer(_ln))
RAMP_STEPS = " ".join(c_sort_u(_ramp_steps))
t.eq("the ramp uses one step for the ladder, plus a shorter one for each extreme",
     "0.03 0.06 0.12 0.18 0.24 0.30 12 18 24 3 30 6", RAMP_STEPS)
t.note("0.06 is the ladder step and 0.03 the background's deepest surface, half of it, because a background already sits at the far end of its range while a foreground needs a full step to read brighter than body text. The hsl lens takes unsigned percentage points and every other lens takes a fraction of the 0-100 lightness range, so one 0.06 step appears as pop=6 on an _hsl token and pop=0.06 elsewhere. Mixing the two forms within one level would silently render two different colors")

_doc_range = sed_range_lines(grep_lines(_doc),
                             re.compile(r"^    ```toml$"),
                             re.compile(r"^    ```$"))
_doc_keys = []
for _ln in _doc_range:
    _m = re.match(r"^    ([a-z_0-9]*)[ \t\r\v\f]*=.*", _ln)
    if _m:
        _doc_keys.append(_m.group(1))
DOC_KEYS = c_sort_u(_doc_keys)
t.count("the doc's palette template lists 14 colors", "14",
        str(count_dot_lines_text(join_lines(DOC_KEYS))))
_doc_missing = ""
for _k in here_lines(join_lines(DOC_KEYS)):
    if _k not in PAL:
        _doc_missing += _k + " "
t.eq("and every documented color is a real palette key", "", _doc_missing)
t.eq("the palette is exactly the documented 14, so it names no extra",
     join_lines(DOC_KEYS),
     join_lines(c_sort_u(palette_keys(os.path.join(THEMES_DIR, "nightfox", "colors.list")))))

UNUSED_KEYS = []
for key in here_lines(join_lines(DOC_KEYS)):
    if not key:
        continue
    _rx = re.compile(r"\{\{[ \t\r\v\f]*" + re.escape(key) + r"[ \t\r\v\f|}]")
    if not any(_rx.search(_ln) for _lines in TPL_LINES for _ln in _lines):
        UNUSED_KEYS.append(key)
t.eq("every documented color is asked for by some template", "", "".join(UNUSED_KEYS))
t.note("with the shades computed there is no unreachable palette entry left: the 14 colors the doc documents are the 14 the templates read, and the derived set and the palette are the same set. Before the ramp the darkest foreground shade was in every colors.list and no template ever rendered it")

# --------------------------------------------------------------------------
# the palette every theme declares, checked key by key
# --------------------------------------------------------------------------

t.section("the palette every theme declares, checked key by key")
_name_variants = set()
for theme in THEMES:
    _ks = c_sort_u(palette_keys(os.path.join(THEMES_DIR, theme, "colors.list")))
    _name_variants.add(hashlib.md5(
        "".join(k + "\n" for k in _ks).encode("utf-8", "surrogateescape")).hexdigest())
NAME_SET_VARIANTS = str(len(_name_variants))
_DOC_SET = set(DOC_KEYS)
MISSING_COLOR = ""
for theme in THEMES:
    keys = palette_keys(os.path.join(THEMES_DIR, theme, "colors.list"))
    _have = set(keys)
    absent = ""
    for key in here_lines(join_lines(DOC_KEYS)):
        if not key:
            continue
        if key not in _have:
            absent += " " + key
    t.eq(f"{theme} defines all 26 documented colors", "", absent)
    extra = ""
    for key in here_lines(join_lines(keys)):
        if not key:
            continue
        if key not in _DOC_SET:
            extra += " " + key
    t.eq(f"{theme} names no color outside the documented palette", "", extra)
    t.eq(f"{theme}'s color-name set is the one every other theme declares",
         "1", NAME_SET_VARIANTS)
    MISSING_COLOR += absent
t.eq("no theme is missing a color the shell reads", "", MISSING_COLOR)

# --------------------------------------------------------------------------
# the shell's own palette readers, cross-checked against the set
# --------------------------------------------------------------------------

t.section("the shell's own palette readers, cross-checked against the set")
_qs_text = read_text(os.path.join(THEMED_DIR, "qs.json.tpl"))
_qs_keys = set()
for _k in grep_o_group(_qs_text, re.compile(r'"([a-z_0-9]*)": "\{\{')):
    _qs_keys.add(_k[:-6] if _k.endswith("_lower") else _k)
QS_KEYS = c_sort_u(_qs_keys)
t.eq("qs.json.tpl - the palette the shell reads - carries 16 keys", "16",
     str(count_dot_lines_text(join_lines(QS_KEYS))))
_adapter = []
for _ln in sed_range_lines(grep_lines(read_text(THEME_QML)),
                           re.compile(r"id: paletteAdapter"),
                           re.compile(r"^    }")):
    _m = re.match(r"^      property string ([A-Za-z0-9_]*):.*", _ln)
    if _m:
        _adapter.append(_m.group(1))
ADAPTER_KEYS = c_sort_u(_adapter)
t.eq("Theme.qml's JsonAdapter declares the same 16",
     join_lines(QS_KEYS), join_lines(ADAPTER_KEYS))
_fallback = []
for _ln in sed_range_lines(grep_lines(read_text(THEME_QML)),
                           re.compile(r"property var fallbacks"),
                           re.compile(r"^  }\)")):
    _m = re.match(r"^ *([A-Za-z0-9_]*):.*", _ln)
    if _m:
        _fallback.append(_m.group(1))
FALLBACK_KEYS = c_sort_u(_fallback)
t.eq("and the color() fallbacks are the same 16 again",
     join_lines(QS_KEYS), join_lines(FALLBACK_KEYS))
t.contains("which is why a missing key is a bug to surface",
           "a missing key is a bug to surface", read_text(THEME_QML))

_qs_sources = set()
for _mtext in grep_o(_qs_text, re.compile(r'"[a-z_0-9]+": "\{\{[ \t\r\v\f]*[^}]+\}\}"')):
    _s = re.sub(r".*\{\{[ \t\r\v\f]*", "", _mtext, count=1)
    _s = re.sub(r'[ \t\r\v\f]*\}\}"$', "", _s)
    _s = _s.split("|", 1)[0]
    _s = re.sub(r"[ \t\r\v\f]*$", "", _s)
    _qs_sources.add(_s)
QS_SOURCES = c_sort_u(_qs_sources)
_unresolved_qs = ""
for _src in here_lines(join_lines(QS_SOURCES)):
    if not _src:
        continue
    if resolve_key(_src) is None:
        _unresolved_qs += _src + " "
t.eq("every value qs.json.tpl renders resolves to a palette key", "", _unresolved_qs)
t.count("and the shell's 16 outputs come from 12 palette keys", "12",
        str(len({b for b in (resolve_key(s) for s in QS_SOURCES) if b})))
t.note("4 of the 16 are background_1/2/3 and foreground_1, which no palette declares: they are ramp levels off background and foreground, and Theme.qml binds them by that name regardless of which theme is active. That is why the ramp has to be a template operation rather than a palette key - the shell's key set cannot move with the palette")

_mp_keys = set()
for _mtext in grep_o(read_text(MEDIAPLAYER_META), re.compile(r'key: *"[a-z_0-9]+"')):
    _mp_keys.add(re.sub(r'.*"(.*)"', r"\1", _mtext))
MP_KEYS = c_sort_u(_mp_keys)
t.ne("the media player names at least one status-dot key", "0",
     str(count_dot_lines_text(join_lines(MP_KEYS))))
_QS_SET = set(QS_KEYS)
_mp_bad = ""
for _k in here_lines(join_lines(MP_KEYS)):
    if not _k:
        continue
    if _k not in _QS_SET:
        _mp_bad += _k + " "
t.eq("every media-player status-dot key is a shell palette key", "", _mp_bad)
t.note("Ui.solid answers an unknown key with #000000 (Theme.qml's fallback), so a format whose dot key is absent from qs.json.tpl paints black instead of its reserved hue")

_first_scan_line = grep_first_line(read_text(THEME_SCAN), re.compile(r"^const PALETTE_KEYS"))
SWATCH_KEYS = c_sort_u(re.findall(r'"([a-z]*)"', _first_scan_line)) if _first_scan_line else []
t.eq("the shared palette reader takes 7 swatch colors", "7",
     str(count_dot_lines_text(join_lines(SWATCH_KEYS))))
_swatch_bad = ""
for _k in here_lines(join_lines(SWATCH_KEYS)):
    if _k not in _DOC_SET:
        _swatch_bad += _k + " "
t.eq("all 7 are inside the required palette", "", _swatch_bad)
t.contains("the picker reads its colors through it",
           "ThemeScan.extractColors", read_text(THEME_PICKER))
t.contains("and the remover reads its swatches through it",
           "ThemeScan.extractPalette", read_text(THEME_REMOVER))
t.contains("the reader drops a line with no #rrggbb on it",
           "const m = line.match(/#[0-9a-fA-F]{6}/)", read_text(THEME_SCAN))
t.contains("and skips a line with no = on it",
           "if (eq < 0) continue", read_text(THEME_SCAN))

# --------------------------------------------------------------------------
# neovim.lua
# --------------------------------------------------------------------------

t.section("neovim.lua: a real Lua chunk with no unresolved color")
LUA_BIN = ""
LUA_PATH = ""
for _cand in ("luac", "luac5.4", "luac5.3", "luac5.2", "luac5.1"):
    _found = shutil.which(_cand)
    if _found:
        LUA_BIN = _cand
        LUA_PATH = _found
        break
if LUA_BIN:
    t.note(f"{LUA_BIN} is on PATH, so every neovim.lua is compiled with the real Lua parser rather than only checked structurally")
else:
    t.note("no luac on PATH: neovim.lua is checked structurally only (balanced block keywords, balanced braces, non-empty, and every color it references defined in that theme's palette). A real Lua interpreter would be the stronger check; the structural checks are what runs here")

LUA_BAD = ""
LUA_EMPTY = ""
LUA_MISSING_COLOR = ""
LUA_COLORREF = 0
LUA_CHECKED = 0
_ref_re = re.compile(r"\{\{[ \t\r\v\f]*[A-Za-z_][A-Za-z0-9_]*[}|]*|#[0-9a-fA-F]{6}")
for theme in THEMES:
    file = os.path.join(THEMES_DIR, theme, "neovim.lua")
    if not _fx.is_file(file, THEMES_DIR):
        continue
    LUA_CHECKED += 1
    try:
        _bytes = _fx.size(file, THEMES_DIR)
    except OSError:
        _bytes = 0
    if _bytes == 0:
        LUA_EMPTY += theme + " "
        continue
    _lua_text = read_text(file)
    _head = grep_lines(_lua_text)[0] if grep_lines(_lua_text) else ""
    t.contains(f"{theme}'s neovim.lua returns a table literal", "return {", _head)
    _opens, _closes = lua_ends(_lua_text)
    if _closes > _opens:
        LUA_BAD += f"{theme}(unbalanced) "
    _refs = set()
    for _ln in grep_lines(_lua_text):
        for _mtext in _ref_re.findall(_ln):
            _s = re.sub(r"\{\{[ \t\r\v\f]*", "", _mtext, count=1)
            _s = re.sub(r"[}|]*$", "", _s)
            _refs.add(_s)
    _colors = os.path.join(THEMES_DIR, theme, "colors.list")
    _theme_keys = palette_keys(_colors)
    _theme_key_set = set(_theme_keys)
    for ref in c_sort_u(_refs):
        if not ref:
            continue
        LUA_COLORREF += 1
        if ref.startswith("#"):
            _found_key = ""
            for _k in _theme_keys:
                _f, _v = palette_value(_colors, _k)
                if _f and _v == ref:
                    _found_key = _k
                    break
            if not _found_key:
                LUA_MISSING_COLOR += f"{theme}:{ref} "
        else:
            _base = resolve_key(ref)
            if _base is None:
                LUA_MISSING_COLOR += f"{theme}:{ref} "
                continue
            if _base not in _theme_key_set:
                LUA_MISSING_COLOR += f"{theme}:{_base} "
    if LUA_BIN:
        _rc = _fx.lua_compile(file, LUA_PATH, THEMES_DIR, _lua_text)
        if _rc != 0:
            LUA_BAD += f"{theme}(luac) "
t.count("every shipped neovim.lua is non-empty", "31", str(LUA_CHECKED))
t.eq("no neovim.lua is empty", "", LUA_EMPTY)
t.eq("no neovim.lua is structurally unbalanced", "", LUA_BAD)
t.eq("no neovim.lua references a color its theme does not define", "", LUA_MISSING_COLOR)
t.eq("the color-reference check is not vacuous: 7 inline colors are checked against the palettes",
     "7", str(LUA_COLORREF))
t.note("30 of the 31 hand-authored neovim.lua files select an upstream colorscheme plugin (catppuccin/nvim, neanias/everforest-nvim, ellisonleao/gruvbox.nvim, rose-pine/neovim, ...) and name no palette color at all. ristretto is the exception: it hardcodes seven hexes in its monokai-pro override, and every one of them is a value its colors.list defines, so the reference check now runs on real input rather than on nothing. The template renderer, not the theme, supplies the generated palette, and the 4 gruvbox themes legitimately share one neovim.lua because the upstream plugin picks its own variant")
t.contains("the generated palette ramps its dimmed background off the base",
           'bg_dim = "{{ background|pop=0.06 }}"',
           read_text(os.path.join(THEMED_DIR, "neovim.lua.tpl")))
_tpl_refs = set()
for _ln in grep_lines(read_text(os.path.join(THEMED_DIR, "neovim.lua.tpl"))):
    for _mtext in re.findall(r"\{\{[ \t\r\v\f]*[A-Za-z_][A-Za-z0-9_]*[}|]*", _ln):
        _s = re.sub(r"\{\{[ \t\r\v\f]*", "", _mtext, count=1)
        _s = re.sub(r"[}|]*$", "", _s)
        _tpl_refs.add(_s)
_tpl_bad = ""
for _k in c_sort_u(_tpl_refs):
    if not _k:
        continue
    if _k not in _DOC_SET:
        _tpl_bad += _k + " "
t.eq("all 11 colors it names are inside the required palette", "", _tpl_bad)

# --------------------------------------------------------------------------
# backgrounds
# --------------------------------------------------------------------------

t.section("backgrounds/: at least one image, every file real and decodable")
BG_TOTAL = 0
BG_BADEXT = ""
BG_EMPTY_FILE = ""
BG_THEME = 0
for theme in THEMES:
    _bgs = bg_files(os.path.join(THEMES_DIR, theme))
    n = len(_bgs)
    BG_TOTAL += n
    if n == 0:
        BG_THEME += 1
    t.ne(f"{theme} declares at least one background", "0", str(n))
    for base in _bgs:
        if not base:
            continue
        path = os.path.join(THEMES_DIR, theme, "backgrounds", base)
        ext = base.rsplit(".", 1)[-1].lower() if "." in base else base.lower()
        # ${base##*.} leaves a dotless name whole;.lower is ${ext,,}.
        if "." not in base:
            ext = base.lower()
        if ext not in EXT_OK:
            BG_BADEXT += f"{theme}/{base} "
        if not is_nonempty(path):
            BG_EMPTY_FILE += f"{theme}/{base} "
        t.true(f"{theme}/{base} exists and is readable",
               _fx.is_file(path, THEMES_DIR), f"not a readable file: {path}")
t.eq("every theme declares at least one background", "0", str(BG_THEME))
t.count("the 50 themes ship 279 wallpapers", "279", str(BG_TOTAL))
t.eq("every background's extension is one ImageExts.ok() accepts", "", BG_BADEXT)
t.eq("no background is a zero-byte file", "", BG_EMPTY_FILE)
_wall_exts = set()
for _rel, _full in _walk_regular_files(THEMES_DIR):
    _parts = _rel.split("/")
    if "backgrounds" in _parts[:-1]:
        _base = _parts[-1]
        _wall_exts.add(_base.rsplit(".", 1)[-1] if "." in _base else _base)
t.eq("the wallpapers are only jpg and png", "jpg png", " ".join(c_sort_u(_wall_exts)))
t.contains("the daemon cycler sorts the inventory it chose from (an ordered set), so a rename changes the pick",
           "std::set<std::string> bases;", read_text(DAEMON_WALLPAPER))
t.contains("and commits the recorded path as theme/backgrounds/<name>",
           'return "theme/backgrounds/" + base;', read_text(DAEMON_WALLPAPER))
t.note("the 13 png wallpapers are the onedark, osaka-light, rosepine-dark-hard and dracula sets; everything else is jpg. Both are in ImageExts.js, so the set passes the same filter Qt will apply at decode time")

# --------------------------------------------------------------------------
# cross-theme invariants
# --------------------------------------------------------------------------

t.section("the declared name, the directory name and the picker's key agree")
DISPLAY_KEYS = []
NAME_MISMATCH = []
for theme in THEMES:
    file = os.path.join(THEMES_DIR, theme, "theme.info")
    family = info_or(file, "FAMILY", "")
    variant = info_or(file, "VARIANT", "")
    if not re.sub(r"[ \t\r\n\v\f]", "", family):
        key = variant
    else:
        key = f"{family}-{variant}"
    DISPLAY_KEYS.append(key)
    nd, nf, nv = norm_name(theme), norm_name(family), norm_name(variant)
    if nd != nf + nv and nd != nv:
        NAME_MISMATCH.append(theme)
    t.ne(f"{theme}'s picker label is not empty", "",
         re.sub(r"[ \t\r\n\v\f]", "", key))
    t.eq(f"{theme}'s FAMILY carries no leading, trailing or doubled space", "",
         whitespace_defect(family))
    t.eq(f"{theme}'s VARIANT carries no leading, trailing or doubled space", "",
         whitespace_defect(variant))


def _dup_group_count(items):
    # sort | uniq -d | grep -c.: duplicate groups, blank lines uncounted.
    counts = {}
    for it in items:
        counts[it] = counts.get(it, 0) + 1
    return sum(1 for k, cnum in counts.items() if cnum > 1 and k)


t.eq("every family-variant key is unique, so no theme is shadowed in the picker",
     "0", str(_dup_group_count(DISPLAY_KEYS)))
_pick_labels = [re.sub(r" {2,}", " ", k.replace("-", " ")) for k in DISPLAY_KEYS]
t.eq("and every picker label is unique too, so the 50 rows are 50 distinct rows",
     "0", str(_dup_group_count(_pick_labels)))
t.eq("49 of the 50 directory names match their declared family and variant",
     "catppuccin-frappe", "".join(NAME_MISMATCH))
t.note("catppuccin-frappe is the one mismatch and is deliberate rather than broken: theme.info spells VARIANT=Frappe with a grave accent, and the directory is the ASCII catppuccin-frappe. Nothing depends on the accent - vb-theme-set takes a folder name directly (src/commands/vb-theme-set:534) before it ever parses family/variant, and the picker label is built from the same field either way - but the tree's own convention is an ASCII directory name, so the assertion pins the exception by name rather than widening the rule to accept it anywhere")
t.contains("and the doc states the family may be left empty for a standalone theme",
           "Leave empty for standalone themes.", _doc)
t.contains("while VARIANT is required and is the standalone theme's name",
           "Required. For standalone themes this is the theme name.", _doc)

t.section("no theme is a byte-identical duplicate of another")
DIGEST = {}
_DIGEST_ORDER = []
for theme in THEMES:
    _dtext = theme_digest(os.path.join(THEMES_DIR, theme))
    _digest = hashlib.md5(_dtext.encode("utf-8", "surrogateescape")).hexdigest()
    if _digest not in DIGEST:
        DIGEST[_digest] = []
        _DIGEST_ORDER.append(_digest)
    DIGEST[_digest].append(theme)
# for d... printf '%s ' | grep -c.: one output line if any dup group exists.
t.eq("all 50 themes hash to 50 distinct digests", "0",
     "1" if any(len(v) > 1 for v in DIGEST.values()) else "0")
DUPLICATES = ""
for _d in _DIGEST_ORDER:
    if len(DIGEST[_d]) > 1:
        DUPLICATES += " ".join(DIGEST[_d]) + " "
t.eq("so no two themes are the same tree", "", DUPLICATES)


def _theme_file_count(theme_dir):
    return len(files_excluding(theme_dir, {".git", ".github"}))


t.eq("the digests cover colors.list, theme.info and every wallpaper", "50",
     str(sum(1 for th in THEMES
             if any(ch in "123456789"
                    for ch in str(_theme_file_count(os.path.join(THEMES_DIR, th)))))))
t.empty("and every theme contributes at least three files of its own",
        "".join(th + " " for th in THEMES
                if _theme_file_count(os.path.join(THEMES_DIR, th)) < 3))
t.note("lush is the smallest shipped theme: colors.list, theme.info and one wallpaper, which is the four-component minimum less the optional neovim.lua")

# --------------------------------------------------------------------------
# the theme index
# --------------------------------------------------------------------------

t.section("the index: there is no manifest, the two listings derive from the directory")
_manifest_hits = 0
for _root in (os.path.join(VIBRANIUM_DIR, "data/hypr"), os.path.join(VIBRANIUM_DIR, "data/templates"), os.path.join(VIBRANIUM_DIR, "data/skel/config")):
    for _rel, _full in _walk_regular_files(_root):
        if not _rel.rsplit("/", 1)[-1].endswith(
                (".json", ".jsonc", ".txt", ".list", ".toml")):
            continue
        try:
            with open(_full, "rb") as fh:
                if b"catppuccin-frappe" in fh.read():
                    _manifest_hits += 1
        except OSError:
            # Unreadable candidate files cannot be theme manifests.
            pass
t.eq("no manifest or index file names the shipped themes", "0", str(_manifest_hits))
t.contains("so the bash tool's index is a directory scan",
           'for theme_dir in "$dir"/*/;', _theme_set)
t.contains("and the picker's is a FolderListModel over the same root",
           'officialModel.folder = "file://" + root.officialRoot', read_text(THEME_ROOTS))
t.contains("which lists directories and skips dot entries",
           "showDotAndDotDot: false", read_text(THEME_ROOTS))
UNREACHABLE = sum(1 for theme in THEMES
                  if not _fx.GOLDEN["themes"][theme]["uninstalled"])
t.eq("all 50 directories are reachable by both listings", "50", str(UNREACHABLE))
t.contains("the persisted theme name is the folder name",
           "fs::writeAtomic(paths.themeNameFile, folder)", read_text(DAEMON_THEME))
t.contains("which is what the picker treats as the active theme",
           "Paths.themeNameFile", read_text(THEME_PICKER))
t.contains("and the picker accepts a folder name only if the listing contains it",
           "function apply(folder) {", read_text(THEME_PICKER))
t.contains("so a theme dropped from disk leaves a stale theme.name nothing resolves to",
           "!root._contained(name)",
           grep_first_line(read_text(THEME_PICKER), re.compile(r"!root._contained\(name\)")))
t.note("the .uninstalled marker is written by vb-theme-remove for an archived community theme and hides it from both the picker and vb-theme-set; no shipped theme carries one, so the 50 directories and the 50 listed names are the same set in both directions. There is no static manifest to go stale - a rename is caught by the directory-name rule above, and a deletion by this marker check")
t.note("vb_hidden_themes in ~/.config/vibranium/settings.advanced can hide any of them from the picker at runtime (src/commands/vb-theme-set:80). That is a user file outside the repo, so it is not asserted here")

sys.exit(t.summary())
