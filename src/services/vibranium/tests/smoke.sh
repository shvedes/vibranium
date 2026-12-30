#!/bin/sh
# Component smoke test (`make test`): help shape, settings round trip
# and conflict through the real catalog, cursor scan/set/adjust,
# shadow isolation, resident daemon over socket + D-Bus, live icon-dir
# adoption, manifest verification and hook absence. Everything runs in
# a scratch HOME/runtime/state tree on a private session bus.
set -u

BIN=${1:?usage: smoke.sh <vibranium-binary>}
REPO=$(cd "$(dirname "$0")/../../../.." && pwd)
WORK=$(mktemp -d "${TMPDIR:-/tmp}/vibranium-smoke.XXXXXX")
export HOME="$WORK/home"
export XDG_DATA_HOME="$HOME/.local/share"
export VB_VIBRANIUM_HOME="$REPO"
export VIBRANIUM_RUNTIME="$WORK/run/vibranium"
export VIBRANIUM_STATE="$WORK/state"
export XDG_CONFIG_HOME="$WORK/config"
export XDG_RUNTIME_DIR="$WORK/run"
mkdir -p "$HOME/.local/share/icons" "$WORK/run" "$WORK/state" "$WORK/config/vibranium"

PASS=0
FAIL=0
ok() { PASS=$((PASS + 1)); echo "ok - $1"; }
not_ok() { FAIL=$((FAIL + 1)); echo "NOT OK - $1"; }
eq() { # eq <label> <want> <got>
    if [ "$2" = "$3" ]; then ok "$1"; else not_ok "$1 (want [$2] got [$3])"; fi
}
contains() { # contains <label> <haystack> <needle>
    case "$2" in *"$3"*) ok "$1" ;; *) not_ok "$1 (missing [$3] in: $2)" ;; esac
}
not_contains() { # not_contains <label> <haystack> <needle>
    case "$2" in *"$3"*) not_ok "$1 (unexpected [$3] in: $2)" ;; *) ok "$1" ;; esac
}

make_xcur() { # make_xcur <path> <size>...  (first sizes become TOC entries)
    python3 - "$1" "$@" <<'PY'
import struct, sys
path, sizes = sys.argv[1], [int(s) for s in sys.argv[3:]]
out = struct.pack("<4sIII", b"Xcur", 0, 16, len(sizes))
for s in sizes:
    out += struct.pack("<III", 0xFFFD0002, s, 16 + 12 * len(sizes))
open(path, "wb").write(out)
PY
}

make_theme() { # make_theme <name> <size>...
    name=$1; shift
    mkdir -p "$XDG_DATA_HOME/icons/$name/cursors"
    make_xcur "$XDG_DATA_HOME/icons/$name/cursors/default" "$@"
}

make_theme TestTheme 24 48
make_theme OtherTheme 32 48

SETTINGS="$WORK/config/vibranium/settings.json"
RUN="$VIBRANIUM_RUNTIME"

