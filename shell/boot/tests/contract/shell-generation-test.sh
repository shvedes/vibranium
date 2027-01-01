#!/bin/bash
_HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [[ -z ${VB_REPO_ROOT:-} ]]; then
  VB_REPO_ROOT="$(cd "$_HERE"/../../../.. && pwd)"
  export VB_REPO_ROOT
fi
# Suite: static/shell-generation - the shell and the scripts it runs ship in
# the generation. vb-native stages shell/ and src/commands/vb-* into <gen>/shell and
# <gen>/scripts and writes the resolved generation path into the user unit
# drop-in. A lazily loaded component in a running shell keeps its generation
# even after the checkout changes, and a restart from the rewritten drop-in
# picks up the new generation.

source "$VB_REPO_ROOT/tests/shell/lib/lib.sh"
source "$VB_REPO_ROOT/tests/shell/lib/harness.sh"

t_init "shell-generation" "shell and scripts run from the generation; drop-in switches with current"

require_tools bash clang++ git grep make python3 qs sed timeout

TMP="$(mktemp -d "${TMPDIR:-/tmp}/vb-shell-generation.XXXXXX")"
REPO="$TMP/repo"
FAKE_HOME="$TMP/home"
FAKE_RUNTIME="$TMP/runtime/vibranium"
FAKE_BIN="$TMP/bin"
OWN_PIDS=()
cleanup() {
  local pid
  for pid in "${OWN_PIDS[@]:-}"; do
    [[ -n "$pid" ]] || continue
    kill -TERM -"$pid" 2>/dev/null || kill -TERM "$pid" 2>/dev/null || true
  done
  sleep 0.1
  for pid in "${OWN_PIDS[@]:-}"; do
    [[ -n "$pid" ]] || continue
    kill -KILL -"$pid" 2>/dev/null || kill -KILL "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
  done
  rm -rf "$TMP"
}
trap_add cleanup

mkdir -p "$REPO/src/apps/fakeapp/src" "$REPO/src/apps/fakeapp/qml" \
  "$REPO/src/build" "$REPO/src/ui-kit/Vibranium/Common/Core" \
  "$REPO/src/ui-kit/Vibranium/Host" "$REPO/src/commands" \
  "$REPO/shell" "$REPO/migrations" "$FAKE_HOME/.config" "$FAKE_HOME/.local/share" \
  "$FAKE_HOME/.local/state" "$FAKE_HOME/.cache" "$FAKE_RUNTIME" \
  "$FAKE_BIN" "$TMP/run"
chmod 700 "$TMP/run"

cp "$VIBRANIUM_DIR/src/build/component.mk" "$REPO/src/build/component.mk"
cp "$VIBRANIUM_DIR/data/system/banner.txt" "$REPO/banner.txt"
for script in vb-native vb-lib-cli vb-lib-core vb-lib-themes vb-update vb-update-migrate vb-cmd-reload vb-shell; do
  cp -a "$VIBRANIUM_DIR/src/commands/$script" "$REPO/src/commands/$script"
done

# Local vibranium-themes stand-in for the pinned checkout update.
git init -q "$TMP/themes-src"
git -C "$TMP/themes-src" config user.email themes@example.com
git -C "$TMP/themes-src" config user.name Themes
printf '1\n' > "$TMP/themes-src/THEME_FORMAT"
git -C "$TMP/themes-src" add -A
git -C "$TMP/themes-src" commit -qm themes
THEMES_PIN="$(git -C "$TMP/themes-src" rev-parse HEAD)"
mkdir -p "$REPO/packaging"
printf '%s\n' "$THEMES_PIN" > "$REPO/packaging/themes.commit"
cat > "$REPO/src/commands/vb-stage-probe" <<'EOF'
#!/bin/bash
printf 'stage-probe\n'
EOF
chmod +x "$REPO/src/commands/vb-stage-probe"

cat > "$REPO/src/apps/fakeapp/Makefile" <<'EOF'
COMPONENT_DIR := $(abspath $(dir $(lastword $(MAKEFILE_LIST))))
COMPONENT_ID := apps/fakeapp
COMPONENT_PROTOCOL := 0
COMPONENT_PROBE := 0
COMPONENT_EXECUTABLES := vb-fakeapp-app
COMPONENT_BUNDLE := fakeapp
COMPONENT_BUNDLE_QML := qml
COMPONENT_SOURCE_PATHS := .
include ../../build/component.mk

all: $(BIN_DIR)/vb-fakeapp-app
$(BIN_DIR)/vb-fakeapp-app: src/main.cpp Makefile
	@mkdir -p $(@D)
	$(CXX) -O2 -o $@ $<
EOF
cat > "$REPO/src/apps/fakeapp/src/main.cpp" <<'EOF'
#include <cstdio>
int main() { std::puts(R"({"event":"ready","protocol":0})"); return 0; }
EOF
printf 'import QtQuick\nItem {}\n' > "$REPO/src/apps/fakeapp/qml/Main.qml"
printf 'module Vibranium.Common.Core\n# vb-version 1.0\n' > "$REPO/src/ui-kit/Vibranium/Common/Core/qmldir"
printf 'module Vibranium.Host\nplugin vb-host-qml\nclassname vb::host::VbHostPlugin\n' \
  > "$REPO/src/ui-kit/Vibranium/Host/qmldir"
printf 'plugin\n' > "$REPO/src/ui-kit/Vibranium/Host/libvb-host-qml.so"

