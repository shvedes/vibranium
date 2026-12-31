#!/bin/bash
_HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [[ -z ${VB_REPO_ROOT:-} ]]; then
  VB_REPO_ROOT="$(cd "$_HERE"/../../../../.. && pwd)"
  export VB_REPO_ROOT
fi
# Suite: vibranium-contract - the daemon's CLI reply contract, exit
# codes, publication commit order and the absence of test hooks from
# the release binary.
#
# The transaction semantics live in native/vibranium-unit; the race
# gates live in cli/vibranium-race. This suite pins the wire shapes
# a client can rely on: one JSON line per reply, exit codes 0/2/3/4,
# the manifest-last publication order (observed with an inotify
# watcher, not assumed), and that the release binary carries none of
# the VB_TEST_HOOKS instrumentation the race suite depends on.

source "$VB_REPO_ROOT/tests/shell/lib/lib.sh"
source "$VB_REPO_ROOT/tests/shell/lib/harness.sh"
source "$VB_REPO_ROOT/tests/shell/lib/nativebuild.sh"

t_init "vibranium-contract" "vibranium CLI shapes, exit codes, publication order, hook absence"

require_tools python3 grep strings

NATIVE="$VIBRANIUM_DIR/src/services/vibranium"

t_section "the component contract"
t_file "the component Makefile exists" "$NATIVE/Makefile"
t_contains "it declares the vibranium component" "COMPONENT_ID := services/vibranium" "$(<"$NATIVE/Makefile")"
t_contains "it builds one executable" "COMPONENT_EXECUTABLES := vibranium" "$(<"$NATIVE/Makefile")"
t_contains "it speaks Daemon1" "COMPONENT_PROTOCOL := 1" "$(<"$NATIVE/Makefile")"
t_contains "it depends on dbus-1, gio-2.0 and fontconfig (no Qt)" "PKG_DEPS := dbus-1 gio-2.0 fontconfig" "$(grep -E '^PKG_DEPS :=' "$NATIVE/Makefile")"
t_not_contains "no Qt link dependency remains" "Qt6" "$(<"$NATIVE/Makefile")"
t_not_contains "no embedded-engine bridge remains" "jsbridge" "$(<"$NATIVE/Makefile")"

t_section "the prepared artifact"
if [[ -n ${VB_TEST_RUN_ID:-} ]]; then
  BUILD_ROOT="${VB_TEST_ARTIFACT_VIBRANIUM:-}"
  if [[ -z $BUILD_ROOT || ! -d $BUILD_ROOT/bin ]]; then
    t_block "vibranium: declared vibranium artifact unset under runner"
  fi
  t_ok "the vibranium artifact is prepared" "$BUILD_ROOT"
else
  BUILD_ROOT="$VIBRANIUM_DIR/src/services/vibranium/build"
  if [[ ! -x $BUILD_ROOT/bin/vibranium ]]; then
    if native_build "$NATIVE" "$BUILD_ROOT" >/dev/null 2>&1; then
      t_ok "the vibranium artifact is prepared" "native_build"
    else
      t_no "the vibranium artifact is prepared" "native_build failed"
      t_summary
      exit 1
    fi
  else
    t_ok "the vibranium artifact is prepared" "in-tree build"
  fi
fi
BIN="$BUILD_ROOT/bin/vibranium"
t_file "the release executable is produced" "$BIN"

t_section "test hooks are absent from the release binary"
HOOK_STRINGS="$(strings "$BIN" | grep -E 'VB_TEST_|CRASH_AT|HOLDER_LOG|holders\.log|after-data|after-revision|after-pub|before-manifest|after-manifest|before-signal' || true)"
t_empty "no VB_TEST_HOOKS strings in the release binary" "$HOOK_STRINGS"

# Isolated session roots for every CLI drive below.
ROOT="$(mktemp -d)"
trap_add 'rm -rf "$ROOT"'
export HOME="$ROOT/home"
export XDG_CONFIG_HOME="$ROOT/config"
export XDG_RUNTIME_DIR="$ROOT/run"
export VIBRANIUM_RUNTIME="$ROOT/run/vibranium"
export VIBRANIUM_STATE="$ROOT/state"
# Synthetic share root matching the installed /usr/share/vibranium/default layout.
VBHOME="$ROOT/vbhome"
mkdir -p "$VBHOME/default/hypr" "$VBHOME/default/themed" "$VBHOME/themes/testtheme/backgrounds"
cp -a "$VIBRANIUM_DIR/data/hypr/animations" "$VBHOME/default/hypr/animations"
cp -a "$VIBRANIUM_DIR/data/templates/." "$VBHOME/default/themed/"
export VB_VIBRANIUM_HOME="$VBHOME"
mkdir -p "$XDG_CONFIG_HOME/vibranium" "$VIBRANIUM_RUNTIME" "$VIBRANIUM_STATE"
printf '{}\n' > "$XDG_CONFIG_HOME/vibranium/settings.json"
SETTINGS="$XDG_CONFIG_HOME/vibranium/settings.json"
ENV_FILE="$VIBRANIUM_RUNTIME/settings.env"

run_cli() {
  # run_cli <label> <expected-rc> [stdin-text] -- args...
  local label="$1" want_rc="$2" stdin_text="$3"
  shift 3
  [[ "$1" == "--" ]] && shift
  local out rc
  out="$(printf '%s' "$stdin_text" | timeout 30 "$BIN" --json "$@" 2>"$ROOT/stderr.txt")"
  rc=$?
  LAST_OUT="$out"
  LAST_RC=$rc
  t_eq "$label: exit code" "$want_rc" "$rc"
}