# -- help / version (coreutils shape) ------------------------------------
out=$("$BIN" --help); rc=$?
eq "--help exits 0" 0 "$rc"
contains "--help usage line" "$out" "Usage: vibranium <group> <verb> [arguments]"
contains "--help lists --daemon" "$out" "--daemon"
contains "--help lists group names only" "$out" "Groups:"
not_contains "--help has no verb synopses" "$out" "get KEY|dump"
want_help=$(cat <<'EOF'
Usage: vibranium <group> <verb> [arguments]
       vibranium --daemon [--shadow]
       vibranium --help

Vibranium daemon & client.

Groups:
  settings   Read and change Vibranium settings
  env        Ensure or re-render settings.env
  daemon     Daemon lifeness actions
  cursor     Set cursor theme and size
  font       Set fonts
  hypr       Read and change Hyprland options
  theme      Get and set themes
  wallpaper  Get and set wallpapers

Try 'vibranium <group> --help' for a group's commands and options.

Options:
  -h, --help        Show this help and exit
  -j, --json        Emit the JSON reply instead of human-readable text
      --version     Print version and exit
      --daemon      Run the resident daemon
      --shadow      Use the pub-shadow sandbox tree, never durable files
EOF
)
eq "--help is verbatim" "$want_help" "$out"
out=$("$BIN" settings --help); rc=$?
eq "group --help exits 0" 0 "$rc"
contains "group --help Commands section" "$out" "Commands:"
contains "group --help verbs" "$out" "get KEY"
out=$("$BIN" cursor --help); rc=$?
eq "cursor --help exits 0" 0 "$rc"
contains "cursor --help Commands section" "$out" "Commands:"
contains "cursor --help verbs" "$out" "get [--rescan]"
out=$("$BIN" font --help); rc=$?
eq "font --help exits 0" 0 "$rc"
contains "font --help verbs" "$out" "observe"
"$BIN" misc --help >/dev/null 2>$WORK/err.txt; rc=$?
eq "misc group is gone" 2 "$rc"
contains "misc group error is human" "$(cat $WORK/err.txt)" "unknown group or verb"
rm -f $WORK/err.txt
help_width_ok() { # help_width_ok <label> <help args...>
    label=$1; shift
    "$BIN" "$@" >"$WORK/help.txt" 2>/dev/null
    longest=$(awk '{ if (length > m) m = length } END { print m + 0 }' "$WORK/help.txt")
    if [ "$longest" -le 80 ]; then ok "$label"; else not_ok "$label (longest line $longest)"; fi
}
help_width_ok "top help lines within 80 cols" --help
help_width_ok "settings help lines within 80 cols" settings --help
help_width_ok "env help lines within 80 cols" env --help
help_width_ok "daemon help lines within 80 cols" daemon --help
help_width_ok "cursor help lines within 80 cols" cursor --help
help_width_ok "font help lines within 80 cols" font --help
help_width_ok "hypr help lines within 80 cols" hypr --help
help_width_ok "theme help lines within 80 cols" theme --help
help_width_ok "wallpaper help lines within 80 cols" wallpaper --help
eq "--version" "vibranium 1.0" "$("$BIN" --version)"
"$BIN" --bogus >/dev/null 2>$WORK/err.txt; rc=$?
eq "unknown option exits 2" 2 "$rc"
contains "unknown option message" "$(cat $WORK/err.txt)" "unrecognized option '--bogus'"
rm -f $WORK/err.txt
bare_out=$("$BIN" 2>$WORK/err.txt); rc=$?
eq "bare invocation exits 0" 0 "$rc"
eq "bare invocation prints the top-level help" "$("$BIN" --help)" "$bare_out"
eq "bare invocation leaves stderr empty" "" "$(cat $WORK/err.txt)"
rm -f $WORK/err.txt
for grp in settings env daemon cursor font hypr theme wallpaper; do
    eq "bare $grp prints its group help" "$("$BIN" $grp --help)" "$("$BIN" $grp)"
done

# -- settings one-shot round trip + conflict ------------------------------
out=$(printf '7' | "$BIN" --json settings set BRIGHTNESS_STEP); rc=$?
eq "settings set exits 0" 0 "$rc"
contains "settings set ok" "$out" '"ok":true'
out=$("$BIN" --json settings get BRIGHTNESS_STEP)
eq "settings get returns written value" 7 "$(printf '%s' "$out" | jq -r .result.value)"
rev=$(printf '%s' "$out" | jq -r .revision)
stale=999999  # 0 would mean "unconditional"; a wrong nonzero revision conflicts
out=$(printf '{"expectedRevision":%s,"ops":[{"op":"set","key":"BRIGHTNESS_STEP","value":3}]}' "$stale" \
    | "$BIN" --json settings transact); rc=$?
eq "stale transact exits 3" 3 "$rc"
contains "stale transact is conflict" "$out" '"code":"conflict"'
printf 'true' | "$BIN" --json settings set shell.idle.enabled >/dev/null
"$BIN" --json settings toggle shell.idle.enabled >/dev/null
out=$("$BIN" --json settings get shell.idle.enabled)
eq "toggle flips bool" false "$(printf '%s' "$out" | jq -r .result.value)"