cat > "$REPO/shell/shell.qml" <<'EOF'
import QtQuick
import Quickshell.Io
Item {
  id: root
  Component.onCompleted: console.log("##KV## boot=ready")
  Process {
    id: gate
    command: ["sh", "-c", "while [ ! -e \"$VB_SHELL_TRIGGER\" ]; do sleep 0.02; done"]
    running: true
    onExited: lazy.active = true
  }
  Loader { id: lazy; active: false; source: "Lazy.qml" }
}
EOF
write_lazy() {
  cat > "$REPO/shell/Lazy.qml" <<EOF
import QtQuick
Item { Component.onCompleted: console.log("##KV## lazy=$1") }
EOF
}
write_lazy one

cat > "$FAKE_BIN/pkg-config" <<'EOF'
#!/bin/sh
case "$1" in
  --exists) exit 0 ;;
  --modversion) printf '%s\n' "${FAKE_PKG_VERSION:-1.0}" ;;
  *) exit 0 ;;
esac
EOF
cat > "$FAKE_BIN/systemctl" <<EOF
#!/bin/sh
printf 'systemctl %s\n' "\$*" >> "$TMP/systemctl.log"
exit 0
EOF
cat > "$FAKE_BIN/hyprctl" <<EOF
#!/bin/sh
printf 'hyprctl %s\n' "\$*" >> "$TMP/hyprctl.log"
exit 0
EOF
cat > "$FAKE_BIN/busctl" <<'EOF'
#!/bin/sh
case "$*" in
  *"NameHasOwner"*) printf '{"type":"b","data":[false]}\n'; exit 0 ;;
  *"ReloadConfig"*) exit 0 ;;
esac
bus=""
prev=""
for arg in "$@"; do
  if [ "$prev" = "call" ]; then bus="$arg"; break; fi
  prev="$arg"
done
if [ -n "$bus" ]; then
  printf 'Name "%s" does not exist\n' "$bus" >&2
  exit 1
fi
exit 1
EOF
chmod +x "$FAKE_BIN/pkg-config" "$FAKE_BIN/systemctl" "$FAKE_BIN/hyprctl" "$FAKE_BIN/busctl"

git -C "$REPO" init -q
git -C "$REPO" config user.email test@example.com
git -C "$REPO" config user.name Test
git -C "$REPO" add -A
git -C "$REPO" commit -qm g1
G1_COMMIT="$(git -C "$REPO" rev-parse HEAD)"

export FAKE_PKG_VERSION=1.0

run_native() {
  HOME="$FAKE_HOME" \
    XDG_CONFIG_HOME="$FAKE_HOME/.config" \
    XDG_DATA_HOME="$FAKE_HOME/.local/share" \
    XDG_STATE_HOME="$FAKE_HOME/.local/state" \
    XDG_CACHE_HOME="$FAKE_HOME/.cache" \
    XDG_RUNTIME_DIR="$TMP/run" \
    VIBRANIUM="$REPO" \
    VIBRANIUM_RUNTIME="$FAKE_RUNTIME" \
    VIBRANIUM_NATIVE_ROOT="$TMP/native" \
    VIBRANIUM_NATIVE_CACHE="$TMP/cache" \
    VIBRANIUM_NATIVE_STATE="$TMP/state/native" \
    VIBRANIUM_STATE="$TMP/state" \
    VB_NATIVE_ACTIVATION_RELOAD=1 \
    VB_LOCK_TIMEOUT=10 \
    PKG_CONFIG="$FAKE_BIN/pkg-config" \
    VB_NATIVE_JOBS=1 \
    PATH="$FAKE_BIN:$VIBRANIUM_DIR/bin:$PATH" \
    "$VIBRANIUM_DIR/src/commands/vb-native" "$@"
}

current_generation() {
  readlink -f "$TMP/native/current" 2>/dev/null || true
}

dropin_value() {
  local key=$1 conf="$FAKE_HOME/.config/systemd/user/vibranium-shell.service.d/generation.conf"
  sed -n "s/^Environment=$key=//p" "$conf" 2>/dev/null | head -n 1
}

wait_for_line() {
  local file=$1 needle=$2 pid=${3:-} attempt
  for attempt in $(seq 1 300); do
    grep -aqF -- "$needle" "$file" 2>/dev/null && return 0
    [[ -n "$pid" ]] && kill -0 "$pid" 2>/dev/null || break
    sleep 0.05
  done
  return 1
}

launch_shell() {
  local log=$1 trigger=$2 config=$3 qml=$4 name=$5 home="$TMP/shell-$5" pid
  mkdir -p "$home/run" "$home/config" "$home/cache" "$home/state" "$home/data"
  chmod 700 "$home/run"
  : > "$log"
  setsid env -i \
    PATH="$PATH" \
    HOME="$home" \
    XDG_CONFIG_HOME="$home/config" \
    XDG_CACHE_HOME="$home/cache" \
    XDG_STATE_HOME="$home/state" \
    XDG_DATA_HOME="$home/data" \
    XDG_RUNTIME_DIR="$home/run" \
    QT_QPA_PLATFORM=offscreen \
    QS_CONFIG_PATH="$config" \
    QML_IMPORT_PATH="$qml" \
    VB_SHELL_TRIGGER="$trigger" \
    qs --no-color >"$log" 2>&1 &
  pid=$!
  OWN_PIDS+=("$pid")
  if ! wait_for_line "$log" 'boot=ready' "$pid"; then
    t_note "shell $name did not become ready: $(tail -n 10 "$log" | tr '\n' '|')"
  fi
  printf '%s' "$pid"
}