json_check() {
  # json_check <label> <python-expr-on-d>: LAST_OUT must parse and satisfy the expr
  local label="$1" expr="$2"
  if printf '%s' "$LAST_OUT" | python3 -c "
import json,sys
d=json.load(sys.stdin)
assert $expr, d
" 2>"$ROOT/json-err.txt"; then
    t_ok "$label" "$LAST_OUT"
  else
    t_no "$label" "reply $LAST_OUT ($(cat "$ROOT/json-err.txt" | tail -1))"
  fi
}

t_section "usage and reply shapes"
run_cli "no arguments prints help" 0 "" --
t_contains "no arguments prints the top-level help" "Usage: vibranium <group> <verb>" "$LAST_OUT"
run_cli "unknown group" 2 "" -- frobnicate get
json_check "unknown group is invalid" "d['code']=='invalid'"
run_cli "unknown settings verb" 2 "" -- settings frobnicate
json_check "unknown settings verb is invalid" "d['code']=='invalid'"
run_cli "daemon ping before any state" 4 "" -- daemon ping
json_check "ping with nothing running is unavailable" "d['code']=='unavailable'"

t_section "settings verbs and exit codes"
run_cli "get unknown option" 2 "" -- settings get shell.notAnOption
json_check "get unknown names the key" "d['code']=='invalid' and d.get('key')=='shell.notAnOption'"
run_cli "set invalid value" 2 "fast" -- settings set RECORDING_FPS
json_check "invalid value rejected with key" "d['code']=='invalid' and d.get('key')=='RECORDING_FPS'"
run_cli "set bad stdin" 2 "{oops" -- settings set RECORDING_FPS
json_check "bad stdin is invalid" "d['code']=='invalid'"
run_cli "set valid" 0 "60" -- settings set RECORDING_FPS
json_check "set ok shape" "d['ok'] is True and d['revision']==1 and 'epoch' in d and d['result']['changed'][0]['key']=='RECORDING_FPS'"
run_cli "get committed" 0 "" -- settings get RECORDING_FPS
json_check "get reads back the commit" "d['result']['value']==60"
run_cli "toggle a non-bool" 2 "" -- settings toggle RECORDING_FPS
json_check "toggle non-bool invalid" "d['code']=='invalid'"
run_cli "toggle a bool" 0 "" -- settings toggle shell.idle.enabled
json_check "toggle commits" "d['ok'] is True and d['revision']==2"
run_cli "transact conflict" 3 "{\"expectedRevision\":1,\"ops\":[{\"op\":\"set\",\"key\":\"BRIGHTNESS_STEP\",\"value\":9}]}" -- settings transact
json_check "stale revision conflicts with current" "d['code']=='conflict' and d['revision']==2"
run_cli "transact conditional ok" 0 "{\"expectedRevision\":2,\"ops\":[{\"op\":\"set\",\"key\":\"BRIGHTNESS_STEP\",\"value\":9},{\"op\":\"set\",\"key\":\"BRIGHTNESS_NOTIFY\",\"value\":false}]}" -- settings transact
json_check "conditional transact commits" "d['ok'] is True and d['revision']==3 and len(d['result']['changed'])==2"
run_cli "transact multi-key unconditional" 2 "{\"expectedRevision\":0,\"ops\":[{\"op\":\"set\",\"key\":\"BRIGHTNESS_STEP\",\"value\":8},{\"op\":\"set\",\"key\":\"BRIGHTNESS_NOTIFY\",\"value\":true}]}" -- settings transact
json_check "multi-key without revision is invalid" "d['code']=='invalid'"

t_section "env and daemon verbs"
run_cli "env ensure creates" 0 "" -- env ensure
json_check "env ensure reports creation state" "d['ok'] is True"
t_file "settings.env rendered" "$ENV_FILE"
run_cli "env ensure idempotent" 0 "" -- env ensure
json_check "second ensure is a no-op" "d['result'].get('ensured') is False"
run_cli "daemon revision" 0 "" -- daemon revision
json_check "revision verb agrees" "d['result']['revision']==3"
run_cli "daemon status" 0 "" -- daemon status
json_check "status ok without a resident" "d['ok'] is True and d['result'].get('running') is False"
run_cli "daemon ping after publication" 0 "" -- daemon ping
json_check "ping answers from the publication" "d['ok'] is True"

t_section "malformed file fault"
printf '{ broken\n' > "$SETTINGS"
MALFORMED_SHA="$(sha256sum "$SETTINGS" | cut -d' ' -f1)"
run_cli "set on malformed file" 4 "30" -- settings set RECORDING_FPS
json_check "malformed write is fault exit 4" "d['code']=='fault'"
t_eq "malformed file untouched" "$MALFORMED_SHA" "$(sha256sum "$SETTINGS" | cut -d' ' -f1)"
FAULT="$(python3 -c "import json;print(json.load(open('$VIBRANIUM_RUNTIME/pub/settings.pub.json'))['fault'])" 2>/dev/null || echo MISSING)"
t_eq "publication keeps last-good with malformed fault" "malformed" "$FAULT"
printf '{}\n' > "$SETTINGS"