# -- cursor: scan, set, adjust, validation ---------------------------
out=$("$BIN" --json cursor get --rescan); rc=$?
eq "cursor get exits 0" 0 "$rc"
contains "cursor get sees TestTheme" "$out" '"folder":"TestTheme"'
contains "cursor get sizes" "$out" '"sizes":[24,48]'
eq "cursor fallback theme" Adwaita "$(printf '%s' "$out" | jq -r .result.cursor.theme)"
printf '{"theme":"TestTheme","size":24}' | "$BIN" --json cursor set >/dev/null; rc=$?
eq "cursor set exits 0" 0 "$rc"
eq "durable cursor theme written" TestTheme "$(jq -r .misc.cursor.theme "$SETTINGS")"
eq "durable cursor size written" 24 "$(jq -r .misc.cursor.size "$SETTINGS")"
out=$(printf '{"theme":"OtherTheme"}' | "$BIN" --json cursor set)
eq "theme-only set adjusts flag" true "$(printf '%s' "$out" | jq -r .result.adjusted)"
eq "theme-only set nearest size" 32 "$(printf '%s' "$out" | jq -r .result.cursor.size)"
out=$(printf '{"theme":"NoSuchTheme","size":24}' | "$BIN" --json cursor set); rc=$?
eq "unknown theme exits 2" 2 "$rc"
contains "unknown theme invalid" "$out" '"code":"invalid"'

out=$(printf 'fast' | "$BIN" --json settings set RECORDING_FPS); rc=$?
eq "catalog validation exits 2" 2 "$rc"
eq "invalid names the key" RECORDING_FPS "$(printf '%s' "$out" | jq -r .key)"

# -- human-first output (JSON only with --json) ----------------------------
human_out=$("$BIN" settings get BRIGHTNESS_STEP)
eq "human get prints the bare value" 7 "$human_out"
"$BIN" settings get no.such.key >/dev/null 2>$WORK/err.txt; rc=$?
eq "human error exits 2" 2 "$rc"
contains "human error goes to stderr" "$(cat $WORK/err.txt)" "unknown option 'no.such.key'"
rm -f $WORK/err.txt
human_out=$("$BIN" cursor get)
contains "human cursor get names the pair" "$human_out" "OtherTheme 32"
not_contains "human cursor get is not JSON" "$human_out" '"folder"'
out=$("$BIN" --json hypr get animations.enabled); rc=$?
eq "hypr get accepts the lua-path key" 0 "$rc"
eq "hypr get canonicalizes the key" "hypr.animations.enabled" "$(printf '%s' "$out" | jq -r .result.key)"
"$BIN" hypr get animations.bogus >/dev/null 2>$WORK/err.txt; rc=$?
eq "hypr get unknown short key exits 2" 2 "$rc"
contains "hypr get unknown short key is human" "$(cat $WORK/err.txt)" "unknown option 'animations.bogus'"
rm -f $WORK/err.txt

# -- animations switch writes the desktop reduced-motion settings -----------
mkdir -p "$XDG_CONFIG_HOME/hypr/hyprland.conf.d"
cat >"$XDG_CONFIG_HOME/hypr/hyprland.conf.d/look-and-feel.lua" <<'LUA'
hl.config({
  animations = {
    enabled = true,
  },
})
LUA
out=$(printf '{"op":"set","key":"hypr.animations.enabled","value":false}' | "$BIN" --json hypr set); rc=$?
eq "hypr animations off exits 0" 0 "$rc"
contains "hypr animations off disables GTK3 animations" "$(cat "$XDG_CONFIG_HOME/gtk-3.0/settings.ini")" "gtk-enable-animations=0"
contains "hypr animations off sets GTK4 reduced motion" "$(cat "$XDG_CONFIG_HOME/gtk-4.0/settings.ini")" "gtk-interface-reduced-motion=reduce"
contains "hypr animations off sets KDE instant speed" "$(cat "$XDG_CONFIG_HOME/kdeglobals")" "AnimationDurationFactor=0"
printf '{"op":"set","key":"hypr.animations.enabled","value":true}' | "$BIN" --json hypr set >/dev/null
contains "hypr animations on restores GTK animations" "$(cat "$XDG_CONFIG_HOME/gtk-3.0/settings.ini")" "gtk-enable-animations=1"
contains "hypr animations on restores KDE speed" "$(cat "$XDG_CONFIG_HOME/kdeglobals")" "AnimationDurationFactor=1"

# -- shadow isolation -------------------------------------------------------
settings_sha=$(sha256sum "$SETTINGS" | cut -d' ' -f1)
out=$(printf '9' | "$BIN" --json --shadow settings set BRIGHTNESS_STEP); rc=$?
eq "shadow set exits 0" 0 "$rc"
eq "shadow keeps durable settings.json" "$settings_sha" "$(sha256sum "$SETTINGS" | cut -d' ' -f1)"
eq "shadow reads its own publication" 9 "$("$BIN" --json --shadow settings get BRIGHTNESS_STEP | jq -r .result.value)"
eq "durable value unaffected" 7 "$("$BIN" --json settings get BRIGHTNESS_STEP | jq -r .result.value)"