run_update_pty() {
  local mode=$1 log=$2; shift 2
  (
    export HOME="$FAKE_HOME" XDG_CONFIG_HOME="$FAKE_HOME/.config"
    export XDG_DATA_HOME="$FAKE_HOME/.local/share" XDG_STATE_HOME="$FAKE_HOME/.local/state"
    export XDG_CACHE_HOME="$FAKE_HOME/.cache" XDG_RUNTIME_DIR="$TMP/run"
    export VIBRANIUM="$REPO" VIBRANIUM_RUNTIME="$FAKE_RUNTIME"
    export VIBRANIUM_NATIVE_ROOT="$TMP/native" VIBRANIUM_NATIVE_CACHE="$TMP/cache"
    export VIBRANIUM_NATIVE_STATE="$TMP/state/native" VIBRANIUM_STATE="$TMP/state"
    export VB_LOCK_TIMEOUT=10 PKG_CONFIG="$FAKE_BIN/pkg-config" VB_NATIVE_JOBS=1 TERM=xterm
    export PATH="$FAKE_BIN:$VIBRANIUM_DIR/src/commands:$PATH"
    python3 - "$mode" "$log" "$@" <<'PY_PTY'
import errno, os, pty, select, sys, time
mode, log_path = sys.argv[1:3]
args = sys.argv[3:]
steps = [["Proceed with update?", b"y\n"], ["Press any key", b"x"]]
if mode == "nuke":
    steps = [["Are you sure?", b"y\n"], ["Really? This cannot be undone.", b"y\n"],
             ["Press any key", b"x"]]
log = open(log_path, "wb")
pid, fd = pty.fork()
if pid == 0:
    os.execvp("vb-update", ["vb-update"] + args)
buf = b""
def read_some(timeout):
    global buf
    r, _, _ = select.select([fd], [], [], timeout)
    if not r:
        return True
    try:
        data = os.read(fd, 4096)
    except OSError as error:
        if error.errno == errno.EIO:
            return False
        raise
    if not data:
        return False
    buf += data
    log.write(data)
    log.flush()
    return True
for needle, reply in steps:
    deadline = time.time() + 60
    while needle.encode() not in buf:
        if time.time() > deadline or not read_some(0.5):
            os.kill(pid, 9)
            os.waitpid(pid, 0)
            sys.stderr.write("missing %r; recent output: %r\n" % (needle, buf[-2000:]))
            sys.exit(2)
    os.write(fd, reply)
while read_some(1.0):
    pass
_, status = os.waitpid(pid, 0)
sys.exit(os.waitstatus_to_exitcode(status))
PY_PTY
  )
}

t_section "commit stages the shell, scripts and unit drop-in"
t_status "reconcile installs generation one" 0 run_native reconcile HEAD
G1="$(current_generation)"
t_file "generation one carries shell/shell.qml" "$G1/shell/shell.qml"
t_file "generation one carries the lazy unit" "$G1/shell/Lazy.qml"
t_contains "generation one lazy unit has its committed content" 'lazy=one' \
  "$(<"$G1/shell/Lazy.qml")"
t_file "generation one carries the shell entry script" "$G1/scripts/vb-shell"
t_file "generation one carries the shared library script" "$G1/scripts/vb-lib-core"
t_file "generation one carries the probe script" "$G1/scripts/vb-stage-probe"
t_file "generation one carries the Vibranium.Host plugin" "$G1/qml-host/Vibranium/Host/libvb-host-qml.so"
t_file "generation one carries the Vibranium.Host module" "$G1/qml-host/Vibranium/Host/qmldir"
t_no_file "generation one keeps the Host plugin out of the app QML tree" "$G1/qml/Vibranium/Host"
t_true "staged scripts are executable" test -x "$G1/scripts/vb-stage-probe"
t_eq "a staged script runs" "stage-probe" "$("$G1/scripts/vb-stage-probe")"
CONF="$FAKE_HOME/.config/systemd/user/vibranium-shell.service.d/generation.conf"
t_file "commit writes the shell unit drop-in" "$CONF"
t_contains "drop-in has a Service section" '[Service]' "$(<"$CONF")"
t_eq "drop-in points QS_CONFIG_PATH at the resolved generation" "$G1/shell" \
  "$(dropin_value QS_CONFIG_PATH)"
t_eq "drop-in points QML_IMPORT_PATH at the resolved generation" "$G1/qml:$G1/qml-host" \
  "$(dropin_value QML_IMPORT_PATH)"
t_contains "commit runs daemon-reload after the switch" \
  'systemctl --user daemon-reload' "$(<"$TMP/systemctl.log")"
t_not_contains "the shell unit does not embed a checkout path" 'Environment=QS_CONFIG_PATH=' \
  "$(<"$VIBRANIUM_DIR/data/system/systemd/user/vibranium-shell.service")"
t_not_contains "the shell unit does not embed a checkout import path" 'Environment=QML_IMPORT_PATH=' \
  "$(<"$VIBRANIUM_DIR/data/system/systemd/user/vibranium-shell.service")"
t_contains "the shell unit starts qs directly" 'ExecStart=qs' \
  "$(<"$VIBRANIUM_DIR/data/system/systemd/user/vibranium-shell.service")"
t_contains "UWSM adds the generation scripts to PATH" \
  'path_add "$VIBRANIUM_NATIVE_ROOT/current/scripts"' \
  "$(<"$VIBRANIUM_DIR/data/system/uwsm/env")"