t_section "publication commit order (inotify trace)"
ORDER_OUT="$ROOT/order.txt"
cat > "$ROOT/watch2.py" <<'PY'
import os, struct, subprocess, sys, time, select, ctypes
libc = ctypes.CDLL("libc.so.6", use_errno=True)
IN_MOVED_TO = 0x80
fd = libc.inotify_init1(os.O_NONBLOCK)
dirs = sys.argv[1].split(":")
for d in dirs:
    os.makedirs(d, exist_ok=True)
    libc.inotify_add_watch(fd, d.encode(), IN_MOVED_TO)
env = dict(os.environ)
proc = subprocess.Popen([sys.argv[2], "settings", "set", "shell.idle.enabled"],
                        stdin=subprocess.PIPE, stdout=subprocess.PIPE, env=env)
proc.stdin.write(b"true"); proc.stdin.close()
events = []
deadline = time.time() + 30
while time.time() < deadline:
    r,_,_ = select.select([fd], [], [], 0.1)
    if r:
        data = os.read(fd, 65536)
        off = 0
        while off + 16 <= len(data):
            wd, mask, cookie, ln = struct.unpack_from("iIII", data, off)
            name = data[off+16:off+16+ln].split(b"\0")[0].decode()
            events.append(name)
            off += 16 + ln
    if proc.poll() is not None:
        r,_,_ = select.select([fd], [], [], 0.3)
        if not r: break
print("\n".join(events))
sys.exit(proc.returncode)
PY
if timeout 60 python3 "$ROOT/watch2.py" "$XDG_CONFIG_HOME/vibranium:$VIBRANIUM_RUNTIME:$VIBRANIUM_RUNTIME/pub:$VIBRANIUM_STATE/daemon" "$BIN" > "$ORDER_OUT" 2>"$ROOT/watch2.err"; then
  t_ok "watched transaction committed" "$(paste -sd' ' "$ORDER_OUT")"
else
  t_no "watched transaction committed" "$(cat "$ROOT/watch2.err")"
fi
python3 - "$ORDER_OUT" <<'PY'
import sys
names = [l.strip() for l in open(sys.argv[1]) if l.strip()]
def at(name):
    return names.index(name) if name in names else -1
ok = (0 <= at("settings.json") < at("revision.json") < at("settings.pub.json") < at("manifest.json"))
env_ok = at("settings.env") >= 0
print("ORDER", " ".join(names))
sys.exit(0 if ok and env_ok else 1)
PY
if [[ $? -eq 0 ]]; then
  t_ok "commit order is data, revision, pub, manifest last" "$(paste -sd' ' "$ORDER_OUT")"
else
  t_no "commit order is data, revision, pub, manifest last" "$(paste -sd' ' "$ORDER_OUT")"
fi


t_section "hypr verbs and conflict detail"
HYPR_DIR="$XDG_CONFIG_HOME/hypr/hyprland.conf.d"
mkdir -p "$HYPR_DIR"
printf 'hl.config({\n    general = {\n        border_size = 2,\n        gaps_in = 4,\n    },\n})\n' > "$HYPR_DIR/look-and-feel.lua"
run_cli "hypr get seeded value" 0 "" -- hypr get hypr.general.border_size
json_check "hypr get resolves the file value" "d['result']['value']==2"
run_cli "hypr set commits" 0 '[{"op":"set","key":"hypr.general.border_size","value":5}]' -- hypr set
json_check "hypr set ok shape" "d['ok'] is True and d['result']['changed'][0]['key']=='hypr.general.border_size'"
t_contains "hypr set rewrote the lua option" "border_size = 5" "$(cat "$HYPR_DIR/look-and-feel.lua")"
sed -i 's/gaps_in = 4/gaps_in = 9/' "$HYPR_DIR/look-and-feel.lua"
run_cli "hypr set after unrelated hand edit" 0 '[{"op":"set","key":"hypr.general.border_size","value":7}]' -- hypr set
json_check "unrelated hand edit is no conflict" "d['ok'] is True"
t_contains "unrelated hand edit preserved" "gaps_in = 9" "$(cat "$HYPR_DIR/look-and-feel.lua")"
sed -i 's/border_size = 7/border_size = 11/' "$HYPR_DIR/look-and-feel.lua"
run_cli "hypr set conflicts on same-path edit" 3 '[{"op":"set","key":"hypr.general.border_size","value":3}]' -- hypr set
json_check "conflict carries file/path/disk/desired" "d['code']=='conflict' and d['file']=='look-and-feel.lua' and d['path']=='general.border_size' and d['disk']==11 and d['desired']==7"
t_contains "conflict left the file untouched" "border_size = 11" "$(cat "$HYPR_DIR/look-and-feel.lua")"
sed -i 's/border_size = 11/border_size = 7/' "$HYPR_DIR/look-and-feel.lua"
run_cli "hypr preset bounce" 0 "" -- hypr preset bounce
json_check "preset commits" "d['ok'] is True"
t_contains "preset symlink targets the bundled shelf" "animations/bounce.lua" "$(readlink "$HYPR_DIR/animations.lua")"
run_cli "hypr smartgaps on" 0 "" -- hypr smartgaps on
t_file "smart-gaps.lua created" "$HYPR_DIR/smart-gaps.lua"
run_cli "hypr smartgaps off" 0 "" -- hypr smartgaps off
if [[ ! -e "$HYPR_DIR/smart-gaps.lua" ]]; then t_ok "smart-gaps.lua removed" ""; else t_no "smart-gaps.lua removed" "still present"; fi
REV_NOW="$(python3 -c "import json;print(json.load(open('$VIBRANIUM_STATE/daemon/revision.json'))['revision'])")"
run_cli "hypr observe stale revision" 3 "{\"instance\":\"inst-contract\",\"forRevision\":$((REV_NOW + 9)),\"values\":{\"general.border_size\":9}}" -- hypr observe
json_check "future observation is stale exit 3" "d['code']=='conflict'"
run_cli "hypr observe accepted" 0 "{\"instance\":\"inst-contract\",\"forRevision\":$REV_NOW,\"values\":{\"general.border_size\":9}}" -- hypr observe
json_check "observation accepted at current revision" "d['ok'] is True and d['result']['observedRevision']==$REV_NOW and d['result']['observed']['hypr.general.border_size']==9"
run_cli "settings bump past observation" 0 "3" -- settings set BRIGHTNESS_STEP
run_cli "hypr observe now stale" 3 "{\"instance\":\"inst-contract\",\"forRevision\":$REV_NOW,\"values\":{}}" -- hypr observe
json_check "pre-bump observation rejected" "d['code']=='conflict'"

