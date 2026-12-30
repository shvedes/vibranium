#!/bin/bash
# adoption smoke: seed vibranium publications in a scratch dir,
# then drive the real QS singletons offscreen against them
# (AdoptionProbe.qml) and assert adoption per singleton.
#
# Seeding uses the daemon binary when one is available (in-tree build
# at src/services/vibranium/build/bin/vibranium, else $VIBRANIUM_BIN,
# else PATH): theme commit on a copied fixture theme, hypr set, misc
# cursor set, wallpaper set + hide. With no binary, the same
# publication files are written directly, so the client adoption paths
# still smoke. Either way every path is scratch: the real user daemon,
# socket and settings are never touched, and only PIDs this script
# spawned (resident daemon, private bus, qs probe) are killed.
#
# Usage: run-adoption.sh [path-to-vibranium]
# Env: ADOPTION_WORKDIR (default: a fresh dir under TMPDIR),
# ADOPTION_KEEP=1 to keep the workdir (default: removed on exit
# unless the run fails, in which case it is kept and named).

set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../../../.." && pwd)"
PROBE="$SCRIPT_DIR/AdoptionProbe.qml"
FIXTURE_THEME="$REPO_ROOT/themes/onedark-ember"
HYPR_KEY="hypr.general.gaps_out"
HYPR_VAL=12
THEME_NAME="testtheme"
HIDDEN_BASE="03-onedark-ember-bg.png"
SET_BASE="02-onedark-ember-bg.png"

BIN="${1:-${VIBRANIUM_BIN:-${VIBRANIUM_DAEMON_BACKEND:-}}}"
if [[ -z "$BIN" ]]; then
  for _cand in "$REPO_ROOT/src/services/vibranium/build/bin/vibranium" \
    "$(command -v vibranium 2> /dev/null || true)"; do
    if [[ -n "$_cand" && -x "$_cand" ]]; then
      BIN="$_cand"
      break
    fi
  done
fi

if ! command -v qs > /dev/null 2>&1; then
  printf 'run-adoption: qs not on PATH\n' >&2
  exit 2
fi
if [[ ! -d $FIXTURE_THEME ]]; then
  printf 'run-adoption: fixture theme missing at %s\n' "$FIXTURE_THEME" >&2
  exit 2
fi

WORK="${ADOPTION_WORKDIR:-$(mktemp -d "${TMPDIR:-/tmp}/vb-adopt.XXXXXX")}"
mkdir -p "$WORK/config/vibranium/themes" "$WORK/config/hypr/hyprland.conf.d" \
  "$WORK/state" "$WORK/run/vibranium/pub" "$WORK/cache" "$WORK/data" "$WORK/home"
printf '{}\n' > "$WORK/config/vibranium/settings.json"
for f in look-and-feel.lua input.lua; do
  cp "$REPO_ROOT/default/hypr/$f" "$WORK/config/hypr/hyprland.conf.d/$f"
done
cp -a "$FIXTURE_THEME" "$WORK/config/vibranium/themes/$THEME_NAME"

export HOME="$WORK/home"
export XDG_CONFIG_HOME="$WORK/config"
export XDG_CACHE_HOME="$WORK/cache"
export XDG_DATA_HOME="$WORK/data"
export XDG_RUNTIME_DIR="$WORK/run"
export VIBRANIUM_RUNTIME="$WORK/run/vibranium"
export VIBRANIUM_STATE="$WORK/state"
export VIBRANIUM="${VIBRANIUM:-$REPO_ROOT}"
# The seed daemon is the in-tree build: its executable generation root has
# only the staged shell assets, not the full checkout themes/templates. Point
# the asset override at the checkout so commits use the real theme/default
# data (and never the host's installed generation).
export VB_VIBRANIUM_HOME="$REPO_ROOT"
export QT_QPA_PLATFORM=offscreen
unset WAYLAND_DISPLAY

DAEMON_PID=""
DBUS_PID=""
OVERALL=0
KEPT=""