t_not_contains "UWSM no longer points QS_CONFIG_PATH at the checkout" \
  'QS_CONFIG_PATH="$VIBRANIUM/shell"' "$(<"$VIBRANIUM_DIR/data/system/uwsm/env")"

t_section "a running shell keeps its generation while the checkout and current move"
TRIGGER_A="$TMP/trigger-a"
PID_A="$(launch_shell "$TMP/shell-a.log" "$TRIGGER_A" \
  "$(dropin_value QS_CONFIG_PATH)" "$(dropin_value QML_IMPORT_PATH)" a)"
t_contains "the first shell started from the generation drop-in" 'boot=ready' \
  "$(<"$TMP/shell-a.log")"
t_eq "the running shell environment resolves to generation one" \
  "$G1/shell" "$(tr '\0' '\n' < "/proc/$PID_A/environ" 2>/dev/null |
    sed -n 's/^QS_CONFIG_PATH=//p' | head -n 1)"
t_not_contains "the running shell environment does not name the checkout" "$REPO/shell" \
  "$(tr '\0' '\n' < "/proc/$PID_A/environ" 2>/dev/null |
    sed -n 's/^QS_CONFIG_PATH=//p' | head -n 1)"

write_lazy two
t_contains "the checkout lazy unit changed after commit" 'lazy=two' \
  "$(<"$REPO/shell/Lazy.qml")"
git -C "$REPO" add -A
git -C "$REPO" commit -qm g2
G2_COMMIT="$(git -C "$REPO" rev-parse HEAD)"
t_ne "the second commit has a different id" "$G1_COMMIT" "$G2_COMMIT"
t_status "reconcile switches to generation two" 0 run_native reconcile HEAD
G2="$(current_generation)"
t_ne "the generation changed" "$G1" "$G2"
t_contains "generation two has the new lazy unit" 'lazy=two' "$(<"$G2/shell/Lazy.qml")"
t_contains "generation one keeps its lazy unit" 'lazy=one' "$(<"$G1/shell/Lazy.qml")"
t_eq "drop-in switched QS_CONFIG_PATH to generation two" "$G2/shell" \
  "$(dropin_value QS_CONFIG_PATH)"
t_eq "drop-in switched QML_IMPORT_PATH to generation two" "$G2/qml:$G2/qml-host" \
  "$(dropin_value QML_IMPORT_PATH)"
t_eq "the second switch ran daemon-reload" "2" \
  "$(grep -c 'systemctl --user daemon-reload' "$TMP/systemctl.log" | tr -d ' ')"
t_true "the first shell is still running after the switch" kill -0 "$PID_A"

: > "$TRIGGER_A"
if ! wait_for_line "$TMP/shell-a.log" 'lazy=' "$PID_A"; then
  t_no "the running shell lazily loaded its unit" "$(tail -n 10 "$TMP/shell-a.log" | tr '\n' '|')"
else
  t_ok "the running shell lazily loaded its unit" ""
fi
t_contains "the running shell's lazy unit keeps generation one content" 'lazy=one' \
  "$(<"$TMP/shell-a.log")"
t_not_contains "the running shell's lazy unit ignores the checkout change" 'lazy=two' \
  "$(<"$TMP/shell-a.log")"

t_section "a reload starts the shell from the current generation"
TRIGGER_B="$TMP/trigger-b"
PID_B="$(launch_shell "$TMP/shell-b.log" "$TRIGGER_B" \
  "$(dropin_value QS_CONFIG_PATH)" "$(dropin_value QML_IMPORT_PATH)" b)"
t_contains "the reloaded shell started from the generation drop-in" 'boot=ready' \
  "$(<"$TMP/shell-b.log")"
: > "$TRIGGER_B"
if ! wait_for_line "$TMP/shell-b.log" 'lazy=' "$PID_B"; then
  t_no "the reloaded shell lazily loaded its unit" "$(tail -n 10 "$TMP/shell-b.log" | tr '\n' '|')"
else
  t_ok "the reloaded shell lazily loaded its unit" ""
fi
t_contains "the reloaded shell's lazy unit has generation two content" 'lazy=two' \
  "$(<"$TMP/shell-b.log")"

: > "$TMP/systemctl.log"
: > "$TMP/hyprctl.log"
RELOAD_STATUS=0
env HOME="$FAKE_HOME" XDG_CONFIG_HOME="$FAKE_HOME/.config" \
  XDG_DATA_HOME="$FAKE_HOME/.local/share" XDG_STATE_HOME="$FAKE_HOME/.local/state" \
  XDG_CACHE_HOME="$FAKE_HOME/.cache" XDG_RUNTIME_DIR="$TMP/run" \
  VIBRANIUM="$REPO" VIBRANIUM_RUNTIME="$FAKE_RUNTIME" \
  VIBRANIUM_NATIVE_ROOT="$TMP/native" VIBRANIUM_STATE="$TMP/state" \
  PATH="$FAKE_BIN:$REPO/src/commands:$PATH" \
  bash "$REPO/src/commands/vb-cmd-reload" --quiet >"$TMP/reload-cmd.log" 2>&1 || RELOAD_STATUS=$?
t_eq "vb-cmd-reload succeeds" "0" "$RELOAD_STATUS"
t_contains "vb-cmd-reload re-reads units before restarting the shell" \
  'systemctl -q --user daemon-reload' "$(<"$TMP/systemctl.log")"
t_contains "vb-cmd-reload restarts the shell service" \
  'systemctl -q --user restart vibranium-shell' "$(<"$TMP/systemctl.log")"