t_section "misc verbs and the cursor discovery golden"
export XDG_DATA_HOME="$HOME/.local/share"
mkdir -p "$XDG_DATA_HOME/icons/ZzGolden/cursors" "$HOME/.icons/ZzGoldenHome/cursors"
python3 - "$HOME" <<'PY'
import os, struct, sys
home = sys.argv[1]
def xcursor(path, sizes):
    data = b"Xcur" + struct.pack("<III", 16, 0x10000, len(sizes))
    for s in sizes:
        data += struct.pack("<III", 0xfffd0002, s, 0)
    with open(path, "wb") as fh:
        fh.write(data)
xcursor(os.path.join(home, ".local/share/icons/ZzGolden/cursors/default"), [24, 48])
with open(os.path.join(home, ".local/share/icons/ZzGolden/index.theme"), "w") as fh:
    fh.write("[Icon Theme]\nName=Golden Pretty\n")
xcursor(os.path.join(home, ".icons/ZzGoldenHome/cursors/default"), [32])
PY
run_cli "cursor get discovers pairs" 0 "" -- cursor get --rescan
json_check "cursor get shape" "d['ok'] is True and 'cursor' in d['result'] and 'cursorPairs' in d['result']"
python3 -c "
import json,sys
d=json.load(sys.stdin)
pairs={p['folder']:(p['display'],p['sizes']) for p in d['result']['cursorPairs']}
assert pairs.get('ZzGolden')==('Golden Pretty',[24,48]), pairs.get('ZzGolden')
assert pairs.get('ZzGoldenHome')==('ZzGoldenHome',[32]), pairs.get('ZzGoldenHome')
assert 'Adwaita' in pairs, sorted(pairs)
print('ok')
" <<<"$LAST_OUT" > "$ROOT/pairs-check.txt" 2>"$ROOT/pairs-check.err"
if [[ "$(cat "$ROOT/pairs-check.txt")" == "ok" ]]; then
  t_ok "daemon cursor pairs match the fixture golden" "ZzGolden/ZzGoldenHome/Adwaita"
else
  t_no "daemon cursor pairs match the fixture golden" "$(head -5 "$ROOT/pairs-check.err")"
fi
run_cli "cursor set bad size" 2 '{"theme":"ZzGolden","size":25}' -- cursor set
json_check "undiscovered pair rejected" "d['code']=='invalid' and d.get('key')=='misc.cursorSize'"
run_cli "cursor set exact pair" 0 '{"theme":"ZzGolden","size":48}' -- cursor set
json_check "exact pair commits" "d['ok'] is True and d['result']['adjusted'] is False"
run_cli "cursor theme-only adjusts" 0 '{"theme":"ZzGoldenHome"}' -- cursor set
json_check "theme-only reports adjusted nearest size" "d['ok'] is True and d['result']['adjusted'] is True and d['result']['cursor']['size']==32"
run_cli "font get" 0 "" -- font get
json_check "font get shape" "d['ok'] is True and isinstance(d['result']['fonts'], list) and 'family' in d['result']['font']"
json_check "font faces are enriched objects" "all(isinstance(f, dict) and isinstance(f.get('family'), str) and isinstance(f.get('style'), str) and isinstance(f.get('spacing'), int) for f in d['result']['fonts'])"
if command -v fc-list >/dev/null 2>&1; then
  fc-list -f $'%{family}\x1f%{style}\x1f%{spacing}\n' > "$ROOT/fc-list.txt" 2>/dev/null || true
  python3 - "$BIN" "$ROOT/fc-list.txt" > "$ROOT/font-golden.txt" 2>&1 <<'PY'
import json, subprocess, sys, os
# Golden: the daemon's enriched faces must equal the fc-list collapse
# FontPicker applies (first comma element, empty style = Regular,
# numeric spacing, deduped), order-insensitive.
expected = set()
for line in open(sys.argv[2], encoding="utf-8", errors="replace"):
    parts = line.rstrip("\n").split("\x1f")
    if len(parts) < 3 or parts[0].strip() == "":
        continue
    try:
        spacing = int(parts[2].strip())
    except ValueError:
        spacing = 0
    fam = parts[0].split(",")[0].strip()
    sty = parts[1].split(",")[0].strip() or "Regular"
    if fam == "":
        continue
    expected.add((fam, sty, spacing))