# Installed-generation layout: no checkout env, exe and cwd outside the
# checkout -- the generation's own share/vibranium tree supplies the
# catalog.
mkdir -p "$WORK/gen/bin" "$WORK/gen/share/vibranium/shell/common"
cp "$BIN" "$WORK/gen/bin/vibranium"
cp -a "$REPO/shell/common/settings" "$WORK/gen/share/vibranium/shell/common/settings"
out=$(cd "$WORK" && env -u VB_VIBRANIUM_HOME -u VB_VIBRANIUM_CATALOG -u VIBRANIUM "$WORK/gen/bin/vibranium" --json settings get BRIGHTNESS_STEP)
eq "generation asset fallback finds the catalog" 7 "$(printf '%s' "$out" | jq -r .result.value)"

# -- release binary carries no test hooks -----------------------------------
hooks=$(strings "$BIN" | grep -cE 'VB_TEST_|CRASH_AT|after-pub1|before-manifest')
eq "no hook strings in the release binary" 0 "$hooks"

# -- manifest integrity ----------------------------------------------------
python3 - "$RUN/pub" <<'PY'
import hashlib, json, os, sys
pub = sys.argv[1]
manifest = json.load(open(os.path.join(pub, "manifest.json")))
for name, want in manifest["files"].items():
    got = hashlib.sha256(open(os.path.join(pub, name), "rb").read()).hexdigest()
    assert got == want, f"{name}: {got} != {want}"
    body = json.load(open(os.path.join(pub, name)))
    assert body["revision"] == manifest["revision"], name
print("manifest ok")
PY
rc=$?
eq "publication manifest verifies" 0 "$rc"

# -- hypr file editor (one-line contract) -----------------------------------
cat >"$WORK/edit.lua" <<'EOF'
hl.config({
  general = {
    border_size = 2,
  },
})
EOF
ln -s "$WORK/edit.lua" "$WORK/edit-link.lua"
out=$("$BIN" hypr edit get general:border_size "$WORK/edit.lua"); rc=$?
eq "edit get exits 0" 0 "$rc"
eq "edit get prints the value" 2 "$out"
out=$("$BIN" hypr edit set general:border_size 7 "$WORK/edit-link.lua"); rc=$?
eq "edit set exits 0" 0 "$rc"
eq "edit set prints the resolved path" "$WORK/edit-link.lua" "$out"
eq "edit set wrote through the symlink" true "$([ -L "$WORK/edit-link.lua" ] && grep -q "border_size = 7" "$WORK/edit.lua" && echo true)"
out=$("$BIN" hypr edit get general:nosuch "$WORK/edit.lua" 2>/dev/null); rc=$?
eq "edit get missing option exits 1" 1 "$rc"
contains "edit get missing prints err line" "$out" "err:"
out=$("$BIN" hypr edit get general:border_size 2>/dev/null); rc=$?
eq "edit usage exits 1" 1 "$rc"
eq "edit usage line" "err: usage" "$out"
"$BIN" hypr edit -h >/dev/null 2>/dev/null; rc=$?
eq "edit help exits 0" 0 "$rc"

# -- fake Hyprland IPC: daemon self-fetch observe + reload -------------------
mkdir -p "$WORK/run/hypr/fakeinst"
printf '7' >"$WORK/fake-border"
python3 - "$WORK/run/hypr/fakeinst" "$WORK/fake-border" "$WORK/fake-reloads" "$WORK/fake-trigger" <<'PY' &
import json, os, socket, sys, threading, time
inst, border_file, reload_counter, trigger = sys.argv[1:5]
def bind(name):
    path = os.path.join(inst, name)
    try: os.unlink(path)
    except FileNotFoundError: pass
    srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    srv.bind(path); srv.listen(16); srv.settimeout(0.2)
    return srv