t_true "the shell restart follows daemon-reload" \
  test "$(grep -n 'systemctl -q --user daemon-reload' "$TMP/systemctl.log" | cut -d: -f1)" -lt \
  "$(grep -n 'systemctl -q --user restart vibranium-shell' "$TMP/systemctl.log" | cut -d: -f1)"

t_section "vb-native commit --defer-checkout switches before the checkout advances"
git -C "$REPO" checkout -q "$G1_COMMIT"
t_status "prepare targets the second commit while the checkout is old" 0 \
  run_native prepare "$G2_COMMIT"
DEFER_STATUS=0
run_native commit --defer-checkout "$G2_COMMIT" >"$TMP/defer.log" 2>&1 || DEFER_STATUS=$?
t_eq "commit --defer-checkout succeeds before the checkout moves" "0" "$DEFER_STATUS"
t_eq "the deferred commit still targets the second commit" "$G2_COMMIT" \
  "$(<"$TMP/native/current/target")"
t_eq "the deferred commit refreshed the drop-in to generation two" "$G2/shell" \
  "$(dropin_value QS_CONFIG_PATH)"
git -C "$REPO" checkout -q master

t_section "vb-update switches before checkout, then migrates and reloads"
git init --bare -q "$TMP/remote.git"
git -C "$TMP/remote.git" symbolic-ref HEAD refs/heads/master
git -C "$REPO" remote add origin "$TMP/remote.git"
git -C "$REPO" push -q -u origin master

write_lazy three
cat > "$REPO/migrations/900-update-order.sh" << EOF
#!/bin/bash
printf 'migration\n' >> "$TMP/order.log"
printf 'generation-target=%s\n' "\$(< "$TMP/native/current/target")" >> "$TMP/order.log"
printf 'checkout-head=%s\n' "\$(git -C "\$VIBRANIUM" rev-parse HEAD)" >> "$TMP/order.log"
EOF
chmod +x "$REPO/migrations/900-update-order.sh"
git -C "$REPO" add -A
git -C "$REPO" commit -qm g3
G3_COMMIT="$(git -C "$REPO" rev-parse HEAD)"
git -C "$REPO" push -q origin master
git -C "$REPO" reset --hard "$G2_COMMIT" -q
rm -f "$TMP/order.log"
: > "$TMP/update-reloaded"
cat > "$FAKE_BIN/vb-cmd-reload" << EOF
#!/bin/bash
: > "$TMP/update-reloaded"
EOF
cat > "$FAKE_BIN/vb-theme-set" << 'EOF'
#!/bin/bash
exit 0
EOF
chmod +x "$FAKE_BIN/vb-cmd-reload" "$FAKE_BIN/vb-theme-set"

PTY_STATUS=0
export VB_THEMES_REPO="$TMP/themes-src"
env HOME="$FAKE_HOME" XDG_CONFIG_HOME="$FAKE_HOME/.config" \
  XDG_DATA_HOME="$FAKE_HOME/.local/share" XDG_STATE_HOME="$FAKE_HOME/.local/state" \
  XDG_CACHE_HOME="$FAKE_HOME/.cache" XDG_RUNTIME_DIR="$TMP/run" \
  VIBRANIUM="$REPO" VIBRANIUM_RUNTIME="$FAKE_RUNTIME" \
  VIBRANIUM_NATIVE_ROOT="$TMP/native" VIBRANIUM_NATIVE_CACHE="$TMP/cache" \
  VIBRANIUM_NATIVE_STATE="$TMP/state/native" VIBRANIUM_STATE="$TMP/state" \
  VB_NATIVE_ACTIVATION_RELOAD=1 VB_LOCK_TIMEOUT=10 \
  PKG_CONFIG="$FAKE_BIN/pkg-config" VB_NATIVE_JOBS=1 TERM=xterm \
  PATH="$FAKE_BIN:$REPO/src/commands:$PATH" \
  python3 - "$REPO/src/commands/vb-update" "$TMP/update.log" <<'PY' || PTY_STATUS=$?
import errno, os, pty, select, sys, time

cmd, log_path = sys.argv[1:3]
log = open(log_path, "wb")
pid, fd = pty.fork()
if pid == 0:
    os.execv(cmd, [os.path.basename(cmd)])

buffer = b""
def read_until(needle, timeout=90):
    global buffer
    deadline = time.time() + timeout
    while needle not in buffer:
        left = deadline - time.time()
        if left <= 0:
            sys.stderr.write("timeout waiting for %r; recent output: %r\n" % (needle, buffer[-3000:]))
            os.kill(pid, 9)
            os.waitpid(pid, 0)
            sys.exit(2)
        readable, _, _ = select.select([fd], [], [], left)
        if not readable:
            continue
        try:
            data = os.read(fd, 4096)
        except OSError as error:
            if error.errno == errno.EIO:
                break
            raise
        if not data:
            break
        buffer += data
        log.write(data)
        log.flush()
    if needle not in buffer:
        sys.stderr.write("missing %r; recent output: %r\n" % (needle, buffer[-3000:]))
        os.kill(pid, 9)
        os.waitpid(pid, 0)
        sys.exit(2)

read_until(b"Proceed with update?")
os.write(fd, b"y\n")
read_until(b"Press any key")
os.write(fd, b"x")
while True:
    try:
        data = os.read(fd, 4096)
    except OSError as error:
        if error.errno == errno.EIO:
            break
        raise
    if not data:
        break
    log.write(data)
    log.flush()