out = subprocess.run([sys.argv[1], "--json", "font", "get"], capture_output=True, text=True, env=dict(os.environ))
reply = json.loads(out.stdout.strip().splitlines()[-1])
actual = {(f["family"], f["style"], f["spacing"]) for f in reply["result"]["fonts"]}
missing = sorted(expected - actual)[:5]
extra = sorted(actual - expected)[:5]
print("expected", len(expected), "actual", len(actual), "missing", missing, "extra", extra)
sys.exit(0 if expected == actual and len(actual) > 0 else 1)
PY
  if [[ $? -eq 0 ]]; then
    t_ok "daemon font faces golden-match the fc-list collapse" "$(cat "$ROOT/font-golden.txt")"
  else
    t_no "daemon font faces golden-match the fc-list collapse" "$(cat "$ROOT/font-golden.txt")"
  fi
else
  t_block "fc-list unavailable for the font golden compare"
fi
run_cli "font observe rank0" 0 '{"rank":0,"value":"Mono 11"}' -- font observe
json_check "font observe commits at rank 0" "d['ok'] is True and d['result']['font']['rank']==0 and d['result']['font']['family']=='Mono'"
run_cli "font observe bad rank" 2 '{"rank":1,"value":"Mono 11"}' -- font observe
json_check "non-zero observe rank rejected" "d['code']=='invalid'"

t_section "theme commit, generations and wallpaper ops"
mkdir -p "$VIBRANIUM_STATE/theme"
printf 'marker-legacy\n' > "$VIBRANIUM_STATE/theme/marker.txt"
printf 'background = "#101010"\nforeground = "#eeeeee"\n' > "$VBHOME/themes/testtheme/colors.list"
printf 'LIGHT=false\n' > "$VBHOME/themes/testtheme/theme.info"
printf 'fake-a' > "$VBHOME/themes/testtheme/backgrounds/a.jpg"
printf 'fake-b' > "$VBHOME/themes/testtheme/backgrounds/b.png"
printf 'not-image' > "$VBHOME/themes/testtheme/backgrounds/n.txt"
printf 'local bg = "{{background}}"\n' > "$VBHOME/default/themed/colors.lua.tpl"
printf 'hl.config({}) -- {{foreground}}\n' > "$VBHOME/default/themed/hyprland.lua.tpl"
export VB_VIBRANIUM_CATALOG="$VIBRANIUM_DIR/shell/common/settings/catalog.jsonc"
export VB_VIBRANIUM_SETTINGS_LIB_DIR="$VIBRANIUM_DIR/shell/common/settings"
run_cli "theme commit" 0 '{"folder":"testtheme","source":"official","isLight":false,"forceTemplates":[],"expectedRevision":0}' -- theme commit
json_check "theme commit shape" "d['ok'] is True and d['result']['generation'].endswith('-testtheme') and d['result']['folder']=='testtheme'"
t_contains "legacy dir migrated" "marker-legacy" "$(cat "$VIBRANIUM_STATE/theme-generations/0-legacy/marker.txt")"
GEN_NAME="$(python3 -c "import json,sys; print(json.loads(sys.argv[1])['result']['generation'])" "$LAST_OUT")"
t_contains "theme symlink targets the generation" "theme-generations/$GEN_NAME" "$(readlink "$VIBRANIUM_STATE/theme")"
t_eq "generation file sealed 0444" "444" "$(stat -c %a "$VIBRANIUM_STATE/theme/colors.lua")"
t_eq "theme.name after link" "testtheme" "$(cat "$VIBRANIUM_STATE/theme.name")"
run_cli "wallpaper get after theme commit" 0 "" -- wallpaper get
json_check "auto-picked first inventory image" "d['result']['inventory']==['a.jpg','b.png'] and d['result']['current'].endswith('/a.jpg')"
run_cli "wallpaper step" 0 "" -- wallpaper step +1
json_check "step advances" "d['ok'] is True and d['result']['current'].endswith('/b.png')"
printf 'outside-bytes' > "$ROOT/outside.png"
run_cli "wallpaper set outside image" 0 "" -- wallpaper set "$ROOT/outside.png"
json_check "outside set imports hash-named" "d['ok'] is True and __import__('re').search(r'/[0-9a-f]{8}-outside\\.png$', d['result']['current'])"
IMPORTED_BASE="$(python3 -c "import json,sys,os; print(os.path.basename(json.loads(sys.argv[1])['result']['current']))" "$LAST_OUT")"
run_cli "wallpaper set same outside image again" 0 "" -- wallpaper set "$ROOT/outside.png"
json_check "repeated import of one path targets the same file" "d['ok'] is True and d['result']['current'].endswith('/$IMPORTED_BASE')"
IMPORTED_COUNT="$(ls "$XDG_CONFIG_HOME/vibranium/themes/testtheme/backgrounds/" 2>/dev/null | grep -c "^${IMPORTED_BASE%%-*}-outside\.png$" || true)"
t_eq "repeated import did not duplicate the file" "1" "$IMPORTED_COUNT"
run_cli "wallpaper hide current" 0 "" -- wallpaper hide "testtheme/$IMPORTED_BASE"
json_check "hide steps away from current" "d['ok'] is True and not d['result']['current'].endswith('$IMPORTED_BASE')"
run_cli "wallpaper restore" 0 "" -- wallpaper restore "testtheme/$IMPORTED_BASE"
json_check "restore re-admits" "d['ok'] is True and '$IMPORTED_BASE' in d['result']['inventory']"
run_cli "wallpaper remove builtin hides" 0 "" -- wallpaper remove "testtheme/a.jpg"
json_check "builtin remove hides" "d['ok'] is True and 'a.jpg' not in d['result']['inventory'] and 'testtheme/a.jpg' in d['result']['hidden']"
t_file "builtin file still in the generation" "$VIBRANIUM_STATE/theme/backgrounds/a.jpg"
run_cli "wallpaper restore-all" 0 "" -- wallpaper restore-all
json_check "restore-all clears hidden" "d['ok'] is True and d['result']['hidden']==[]"
python3 - "$VIBRANIUM_STATE/wallpaper.json" <<'PY'
import json, sys
path = sys.argv[1]
doc = json.load(open(path))
doc.get("data", {}).pop("testtheme", None)
json.dump(doc, open(path, "w"), indent=4)
PY
WP_SHA="$(sha256sum "$VIBRANIUM_STATE/wallpaper.json" | cut -d' ' -f1)"
run_cli "wallpaper plain get after wipe" 0 "" -- wallpaper get
json_check "plain get answers from the publication without reconciling" "d['result']['current'].endswith('/b.png')"
t_eq "plain get wrote nothing" "$WP_SHA" "$(sha256sum "$VIBRANIUM_STATE/wallpaper.json" | cut -d' ' -f1)"
run_cli "wallpaper get --reconcile" 0 "" -- wallpaper get --reconcile
json_check "reconcile auto-picks" "d['ok'] is True and d['result']['current'].endswith(d['result']['inventory'][0])"
run_cli "theme list" 0 "" -- theme list
json_check "theme list shape" "d['ok'] is True and any(g['current'] for g in d['result']['generations'])"
json_check "theme list catalog shape" "d['ok'] is True and any(t['folder']=='testtheme' and t['source']=='official' and t['colors'].get('background')=='#101010' and t['isLight'] is False and isinstance(t.get('display'), str) for t in d['result']['themes'])"
run_cli "theme current" 0 "" -- theme current
json_check "theme current shape" "d['result']['folder']=='testtheme' and d['result']['generation'].endswith('-testtheme')"
run_cli "wallpaper hide for purge" 0 "" -- wallpaper hide "testtheme/a.jpg"
json_check "hide before purge" "d['ok'] is True and 'testtheme/a.jpg' in d['result']['hidden']"
PREV_REV="$(python3 -c "import json,sys; print(json.loads(sys.argv[1])['revision'])" "$LAST_OUT")"
run_cli "wallpaper purge-theme" 0 "" -- wallpaper purge-theme testtheme
json_check "purge-theme reply shape" "d['ok'] is True and d['revision']==$PREV_REV+1 and d['result']['removed']==2 and d['result']['theme']=='testtheme'"
python3 - "$VIBRANIUM_STATE/wallpaper.json" "$VIBRANIUM_STATE/hidden-wallpapers.json" <<'PY'
import json, sys
data = json.load(open(sys.argv[1])).get("data", {})
hidden = json.load(open(sys.argv[2])).get("hidden", [])
assert "testtheme" not in data, data
assert "testtheme/a.jpg" not in hidden, hidden
print("OK")
PY
if [[ $? -eq 0 ]]; then
  t_ok "purge-theme cleared pointer and hidden entries on disk" ""