cleanup() {
  if [[ -n "$DAEMON_PID" ]]; then
    kill "$DAEMON_PID" 2> /dev/null || true
    wait "$DAEMON_PID" 2> /dev/null || true
  fi
  if [[ -n "$DBUS_PID" ]]; then
    kill "$DBUS_PID" 2> /dev/null || true
    wait "$DBUS_PID" 2> /dev/null || true
  fi
  if [[ $OVERALL -ne 0 || ${ADOPTION_KEEP:-0} == 1 ]]; then
    printf 'run-adoption: workdir kept at %s\n' "$WORK" >&2
  else
    # Sealed theme generations are 0555/0444; make the scratch tree
    # deletable first.
    chmod -R u+w "$WORK" 2> /dev/null || true
    rm -rf "$WORK"
  fi
}
trap cleanup EXIT

note() { printf 'run-adoption: %s\n' "$*"; }
fail() { printf 'run-adoption: FAIL: %s\n' "$*" >&2; OVERALL=1; }

# --- daemon-side shape samples (informational; exact for the report) ---
seed_with_daemon() {
  local bin="$1"
  note "seeding with daemon binary: $bin"
  "$bin" env ensure < /dev/null > "$WORK/seed-env.log" 2>&1 || true

  # Cursor pair: take the first discovered pair so the seed does not
  # depend on which icon themes the host carries.
  local cursor_json theme size
  cursor_json="$("$bin" --json cursor get 2> "$WORK/seed-cursor.log" || true)"
  read -r EXP_CURSOR_THEME EXP_CURSOR_SIZE <<EOF
$(printf '%s' "$cursor_json" | python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
except Exception:
    print("Adwaita 24"); sys.exit(0)
pairs = ((d.get("result") or {}).get("cursorPairs")) or []
if pairs:
    p = pairs[0]
    sizes = p.get("sizes") or [24]
    print(p.get("folder") or "Adwaita", sizes[len(sizes) // 2])
else:
    print("Adwaita 24")
')
EOF
  printf '%s' "$cursor_json" > "$WORK/shape-misc-cursor-get.json"

  printf '%s' "{\"folder\":\"$THEME_NAME\",\"source\":\"user\",\"isLight\":false,\"forceTemplates\":[],\"expectedRevision\":0}" \
    | "$bin" theme commit > "$WORK/seed-theme.log" 2>&1 \
    || fail "theme commit failed (see $WORK/seed-theme.log)"

  # purge-theme shape sample, right after the commit's auto-pick: it
  # removes the pointer it finds, so it must run before the wallpaper
  # set/hide seeding below re-creates pointer and hidden entries.
  local purge_out purge_rc
  purge_out="$("$bin" wallpaper purge-theme "$THEME_NAME" 2>&1)"; purge_rc=$?
  printf 'run-adoption: shape wallpaper-purge-theme (rc=%s): %s\n' "$purge_rc" "$purge_out"

  printf '%s' "{\"expectedRevision\":0,\"ops\":[{\"op\":\"set\",\"key\":\"$HYPR_KEY\",\"value\":$HYPR_VAL}]}" \
    | "$bin" hypr set > "$WORK/seed-hypr.log" 2>&1 \
    || fail "hypr set failed (see $WORK/seed-hypr.log)"

  printf '%s' "{\"theme\":\"$EXP_CURSOR_THEME\",\"size\":$EXP_CURSOR_SIZE}" \
    | "$bin" cursor set > "$WORK/seed-cursor-set.log" 2>&1 \
    || fail "cursor set failed (see $WORK/seed-cursor-set.log)"

  # Font scan through the provider verb, then a resident pass so the
  # scanned faces reach the publication: a one-shot font get scans in
  # its own process and publishes nothing, while a resident daemon
  # keeps the scan and the next commit publishes it.
  "$bin" --json font get > "$WORK/shape-misc-font-get.json" 2>&1 || true
  python3 - "$WORK/shape-misc-font-get.json" <<'PYEOF'
import json, sys
try:
    d = json.load(open(sys.argv[1]))
    fonts = ((d.get("result") or {}).get("fonts")) or []
except Exception:
    fonts = []
kinds = set(type(f).__name__ for f in fonts)
sample = fonts[:2]
print(f"run-adoption: shape misc-font-get: n={len(fonts)} entry-types={sorted(kinds)} sample={json.dumps(sample)}")
PYEOF

seed_resident_fonts
  local wp="$WORK/state/theme/backgrounds/$SET_BASE"
  if [[ -f $wp ]]; then
    "$bin" wallpaper set "$wp" > "$WORK/seed-wallpaper-set.log" 2>&1 \
      || fail "wallpaper set failed (see $WORK/seed-wallpaper-set.log)"
  else
    fail "theme commit produced no generation backgrounds at $wp"
  fi
  "$bin" wallpaper hide "$THEME_NAME/$HIDDEN_BASE" > "$WORK/seed-wallpaper-hide.log" 2>&1 \
    || fail "wallpaper hide failed (see $WORK/seed-wallpaper-hide.log)"

  printf 'run-adoption: shape theme-list: %s\n' \
    "$("$bin" theme list 2> /dev/null | head -c 400)"
  EXP_WALLPAPER_CURRENT="$wp"
}

# Publish scanned fonts through a short-lived resident daemon on the
# scratch env (private bus, own socket). Best effort: if the daemon
# build does not publish fonts on commits, the probe asserts the
# client's fonts equal the publication's (possibly empty) list and the
# summary line below records the deviation.
seed_resident_fonts() {
  local fonts_len
  fonts_len="$(pub_fonts_len)"
  [[ $fonts_len -gt 0 ]] && return 0
  [[ -n ${EXP_CURSOR_THEME:-} ]] || return 0
  if command -v dbus-daemon > /dev/null 2>&1; then
    _bus_out="$(dbus-daemon --session --fork --print-address --print-pid 2> /dev/null || true)"
    DBUS_SESSION_BUS_ADDRESS="$(printf '%s\n' "$_bus_out" | sed -n '1p')"
    DBUS_PID="$(printf '%s\n' "$_bus_out" | sed -n '2p')"
    export DBUS_SESSION_BUS_ADDRESS
  fi
  note "publishing fonts via a resident daemon pass"
  "$BIN" --daemon > "$WORK/daemon.log" 2>&1 &
  DAEMON_PID=$!
  local sock="$WORK/run/vibranium/vibranium.sock"
  for _ in $(seq 1 100); do
    [[ -S $sock ]] && break
    kill -0 "$DAEMON_PID" 2> /dev/null || break
    sleep 0.1
  done
  if [[ -S $sock ]]; then
    "$BIN" font get > /dev/null 2>&1 || true
    printf '%s' "{\"theme\":\"$EXP_CURSOR_THEME\",\"size\":$EXP_CURSOR_SIZE}" \
      | "$BIN" cursor set > "$WORK/seed-cursor-set2.log" 2>&1 || true
  else
    note "resident daemon socket never appeared (see $WORK/daemon.log); continuing"
  fi
  kill "$DAEMON_PID" 2> /dev/null || true
  wait "$DAEMON_PID" 2> /dev/null || true
  DAEMON_PID=""
  if [[ -n ${DBUS_PID:-} ]]; then
    kill "$DBUS_PID" 2> /dev/null || true
    wait "$DBUS_PID" 2> /dev/null || true
    DBUS_PID=""
  fi
  fonts_len="$(pub_fonts_len)"
  if [[ $fonts_len -gt 0 ]]; then
    note "publication fonts: $fonts_len entries after resident pass"
  else
    note "publication fonts still empty after resident pass (daemon deviation; probe asserts consistency with the publication)"
  fi
}

pub_fonts_len() {
  python3 - "$WORK/run/vibranium/pub/misc.pub.json" <<'PYEOF' 2> /dev/null || printf '0'
import json, sys
try:
    d = json.load(open(sys.argv[1]))
    print(len(d.get("fonts") or []))
except Exception:
    print(0)
PYEOF
}

seed_by_hand() {
  note "no daemon binary; writing publication files directly"
  EXP_CURSOR_THEME="Adwaita"
  EXP_CURSOR_SIZE=24
  EXP_WALLPAPER_CURRENT="$WORK/state/theme/backgrounds/$SET_BASE"
  local epoch="adoption-fixture-epoch"
  python3 - "$WORK/run/vibranium/pub" "$epoch" "$HYPR_KEY" "$HYPR_VAL" \
    "$EXP_CURSOR_THEME" "$EXP_CURSOR_SIZE" "$EXP_WALLPAPER_CURRENT" \
    "$THEME_NAME" "$HIDDEN_BASE" <<'PYEOF'
import json, os, sys
pub, epoch, hkey, hval, ctheme, csize, wpcurrent, theme, hbase = sys.argv[1:10]
hval = int(hval); csize = int(csize)
rev = 7
def put(name, body):
    body = dict(body); body["revision"] = rev; body["epoch"] = epoch
    with open(os.path.join(pub, name), "w") as f:
        json.dump(body, f, indent=2, sort_keys=True)
put("settings.pub.json", {"values": {}, "raw": {}, "fault": ""})
put("hypr.pub.json", {"desired": {hkey: hval}, "observed": {}, "observedRevision": 0, "instance": ""})
put("misc.pub.json", {
    "cursor": {"theme": ctheme, "size": csize, "source": "fixture"},
    "cursorPairs": [{"folder": ctheme, "display": ctheme, "sizes": [24, 32]}],
    "fonts": [
        {"family": "DejaVu Sans Mono", "style": "Regular", "spacing": 100},
        {"family": "Liberation Mono", "style": "Regular", "spacing": 100},
    ],
    "font": {"family": "Sans", "raw": "Sans 11", "pointSize": 11, "rank": 99, "source": "default"},
    "fault": "",
})
put("theme.pub.json", {"folder": theme, "generation": "7-" + theme, "isLight": False, "fault": ""})
put("wallpaper.pub.json", {
    "theme": theme, "current": wpcurrent,
    "inventory": ["01-onedark-ember-bg.png", "02-onedark-ember-bg.png"],
    "hidden": [theme + "/" + hbase], "fault": "",
})
with open(os.path.join(pub, "manifest.json"), "w") as f:
    json.dump({"revision": rev, "epoch": epoch, "files": {}}, f, indent=2, sort_keys=True)
PYEOF
}

EXP_CURSOR_THEME=""
EXP_CURSOR_SIZE=0
EXP_WALLPAPER_CURRENT=""
if [[ -n "$BIN" && -x "$BIN" ]]; then
  seed_with_daemon "$BIN"
else
  seed_by_hand
fi

FONTS_LEN="$(pub_fonts_len)"
if [[ ! -f $WORK/run/vibranium/pub/manifest.json ]]; then
  printf 'run-adoption: no manifest seeded under %s/run/pub\n' "$WORK" >&2
  exit 2
fi
note "seeded revision=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["revision"])' "$WORK/run/vibranium/pub/manifest.json" 2> /dev/null || echo '?') fonts-in-pub=$FONTS_LEN cursor=$EXP_CURSOR_THEME/$EXP_CURSOR_SIZE wallpaper=$EXP_WALLPAPER_CURRENT"

# --- mirror the shell tree, stubbing only WallpaperView.qml ---
# WallpaperView reaches a PanelWindow (LayerSurface), which has no
# backend under QT_QPA_PLATFORM=offscreen, so the real view type cannot
# load headlessly (the construction suite records the same fact). The
# adoption logic under test lives in the Wallpaper singleton itself;
# the mirror replaces just the view file with a bare Item. Every other
# file is the real tree, symlinked read-only into the scratch mirror.
CFG="$WORK/cfg"
mkdir -p "$CFG/features/wallpaper"
for entry in "$REPO_ROOT"/shell/*; do
  name="$(basename "$entry")"
  [[ $name == features ]] || ln -s "$entry" "$CFG/$name"
done
for entry in "$REPO_ROOT"/shell/features/*; do
  name="$(basename "$entry")"
  [[ $name == wallpaper ]] || ln -s "$entry" "$CFG/features/$name"
done
for entry in "$REPO_ROOT"/shell/features/wallpaper/*; do
  name="$(basename "$entry")"
  [[ $name == WallpaperView.qml ]] || ln -s "$entry" "$CFG/features/wallpaper/$name"
done
printf 'import QtQuick\nItem {\n  required property var screen\n}\n' \
  > "$CFG/features/wallpaper/WallpaperView.qml"
cp "$PROBE" "$CFG/__probe.qml"

# --- inner offscreen qs run ---
# The clients invoke `vibranium` by bare name, so pin the probe's PATH
# to the binary that seeded the publications (a stale installed build
# on the host PATH would otherwise reconcile against the scratch
# pubs). With no binary (hand-seeded pubs), use a minimal PATH with no
# vibranium at all: the clients' daemon children then settle through
# their watchdogs and publish nothing.
QS_BIN="$(command -v qs)"
if [[ -n "$BIN" && -x "$BIN" ]]; then
  PROBE_PATH="$(dirname "$BIN"):/usr/bin:/bin"
else
  mkdir -p "$WORK/bin"
  PROBE_PATH="$WORK/bin:/usr/bin:/bin"
fi
note "running adoption probe offscreen (log: $WORK/probe.log)"
env -u DBUS_SESSION_BUS_ADDRESS \
  PATH="$PROBE_PATH" \
  ADOPT_HYPR_KEY="$HYPR_KEY" ADOPT_HYPR_VAL="$HYPR_VAL" \
  ADOPT_CURSOR_THEME="$EXP_CURSOR_THEME" ADOPT_CURSOR_SIZE="$EXP_CURSOR_SIZE" \
  ADOPT_HIDDEN_THEME="$THEME_NAME" ADOPT_HIDDEN_BASE="$HIDDEN_BASE" \
  ADOPT_WALLPAPER_CURRENT="$EXP_WALLPAPER_CURRENT" ADOPT_FONTS_LEN="$FONTS_LEN" \
  ADOPT_PUBDIR="$WORK/run/vibranium/pub" \
  timeout 90 "$QS_BIN" --no-color -p "$CFG/__probe.qml" > "$WORK/probe.log" 2>&1 || true

kv() {
  # Last ##KV## value for $1 (qs prefixes records with " DEBUG qml: ").
  awk -v k="$1" '
    { for (i = 1; i < NF; i++) if ($i == "##KV##") { split($(i + 1), a, "="); if (a[1] == k) { v = substr($(i + 1), length(k) + 2); break } } }
    END { if (v != "") print v }' "$WORK/probe.log"
}

expect_true() {
  local key="$1" label="$2" got
  got="$(kv "$key")"
  if [[ $got == true ]]; then
    printf 'run-adoption: ok %s=%s\n' "$label" "$got"
  else
    fail "$label ($key=${got:-missing}, want true)"
    sed -n '1,60p' "$WORK/probe.log" >&2
  fi
}

expect_true touch.ok "probe constructed all five singletons"
expect_true hypr.pubMode "hypr publication adopted"
expect_true hypr.desiredAdopted "hypr desired value adopted ($HYPR_KEY=$HYPR_VAL)"
expect_true misc.pubMode "misc publication adopted"
expect_true misc.cursorAdopted "misc effective cursor pair adopted ($EXP_CURSOR_THEME/$EXP_CURSOR_SIZE)"
expect_true misc.fontsAdopted "misc fonts list adopted (publication length $FONTS_LEN)"
expect_true font.pubSeen "SystemFont saw the manifest"
expect_true hidden.pubMode "wallpaper publication adopted (hidden store)"
expect_true hidden.adopted "hidden list adopted ($THEME_NAME/$HIDDEN_BASE)"
expect_true wallpaper.pubMode "wallpaper publication adopted"
expect_true wallpaper.currentMatches "wallpaper current adopted"
expect_true torn.hyprRejected "torn hypr publication rejected"
expect_true torn.miscRejected "torn misc publication rejected"
expect_true torn.wallpaperRejected "torn wallpaper publication rejected"
expect_true torn.hiddenRejected "torn hidden list rejected"
expect_true observed.bound "hypr observed binding (observedRevision==revision)"
expect_true observedStale.desiredWins "hypr stale observation rejected (desired wins)"

pairs="$(kv misc.pairs)"
if [[ ${pairs:-0} -ge 1 ]]; then
  printf 'run-adoption: ok misc.pairs=%s\n' "$pairs"
else
  fail "misc cursor pairs present (pairs=${pairs:-missing})"
fi
printf 'run-adoption: hypr.value=%s misc.fontsLen=%s wallpaper.current=%s\n' \
  "$(kv hypr.value)" "$(kv misc.fontsLen)" "$(kv wallpaper.current)"

if ! grep -q '##DONE##' "$WORK/probe.log"; then
  fail "probe reached ##DONE##"
  sed -n '1,60p' "$WORK/probe.log" >&2
fi

if [[ $OVERALL -eq 0 ]]; then
  note "PASS (all singletons adopted; torn rejected; observed binding verified)"
else
  note "FAIL (see lines above; probe log kept with the workdir)"
fi
exit "$OVERALL"