_, status = os.waitpid(pid, 0)
sys.exit(os.waitstatus_to_exitcode(status))
PY
if ((PTY_STATUS != 0)); then
  t_note "update output: $(tail -n 20 "$TMP/update.log" | tr -d '\r' | tr '\n' ' ')"
fi
t_eq "vb-update completes the update" "0" "$PTY_STATUS"
t_eq "the checkout advanced to the remote commit" "$G3_COMMIT" \
  "$(git -C "$REPO" rev-parse HEAD)"
t_eq "the generation target is the remote commit" "$G3_COMMIT" \
  "$(<"$TMP/native/current/target")"
G3="$(current_generation)"
t_eq "the drop-in points at the updated generation" "$G3/shell" \
  "$(dropin_value QS_CONFIG_PATH)"
t_contains "the updated generation carries the new shell content" 'lazy=three' \
  "$(<"$G3/shell/Lazy.qml")"
t_eq "the data migration ran once" "1" \
  "$(grep -c '^migration$' "$TMP/order.log" 2>/dev/null | tr -d ' ')"
t_contains "the data migration ran after the generation switch" \
  "generation-target=$G3_COMMIT" "$(<"$TMP/order.log")"
t_contains "the data migration ran on the updated checkout" \
  "checkout-head=$G3_COMMIT" "$(<"$TMP/order.log")"
for _ in $(seq 1 100); do
  [[ -f "$TMP/update-reloaded" ]] && break
  sleep 0.05
done
t_file "the update reached the shell reload command" "$TMP/update-reloaded"
t_no_file "the completed update cleared pending state" "$TMP/state/pending.json"
THEMES_DEST="$TMP/repo/themes"
t_file "the update materialized the pinned themes" "$THEMES_DEST/THEME_FORMAT"
t_eq "the materialized themes record the pinned commit" "$THEMES_PIN" \
  "$(<"$THEMES_DEST/.vibranium-themes-commit")"


t_section "vb-update refuses pre-relocation checkouts with a reinstall message"
mkdir -p "$REPO/bin" "$REPO/qml/Vibranium" "$REPO/default"
UPDATE_OUT="$(env HOME="$FAKE_HOME" XDG_CONFIG_HOME="$FAKE_HOME/.config" \
  XDG_DATA_HOME="$FAKE_HOME/.local/share" XDG_STATE_HOME="$FAKE_HOME/.local/state" \
  XDG_CACHE_HOME="$FAKE_HOME/.cache" XDG_RUNTIME_DIR="$TMP/run" \
  VIBRANIUM="$REPO" VIBRANIUM_RUNTIME="$FAKE_RUNTIME" \
  VIBRANIUM_NATIVE_ROOT="$TMP/native" VIBRANIUM_NATIVE_CACHE="$TMP/cache" \
  VIBRANIUM_NATIVE_STATE="$TMP/state/native" VIBRANIUM_STATE="$TMP/state" \
  VB_LOCK_TIMEOUT=10 TERM=xterm PATH="$FAKE_BIN:$REPO/src/commands:$PATH" \
  "$REPO/src/commands/vb-update" 2>&1)" && UPDATE_STATUS=0 || UPDATE_STATUS=$?
t_eq "vb-update stops on a pre-relocation checkout" "1" "$UPDATE_STATUS"
t_contains "vb-update explains that the layout cannot be updated in place" \
  "pre-relocation layout" "$UPDATE_OUT"
t_contains "vb-update points to the checkout installer" \
  "Reinstall Vibranium with the checkout installer" "$UPDATE_OUT"
t_not_contains "vb-update does not offer a package-install switch-over" \
  "package installation" "$UPDATE_OUT"
rm -rf "$REPO/bin" "$REPO/qml/Vibranium" "$REPO/default"

t_section "vb-update refuses a target checkout that needs the relocated layout"
write_lazy four
git -C "$REPO" add -A
git -C "$REPO" commit -qm g4
G4_COMMIT="$(git -C "$REPO" rev-parse HEAD)"
git -C "$REPO" push -q origin master
git -C "$REPO" reset --hard "$G3_COMMIT" -q
mv "$REPO/src/commands" "$TMP/commands-held"
LAYOUT_UPDATE_STATUS=0
run_update_pty update "$TMP/layout-update.log" || LAYOUT_UPDATE_STATUS=$?
t_eq "vb-update stops before updating a checkout that lacks the relocated layout" \
  "1" "$LAYOUT_UPDATE_STATUS"
t_contains "the layout check explains the reinstall requirement" \
  "pre-relocation layout" "$(<"$TMP/layout-update.log")"
t_contains "the layout check points to the checkout installer" \
  "reinstall with the checkout installer" "$(<"$TMP/layout-update.log")"
t_not_contains "the layout check stops before resetting the checkout" \
  "Resetting to" "$(<"$TMP/layout-update.log")"
t_eq "the checkout did not advance past the layout check" "$G3_COMMIT" \
  "$(git -C "$REPO" rev-parse HEAD)"
t_no_file "the layout check does not prepare native components" "$TMP/state/pending.json"
LAYOUT_NUKE_STATUS=0
run_update_pty nuke "$TMP/layout-nuke.log" --nuke || LAYOUT_NUKE_STATUS=$?
t_eq "--nuke stops on the same target layout transition" "1" "$LAYOUT_NUKE_STATUS"
t_contains "--nuke keeps the layout reinstall message" \
  "pre-relocation layout" "$(<"$TMP/layout-nuke.log")"