def serve_requests():
    srv = bind(".socket.sock")
    while True:
        try: conn, _ = srv.accept()
        except socket.timeout: continue
        except OSError: return
        try:
            cmd = conn.recv(65536).decode()
            if cmd.startswith("j/getoption "):
                ctl = cmd[12:].strip()
                if ctl == "animations.enabled":
                    reply = {"option": ctl, "bool": True, "set": True}
                elif ctl == "general.border_size":
                    try: n = int(open(border_file).read().strip())
                    except Exception: n = 7
                    reply = {"option": ctl, "int": n, "set": True}
                elif "opacity" in ctl:
                    reply = {"option": ctl, "float": 0.5, "set": True}
                else:
                    reply = {"option": ctl, "str": "fake", "set": True}
                conn.sendall(json.dumps(reply).encode())
            elif cmd.strip() == "reload":
                try: n = int(open(reload_counter).read())
                except Exception: n = 0
                open(reload_counter, "w").write(str(n + 1))
                conn.sendall(b"ok")
            else:
                conn.sendall(b"unknown command")
        except OSError:
            pass
        finally:
            conn.close()
def serve_events():
    srv = bind(".socket2.sock")
    while True:
        try: conn, _ = srv.accept()
        except socket.timeout: continue
        except OSError: return
        conn.settimeout(0.3)
        last = ""
        try:
            while True:
                try: cur = open(trigger).read().strip()
                except Exception: cur = ""
                if cur and cur != last:
                    conn.sendall(b"configreloaded>>\n")
                    last = cur
                try: conn.recv(4096)
                except socket.timeout: pass
        except OSError:
            pass
        conn.close()
threading.Thread(target=serve_requests, daemon=True).start()
threading.Thread(target=serve_events, daemon=True).start()
open(os.path.join(inst, "ready"), "w").write("ready")
while True: time.sleep(3600)
PY
FAKE_PID=$!
tries=0
while [ ! -f "$WORK/run/hypr/fakeinst/ready" ] && [ $tries -lt 50 ]; do
    sleep 0.1; tries=$((tries + 1))
done
out=$("$BIN" --json hypr observe </dev/null); rc=$?
eq "self-fetch observe exits 0" 0 "$rc"
eq "observed bool from IPC" true "$(jq -r '.observed["hypr.animations.enabled"]' "$RUN/pub/hypr.pub.json")"
eq "observed int from IPC" 7 "$(jq -r '.observed["hypr.general.border_size"]' "$RUN/pub/hypr.pub.json")"
out=$("$BIN" hypr reload); rc=$?
eq "reload verb exits 0" 0 "$rc"
eq "reload prints confirmation" "reloaded" "$out"
eq "reload reached the IPC socket" 1 "$(cat "$WORK/fake-reloads")"

# -- resident daemon: socket, D-Bus, live icon adoption --------------------
BUS_INFO=$(dbus-daemon --session --fork --print-address=1 --print-pid=1)
BUS_ADDR=$(printf '%s\n' "$BUS_INFO" | sed -n 1p)
BUS_PID=$(printf '%s\n' "$BUS_INFO" | sed -n 2p)
export DBUS_SESSION_BUS_ADDRESS="$BUS_ADDR"
cleanup() {
    [ -n "${DAEMON_PID:-}" ] && kill "$DAEMON_PID" 2>/dev/null
    [ -n "${FAKE_PID:-}" ] && kill "$FAKE_PID" 2>/dev/null
    [ -n "$BUS_PID" ] && kill "$BUS_PID" 2>/dev/null
    rm -rf "$WORK"
}
trap cleanup EXIT

rev_before=$(jq -r .revision "$RUN/pub/manifest.json")
"$BIN" --daemon >"$WORK/daemon.out" 2>"$WORK/daemon.err" &
DAEMON_PID=$!
tries=0
while [ ! -S "$RUN/vibranium.sock" ] && [ $tries -lt 50 ]; do
    sleep 0.1; tries=$((tries + 1))
done
if [ -S "$RUN/vibranium.sock" ]; then ok "daemon socket vibranium.sock exists"; else not_ok "daemon socket missing"; fi
eq "one socket in the runtime dir" 1 "$(find "$RUN" -maxdepth 1 -type s | wc -l)"
contains "daemon ready line" "$(cat "$WORK/daemon.err")" "ready"

out=$("$BIN" --json daemon ping)
eq "daemon ping pong" true "$(printf '%s' "$out" | jq -r .result.pong)"

printf '19' | "$BIN" --json settings set BRIGHTNESS_STEP >/dev/null
out=$("$BIN" --json settings get BRIGHTNESS_STEP)
eq "settings write via socket" 19 "$(printf '%s' "$out" | jq -r .result.value)"