else
  t_no "purge-theme cleared pointer and hidden entries on disk" ""
fi
unset VB_VIBRANIUM_CATALOG VB_VIBRANIUM_SETTINGS_LIB_DIR
export VB_VIBRANIUM_HOME="$VIBRANIUM_DIR"
chmod -R u+w "$VIBRANIUM_STATE/theme-generations" 2>/dev/null || true

t_section "one revision across every publication"
python3 - "$VIBRANIUM_RUNTIME/pub" <<'PY'
import hashlib, json, os, sys
pub = sys.argv[1]
manifest = json.load(open(os.path.join(pub, "manifest.json")))
rev = manifest["revision"]
files = manifest["files"]
for name in ["settings.pub.json", "hypr.pub.json", "misc.pub.json",
             "theme.pub.json", "wallpaper.pub.json"]:
    assert name in files, name
    data = open(os.path.join(pub, name), "rb").read()
    assert hashlib.sha256(data).hexdigest() == files[name], name
    body = json.loads(data)
    assert body["revision"] == rev, (name, body["revision"], rev)
print("OK", rev)
PY
if [[ $? -eq 0 ]]; then
  t_ok "all pub files share the manifest revision and hashes" ""
else
  t_no "all pub files share the manifest revision and hashes" "see python assertion"
fi

t_section "D-Bus properties on a private bus"
if command -v dbus-run-session >/dev/null 2>&1 && command -v busctl >/dev/null 2>&1; then
  cat > "$ROOT/dbus-check.sh" <<'EOS'
#!/bin/bash
export VB_VIBRANIUM_IDLE_EXIT_MS=0
"$1" --daemon 2>"$2/daemon.err" &
DPID=$!
trap 'kill $DPID 2>/dev/null; wait $DPID 2>/dev/null' EXIT
for _ in $(seq 1 100); do
  [[ -S "$VIBRANIUM_RUNTIME/vibranium.sock" ]] && break
  sleep 0.1