t_not_contains "--nuke does not reset the checkout after the layout refusal" \
  "Resetting to" "$(<"$TMP/layout-nuke.log")"
t_no_file "--nuke does not prepare native components after the layout refusal" \
  "$TMP/state/pending.json"
mv "$TMP/commands-held" "$REPO/src/commands"
git -C "$REPO" reset --hard "$G3_COMMIT" -q

t_section "installer backups are scoped per install run"
INSTALL_ROOT="$TMP/install-root"
mkdir -p "$INSTALL_ROOT/data/skel/config/nvim" \
  "$INSTALL_ROOT/data/skel/config/hypr/hyprland.conf.d" \
  "$INSTALL_ROOT/data/system/systemd/user" \
  "$INSTALL_ROOT/data/system/extras/local/bin" \
  "$INSTALL_ROOT/data/system/install/helpers" \
  "$INSTALL_ROOT/data/system/install/post-install" \
  "$INSTALL_ROOT/data/skel/applications/hidden"
cp -a "$VIBRANIUM_DIR/data/system/install/helpers/"*.sh \
  "$INSTALL_ROOT/data/system/install/helpers/"
cp -a "$VIBRANIUM_DIR/data/system/install/post-install/00-configs.sh" \
  "$INSTALL_ROOT/data/system/install/post-install/"
printf 'shipped nvim\n' > "$INSTALL_ROOT/data/skel/config/nvim/init.lua"
printf 'shipped lua\n' > "$INSTALL_ROOT/data/skel/config/hypr/hyprland.conf.d/10-vibranium.lua"
printf '[desktop]\n' > "$INSTALL_ROOT/data/skel/applications/hidden/fake.desktop"

mkdir -p "$FAKE_HOME/.config/nvim"
# An existing pre-install config that the user edits after the first install.
printf 'original user nvim\n' > "$FAKE_HOME/.config/nvim/init.lua"

run_install() {
  local run="${1:?run id required}"
  env HOME="$FAKE_HOME" XDG_CONFIG_HOME="$FAKE_HOME/.config" \
    XDG_DATA_HOME="$FAKE_HOME/.local/share" XDG_STATE_HOME="$FAKE_HOME/.local/state" \
    VIBRANIUM="$INSTALL_ROOT" _VB_BACKUP_RUN="$run" \
    bash -c '
      for helper in "$VIBRANIUM/data/system/install/helpers/"*.sh; do
        source "$helper"
      done
      export -f helpers::log::info helpers::log::warn helpers::log::error
      export -f helpers::_needs_sudo helpers::_sudo_for helpers::_resolve_backup_path
      export -f helpers::backup_path helpers::write_file helpers::copy helpers::symlink
      bash -e "$VIBRANIUM/data/system/install/post-install/00-configs.sh"
    ' > /dev/null
}
run_install "20260101T000000-1001"
t_eq "first install copied the shipped config" "shipped nvim" \
  "$(<"$FAKE_HOME/.config/nvim/init.lua")"
t_eq "first install backed up the pre-existing user config" "original user nvim" \
  "$(<"$FAKE_HOME/.local/state/vibranium/backup/20260101T000000-1001/home/.config/nvim/init.lua")"

# The user edits the installed config, then reinstalls with a new run id.
printf 'edited after first install\n' > "$FAKE_HOME/.config/nvim/init.lua"
printf 'user fish config\n' > "$FAKE_HOME/.config/fish/config.fish"
run_install "20260102T000000-2002"
t_eq "reinstall writes the shipped config" "shipped nvim" \
  "$(<"$FAKE_HOME/.config/nvim/init.lua")"
t_eq "reinstall backs up the edited config in its own folder" \
  "edited after first install" \
  "$(<"$FAKE_HOME/.local/state/vibranium/backup/20260102T000000-2002/home/.config/nvim/init.lua")"
t_eq "first install backup is untouched" "original user nvim" \
  "$(<"$FAKE_HOME/.local/state/vibranium/backup/20260101T000000-1001/home/.config/nvim/init.lua")"
# Reinstalling again over the shipped file must not shadow the real edit.
run_install "20260103T000000-3003"
t_eq "another reinstall still writes the shipped config" "shipped nvim" \
  "$(<"$FAKE_HOME/.config/nvim/init.lua")"
t_no_file "an unchanged shipped file is not backed up again" \
  "$FAKE_HOME/.local/state/vibranium/backup/20260103T000000-3003/home/.config/nvim/init.lua"
t_contains "backup list includes both runs" \
  "$FAKE_HOME/.local/state/vibranium/backup/20260101T000000-1001/home/.config/nvim/init.lua" \
  "$(env HOME="$FAKE_HOME" bash -c 'source "$1"; helpers::backup_list' _ \
    "$INSTALL_ROOT/data/system/install/helpers/05-backup.sh")"
t_contains "backup list includes the reinstall backup" \
  "$FAKE_HOME/.local/state/vibranium/backup/20260102T000000-2002/home/.config/nvim/init.lua" \
  "$(env HOME="$FAKE_HOME" bash -c 'source "$1"; helpers::backup_list' _ \
    "$INSTALL_ROOT/data/system/install/helpers/05-backup.sh")"
env HOME="$FAKE_HOME" bash -c '
  source "$1"
  source "$2"
  helpers::backup_restore "$3"
' _ "$INSTALL_ROOT/data/system/install/helpers/05-backup.sh" \
  "$INSTALL_ROOT/data/system/install/helpers/00-logs.sh" \
  "$FAKE_HOME/.config/nvim/init.lua" > /dev/null