if command -v busctl >/dev/null; then
    out=$(busctl --user get-property org.vibranium.Daemon /org/vibranium/Daemon1 \
        org.vibranium.Daemon1 Revision 2>&1); rc=$?
    eq "D-Bus Revision property readable" 0 "$rc"
    out=$(busctl --user call org.vibranium.Daemon /org/vibranium/Daemon1 \
        org.vibranium.Daemon1 Snapshot 2>&1); rc=$?
    eq "D-Bus Snapshot exits 0" 0 "$rc"
    contains "D-Bus Snapshot carries misc body" "$out" "OtherTheme"
else
    echo "skip - busctl not available"
fi

make_theme NewTheme 24
sleep 4
out=$("$BIN" --json cursor get)
contains "live-installed theme adopted" "$out" '"folder":"NewTheme"'
rev_after=$(jq -r .revision "$RUN/pub/manifest.json")
if [ "$rev_after" -gt "$rev_before" ]; then ok "live adoption bumped revision ($rev_before -> $rev_after)"; else not_ok "live adoption did not bump revision ($rev_before -> $rev_after)"; fi

printf '9' >"$WORK/fake-border"
printf '1' >"$WORK/fake-trigger"
sleep 3
eq "configreloaded event refreshed observed" 9 "$(jq -r '.observed["hypr.general.border_size"]' "$RUN/pub/hypr.pub.json")"

# -- live animation preset shelves ------------------------------------------
# The user shelf ($XDG_CONFIG_HOME/hypr/animations) does not exist when the
# daemon starts. Creating it, adding and deleting presets, and removing the
# shelf itself must republish the hypr presets without a restart.
USER_SHELF="$XDG_CONFIG_HOME/hypr/animations"
presets() { jq -c '.presets' "$RUN/pub/hypr.pub.json"; }
revision() { jq -r '.revision' "$RUN/pub/manifest.json"; }
wait_presets() { # wait_presets <jq boolean expression over .presets>
    tries=0
    while [ $tries -lt 40 ]; do
        [ "$(jq -c ".presets | $1" "$RUN/pub/hypr.pub.json")" = "true" ] && return 0
        sleep 0.1; tries=$((tries + 1))
    done
    return 1
}
if [ -e "$USER_SHELF" ]; then not_ok "scratch user animation shelf is absent at daemon start"; else ok "scratch user animation shelf is absent at daemon start"; fi
not_contains "custom preset absent before creation" "$(presets)" "zzsmoke"

rev=$(revision)
mkdir -p "$USER_SHELF"
printf -- '-- smoke preset\n' >"$USER_SHELF/zzsmoke.lua"
if wait_presets 'index("zzsmoke") != null'; then ok "shelf created after start: new preset published"; else not_ok "shelf created after start: new preset published (presets $(presets))"; fi
if [ "$(revision)" -gt "$rev" ]; then ok "shelf created after start bumped revision"; else not_ok "shelf created after start did not bump revision"; fi

printf -- '-- smoke preset\n' >"$USER_SHELF/zzsecond.lua"
if wait_presets 'index("zzsecond") != null'; then ok "preset added to the watched user shelf published"; else not_ok "preset added to the watched user shelf published (presets $(presets))"; fi

rm -f "$USER_SHELF/zzsecond.lua"
if wait_presets 'index("zzsecond") == null and index("zzsmoke") != null'; then ok "preset deleted from the user shelf unpublished"; else not_ok "preset deleted from the user shelf unpublished (presets $(presets))"; fi

rm -rf "$USER_SHELF"
if wait_presets 'index("zzsmoke") == null'; then ok "user shelf removed: its presets unpublished"; else not_ok "user shelf removed: its presets unpublished (presets $(presets))"; fi

mkdir -p "$USER_SHELF"
printf -- '-- smoke preset\n' >"$USER_SHELF/zzagain.lua"
if wait_presets 'index("zzagain") != null'; then ok "user shelf recreated after removal: preset published"; else not_ok "user shelf recreated after removal: preset published (presets $(presets))"; fi
rm -rf "$USER_SHELF"

kill "$DAEMON_PID" 2>/dev/null
wait "$DAEMON_PID" 2>/dev/null
DAEMON_PID=""

echo "smoke: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