done
busctl --user introspect org.vibranium.Daemon /org/vibranium/Daemon1 > "$2/introspect.txt" 2>&1
busctl --user get-property org.vibranium.Daemon /org/vibranium/Daemon1 org.vibranium.Daemon1 Hypr > "$2/hypr.txt" 2>&1
busctl --user get-property org.vibranium.Daemon /org/vibranium/Daemon1 org.vibranium.Daemon1 Theme > "$2/theme.txt" 2>&1
busctl --user get-property org.vibranium.Daemon /org/vibranium/Daemon1 org.vibranium.Daemon1 Wallpaper > "$2/wallpaper.txt" 2>&1
busctl --user get-property org.vibranium.Daemon /org/vibranium/Daemon1 org.vibranium.Daemon1 Faults > "$2/faults.txt" 2>&1
busctl --user call org.vibranium.Daemon /org/vibranium/Daemon1 org.vibranium.Daemon1 Snapshot > "$2/snapshot.txt" 2>&1
busctl --user call org.vibranium.Daemon /org/vibranium/Daemon1 org.vibranium.Daemon1 Transact tss 999999 hypr.observe '{"instance":"x","forRevision":0,"values":{}}' > "$2/transact.txt" 2>&1; echo "rc=$?" >> "$2/transact.txt"
echo done
EOS
  chmod +x "$ROOT/dbus-check.sh"
  if timeout 60 dbus-run-session -- bash "$ROOT/dbus-check.sh" "$BIN" "$ROOT" > "$ROOT/dbus-out.txt" 2>&1; then
    t_ok "private-bus daemon answered introspection" ""
  else
    t_no "private-bus daemon answered introspection" "$(cat "$ROOT/dbus-out.txt" "$ROOT/daemon.err" 2>/dev/null | head -10)"
  fi
  for prop in Hypr Theme Wallpaper Faults; do
    case "$prop" in
      Hypr) needle='desired'; file="$ROOT/hypr.txt" ;;
      Theme) needle='generation'; file="$ROOT/theme.txt" ;;
      Wallpaper) needle='inventory'; file="$ROOT/wallpaper.txt" ;;
      Faults) needle='settings'; file="$ROOT/faults.txt" ;;
    esac
    if [[ -f "$file" ]] && grep -qF "$needle" "$file"; then
      t_ok "D-Bus $prop property carries its publication body" ""
    else
      t_no "D-Bus $prop property carries its publication body" "$(cat "$file" 2>/dev/null | head -3)"
    fi
  done
  if grep -q "Hypr" "$ROOT/introspect.txt" 2>/dev/null && grep -q "Wallpaper" "$ROOT/introspect.txt" 2>/dev/null; then
    t_ok "introspection lists the new properties" ""
  else
    t_no "introspection lists the new properties" "$(head -5 "$ROOT/introspect.txt" 2>/dev/null)"
  fi
  if grep -q "stale observation" "$ROOT/transact.txt" 2>/dev/null && grep -q "rc=[^0]" "$ROOT/transact.txt"; then
    t_ok "stale hypr.observe Transact maps to Conflict" ""
  else
    t_no "stale hypr.observe Transact maps to Conflict" "$(cat "$ROOT/transact.txt" 2>/dev/null)"
  fi
else
  t_block "D-Bus properties need dbus-run-session and busctl"
fi

t_section "shadow mode never writes durable inputs or pub/"
SETTINGS_SHA_BEFORE="$(sha256sum "$SETTINGS" | cut -d' ' -f1)"
MANIFEST_SHA_BEFORE="$(sha256sum "$VIBRANIUM_RUNTIME/pub/manifest.json" | cut -d' ' -f1)"
REV_BEFORE="$(python3 -c "import json;print(json.load(open('$VIBRANIUM_RUNTIME/pub/manifest.json'))['revision'])")"
run_cli "shadow settings set" 0 "62" -- --shadow settings set RECORDING_FPS
json_check "shadow set commits on the shadow revision sequence" "d['ok'] is True and d['revision']==$REV_BEFORE+1"
t_eq "durable settings untouched by shadow" "$SETTINGS_SHA_BEFORE" "$(sha256sum "$SETTINGS" | cut -d' ' -f1)"
t_eq "production manifest untouched by shadow" "$MANIFEST_SHA_BEFORE" "$(sha256sum "$VIBRANIUM_RUNTIME/pub/manifest.json" | cut -d' ' -f1)"
t_contains "shadow settings snapshot carries the shadow value" '"RECORDING_FPS": 62' "$(cat "$VIBRANIUM_RUNTIME/pub-shadow/settings.json")"
run_cli "shadow settings get" 0 "" -- --shadow settings get RECORDING_FPS
json_check "shadow get reads the shadow publication" "d['ok'] is True and d['result']['value']==62"
run_cli "durable get unaffected by shadow" 0 "" -- settings get RECORDING_FPS
json_check "durable value is still the pre-shadow one" "d['ok'] is True and d['result']['value']!=62"

t_section "resident shadow daemon serves only pub-shadow"
export VB_VIBRANIUM_IDLE_EXIT_MS=0
"$BIN" --daemon --shadow 2>"$ROOT/shadow-daemon.err" &
SHADOW_DPID=$!
SHADOW_READY=0
for _ in $(seq 1 150); do
  [[ -S "$VIBRANIUM_RUNTIME/pub-shadow/vibranium.sock" ]] && { SHADOW_READY=1; break; }
  sleep 0.1