t_eq "backup_restore recovers the most recent edited config" \
  "edited after first install" "$(<"$FAKE_HOME/.config/nvim/init.lua")"


t_section "post-install TUI and MPV setup is rerunnable"
TUI_HOME="$TMP/tui-home"
TUI_GIT_LOG="$TMP/tui-git.log"
mkdir -p "$TUI_HOME/.local/share/applications" "$TUI_HOME/.config/mpv" "$TMP/tui-bin"
printf 'Keep\n' > "$TUI_HOME/.config/mpv/existing.conf"
cat > "$TMP/tui-bin/git" <<EOF
#!/bin/sh
printf '%s\n' "\$*" >> "$TUI_GIT_LOG"
exit 1
EOF
chmod +x "$TMP/tui-bin/git"
for tui_run in 1 2; do
  TUI_STATUS=0
  env HOME="$TUI_HOME" XDG_DATA_HOME="$TUI_HOME/.local/share" \
    XDG_CONFIG_HOME="$TUI_HOME/.config" XDG_CACHE_HOME="$TUI_HOME/.cache" \
    XDG_STATE_HOME="$TUI_HOME/.local/state" VIBRANIUM="$VIBRANIUM_DIR" \
    PATH="$VIBRANIUM_BIN:$PATH" bash -c '
      source "$1"; export -f helpers::log::info
      bash "$2"
    ' _ "$VIBRANIUM_DIR/data/system/install/helpers/00-logs.sh" \
    "$VIBRANIUM_DIR/data/system/install/post-install/24-tuis.sh" \
    > /dev/null 2>&1 || TUI_STATUS=$?
  t_eq "the TUI post-install succeeds on run $tui_run" "0" "$TUI_STATUS"
done
t_file "the TUI post-install installed System Monitor" \
  "$TUI_HOME/.local/share/applications/TUI - System Monitor.desktop"
t_file "the TUI post-install installed Video Downloader" \
  "$TUI_HOME/.local/share/applications/TUI - Video Downloader.desktop"
t_file "the TUI post-install installed Man Page Viewer" \
  "$TUI_HOME/.local/share/applications/TUI - Man Page Viewer.desktop"
MPV_STATUS=0
env HOME="$TUI_HOME" XDG_CONFIG_HOME="$TUI_HOME/.config" \
  PATH="$TMP/tui-bin:$PATH" bash -c '
    source "$1"; export -f helpers::log::info
    bash "$2"
  ' _ "$VIBRANIUM_DIR/data/system/install/helpers/00-logs.sh" \
  "$VIBRANIUM_DIR/data/system/install/post-install/25-mpv.sh" \
  > /dev/null 2>&1 || MPV_STATUS=$?
t_eq "the MPV post-install skips an existing config" "0" "$MPV_STATUS"
t_no_file "the MPV post-install does not clone over existing config" "$TUI_GIT_LOG"

t_section "the installer persists default gsettings without a session bus"
GS_HOME="$TMP/gs-home"
mkdir -p "$GS_HOME/.config/hypr/hyprland.conf.d" "$GS_HOME/.config/qt5ct" \
  "$GS_HOME/.config/qt6ct" "$GS_HOME/.local/share" "$GS_HOME/.local/state" \
  "$GS_HOME/.cache" "$GS_HOME/run" "$TMP/gs-bin"
chmod 700 "$GS_HOME/run"
printf '#!/bin/bash\nexit 0\n' > "$TMP/gs-bin/sudo"
chmod +x "$TMP/gs-bin/sudo"
: > "$GS_HOME/.config/qt5ct/qt5ct.conf"
: > "$GS_HOME/.config/qt6ct/qt6ct.conf"
GS_STATUS=0
env -i PATH="$TMP/gs-bin:/usr/bin:/bin" HOME="$GS_HOME" \
  XDG_CONFIG_HOME="$GS_HOME/.config" XDG_DATA_HOME="$GS_HOME/.local/share" \
  XDG_STATE_HOME="$GS_HOME/.local/state" XDG_CACHE_HOME="$GS_HOME/.cache" \
  XDG_RUNTIME_DIR="$GS_HOME/run" USER=vibranium VIBRANIUM="$VIBRANIUM_DIR" \
  bash -c '
    source "$1/data/system/install/helpers/00-logs.sh"
    source "$1/data/system/install/helpers/05-backup.sh"
    export -f helpers::log::info helpers::log::warn helpers::log::error \
      helpers::backup_path helpers::_resolve_backup_path helpers::_sudo_for \
      helpers::_needs_sudo helpers::write_file helpers::copy helpers::symlink helpers::sed
    bash -e "$1/data/system/install/post-install/30-set-theme.sh"
  ' _ "$VIBRANIUM_DIR" > "$TMP/gs-theme.log" 2>&1 || GS_STATUS=$?
t_eq "30-set-theme completes without a session bus" "0" "$GS_STATUS"
t_file "the theme step persists a dconf database" "$GS_HOME/.config/dconf/user"
GS_FONT="$(env -i PATH=/usr/bin:/bin HOME="$GS_HOME" XDG_CONFIG_HOME="$GS_HOME/.config" \
  XDG_RUNTIME_DIR="$GS_HOME/run" XDG_CACHE_HOME="$GS_HOME/.cache" GIO_USE_VFS=local \
  dbus-run-session -- gsettings get org.gnome.desktop.interface font-name 2>/dev/null)"
t_eq "the default font survives for the graphical session" "'JetBrains Mono 10'" "$GS_FONT"

t_summary