done
t_eq "shadow daemon bound its pub-shadow socket" "1" "$SHADOW_READY"
if [[ $SHADOW_READY -eq 1 ]]; then
  run_cli "shadow set via resident shadow" 0 "9" -- --shadow settings set BRIGHTNESS_STEP
  json_check "resident shadow commits" "d['ok'] is True"
  t_eq "durable settings still untouched" "$SETTINGS_SHA_BEFORE" "$(sha256sum "$SETTINGS" | cut -d' ' -f1)"
fi
kill "$SHADOW_DPID" 2>/dev/null || true
wait "$SHADOW_DPID" 2>/dev/null || true
unset VB_VIBRANIUM_IDLE_EXIT_MS

t_section "resident adoption of external edits"
export VB_VIBRANIUM_IDLE_EXIT_MS=0
"$BIN" --daemon 2>"$ROOT/adopt-daemon.err" &
ADOPT_DPID=$!
ADOPT_READY=0
for _ in $(seq 1 150); do
  [[ -S "$VIBRANIUM_RUNTIME/vibranium.sock" ]] && { ADOPT_READY=1; break; }
  sleep 0.1
done
t_eq "resident daemon bound its socket" "1" "$ADOPT_READY"
if [[ $ADOPT_READY -eq 1 ]]; then
  REV_BEFORE_ADOPT="$(python3 -c "import json;print(json.load(open('$VIBRANIUM_RUNTIME/pub/manifest.json'))['revision'])")"
  printf '{"options":{"RECORDING_FPS":61}}\n' > "$SETTINGS"
  HAND_SHA="$(sha256sum "$SETTINGS" | cut -d' ' -f1)"
  ADOPTED=0
  for _ in $(seq 1 150); do
    V="$(python3 -c "import json;print(json.load(open('$VIBRANIUM_RUNTIME/pub/settings.pub.json'))['values'].get('RECORDING_FPS'))" 2>/dev/null || echo MISSING)"
    R="$(python3 -c "import json;print(json.load(open('$VIBRANIUM_RUNTIME/pub/manifest.json'))['revision'])" 2>/dev/null || echo 0)"
    if [[ "$V" == "61" && "$R" -gt "$REV_BEFORE_ADOPT" ]]; then ADOPTED=1; break; fi
    sleep 0.2
  done
  t_eq "hand edit adopted as a new revision" "1" "$ADOPTED"
  t_eq "adoption did not write back the settings file" "$HAND_SHA" "$(sha256sum "$SETTINGS" | cut -d' ' -f1)"
  REV_ADOPTED="$(python3 -c "import json;print(json.load(open('$VIBRANIUM_RUNTIME/pub/manifest.json'))['revision'])")"
  printf '{ broken\n' > "$SETTINGS"
  FAULTED=0
  for _ in $(seq 1 150); do
    F="$(python3 -c "import json;print(json.load(open('$VIBRANIUM_RUNTIME/pub/settings.pub.json')).get('fault',''))" 2>/dev/null || echo MISSING)"
    V="$(python3 -c "import json;print(json.load(open('$VIBRANIUM_RUNTIME/pub/settings.pub.json'))['values'].get('RECORDING_FPS'))" 2>/dev/null || echo MISSING)"
    R="$(python3 -c "import json;print(json.load(open('$VIBRANIUM_RUNTIME/pub/manifest.json'))['revision'])" 2>/dev/null || echo 0)"
    if [[ "$F" == "malformed" && "$V" == "61" && "$R" == "$REV_ADOPTED" ]]; then FAULTED=1; break; fi
    sleep 0.2
  done
  t_eq "malformed hand edit faults last-good at the same revision" "1" "$FAULTED"
fi
kill "$ADOPT_DPID" 2>/dev/null || true
wait "$ADOPT_DPID" 2>/dev/null || true
unset VB_VIBRANIUM_IDLE_EXIT_MS
printf '{}\n' > "$SETTINGS"

t_section "fresh-state theme commit (missing state dir)"
FRESH_OUT="$(printf '{"folder":"testtheme","source":"official"}' | env VIBRANIUM_STATE="$ROOT/fresh-missing-state" VIBRANIUM_RUNTIME="$ROOT/fresh-run/vibranium" VB_VIBRANIUM_HOME="$VBHOME" VB_VIBRANIUM_CATALOG="$VIBRANIUM_DIR/shell/common/settings/catalog.jsonc" VB_VIBRANIUM_SETTINGS_LIB_DIR="$VIBRANIUM_DIR/shell/common/settings" "$BIN" --json theme commit 2>"$ROOT/fresh-theme.err")"
FRESH_RC=$?
t_eq "fresh-state theme commit exit code" "0" "$FRESH_RC"
printf '%s' "$FRESH_OUT" | python3 -c "
import json,sys
d=json.load(sys.stdin)
assert d['ok'] is True and d['result']['generation']=='1-testtheme', d
print('OK')
" 2>"$ROOT/fresh-theme.json-err.txt"
if [[ $? -eq 0 ]]; then
  t_ok "fresh-state theme commit seals generation 1" "$FRESH_OUT"
else
  t_no "fresh-state theme commit seals generation 1" "$FRESH_OUT ($(cat "$ROOT/fresh-theme.json-err.txt" | tail -1))"
fi

t_summary
