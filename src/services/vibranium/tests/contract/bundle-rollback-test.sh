#!/bin/bash
_HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [[ -z ${VB_REPO_ROOT:-} ]]; then
  VB_REPO_ROOT="$(cd "$_HERE"/../../../../.. && pwd)"
  export VB_REPO_ROOT
fi
# Suite: static/bundle-rollback - synthetic COMPONENT_BUNDLE staging into
# the flat generation layout (one bin/, one qml/ with a single
# Vibranium.Common, qmlcache/; no per-program bundles/), hardlink sharing
# of unchanged files with the previous generation, the read-only seal,
# and the package-rollback generation switch: install g1, launch it,
# install g2, switch back to g1, and prove running processes keep their
# generation path while a new launch lands on the switched generation.
# Retention through `clean` follows the fake-component patterns of
# native-lifecycle; pruning a generation must not break files it shared.

source "$VB_REPO_ROOT/tests/shell/lib/lib.sh"
source "$VB_REPO_ROOT/tests/shell/lib/harness.sh"

t_init "bundle-rollback" "flat generation staging, sharing, switch back, running-process retention"

require_tools bash clang++ git make python3

TMP="$(mktemp -d "${TMPDIR:-/tmp}/vb-bundle-rollback.XXXXXX")"
REPO="$TMP/repo"
FAKE_HOME="$TMP/home"
FAKE_RUNTIME="$TMP/runtime/vibranium"
OWN_PIDS=()
trap_add 'for p in "${OWN_PIDS[@]:-}"; do [[ -n "$p" ]] && kill "$p" 2>/dev/null || true; done; rm -rf "$TMP"'

mkdir -p "$REPO/src/apps/fakeapp/src" "$REPO/src/apps/fakeapp/qml" \
  "$REPO/src/build" "$REPO/src/ui-kit/Vibranium/Common/Core" \
  "$REPO/src/ui-kit/Vibranium/Host" "$REPO/src/commands" \
  "$REPO/shell" "$FAKE_HOME" "$FAKE_RUNTIME"
printf 'import QtQuick\nItem {}\n' > "$REPO/shell/shell.qml"
cp "$VIBRANIUM_DIR/src/build/component.mk" "$REPO/src/build/component.mk"
cp "$VIBRANIUM_DIR/data/system/banner.txt" "$REPO/banner.txt"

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
#include <cstring>
#include <unistd.h>
#include <limits.h>
int main(int argc, char **argv) {
    char exe[PATH_MAX];
    ssize_t n = readlink("/proc/self/exe", exe, sizeof(exe) - 1);
    exe[n > 0 ? n : 0] = '\0';
    std::printf("exe=%s\n", exe);
    std::fflush(stdout);
    if (argc > 1 && std::strcmp(argv[1], "--hold") == 0) {
        for (;;) pause();
    }
    return 0;
}
EOF

printf 'marker one\n' > "$REPO/src/apps/fakeapp/qml/Main.qml"
mkdir -p "$REPO/src/apps/fakeapp/share" "$REPO/data/system/systemd/user"
printf '[D-BUS Service]\nName=org.vibranium.FakeApp\nExec=@EXECUTABLE@ --dbus-activate\nSystemdService=app-org.vibranium.FakeApp.service\n# act one\n' \
  > "$REPO/src/apps/fakeapp/share/org.vibranium.FakeApp.service"
printf '[Desktop Entry]\nType=Application\nName=Fake\nExec=@EXECUTABLE@ %%F\n' \
  > "$REPO/src/apps/fakeapp/share/org.vibranium.FakeApp.desktop"
printf '[D-BUS Service]\nName=org.vibranium.FakeTemplate\nExec=@EXECUTABLE@ --daemon\nSystemdService=fakeapp-share.service\n' \
  > "$REPO/src/apps/fakeapp/share/org.vibranium.FakeTemplate.service.in"
printf '[Unit]\nDescription=Fake share unit\n[Service]\nType=dbus\nBusName=org.vibranium.FakeTemplate\nExecStart=%%h/.local/bin/vibranium/vb-fakeapp-app --daemon\n' \
  > "$REPO/src/apps/fakeapp/share/fakeapp-share.service"
printf '[Unit]\nDescription=Fake\n[Service]\nType=dbus\nBusName=org.vibranium.FakeApp\nExecStart=%%h/.local/bin/vibranium/vb-fakeapp-app --dbus-activate\n' \
  > "$REPO/data/system/systemd/user/app-org.vibranium.FakeApp.service"
printf '[Unit]\nDescription=Fake path\n[Path]\nPathChanged=%%t/vibranium/pub/manifest.json\nUnit=app-org.vibranium.FakeApp.service\n' \
  > "$REPO/data/system/systemd/user/app-org.vibranium.FakeApp.path"
# Migration-era regular files (ours: name the stable link dir, with the
# systemd %h spelling in units) are adopted; a user's own file for another
# name is never touched.
mkdir -p "$FAKE_HOME/.local/share/dbus-1/services" "$FAKE_HOME/.config/systemd/user"
printf '[D-BUS Service]\nName=org.vibranium.FakeApp\nExec=%s/.local/bin/vibranium/vb-fakeapp-app\n' "$FAKE_HOME" \
  > "$FAKE_HOME/.local/share/dbus-1/services/org.vibranium.FakeApp.service"
printf '[Unit]\nDescription=Fake old\n[Service]\nType=dbus\nBusName=org.vibranium.FakeApp\nExecStart=%%h/.local/bin/vibranium/vb-fakeapp-app\n' \
  > "$FAKE_HOME/.config/systemd/user/app-org.vibranium.FakeApp.service"
printf 'user file\n' > "$FAKE_HOME/.local/share/dbus-1/services/org.example.Mine.service"
cat > "$REPO/src/ui-kit/Vibranium/Common/Core/qmldir" <<'EOF'
module Vibranium.Common.Core
# vb-version 1.0
EOF
cat > "$REPO/src/ui-kit/Vibranium/Host/qmldir" <<'EOF'
module Vibranium.Host
plugin vb-host-qml
classname vb::host::VbHostPlugin
EOF
printf 'plugin\n' > "$REPO/src/ui-kit/Vibranium/Host/libvb-host-qml.so"
printf 'pragma Singleton\nimport QtQml\nQtObject { readonly property int major: 1; readonly property int minor: 0 }\n' \
  > "$REPO/src/ui-kit/Vibranium/Common/Core/Compat.qml"

git -C "$REPO" init -q
git -C "$REPO" config user.email test@example.com
git -C "$REPO" config user.name Test
git -C "$REPO" add -A
git -C "$REPO" commit -qm g1
G1="$(git -C "$REPO" rev-parse HEAD)"

run_native() {
  HOME="$FAKE_HOME" \
    XDG_DATA_HOME="$FAKE_HOME/.local/share" \
    XDG_CONFIG_HOME="$FAKE_HOME/.config" \
    VB_NATIVE_ACTIVATION_RELOAD=0 \
    VIBRANIUM="$REPO" \
    VIBRANIUM_RUNTIME="$FAKE_RUNTIME" \
    VIBRANIUM_NATIVE_ROOT="$TMP/native" \
    VIBRANIUM_NATIVE_CACHE="$TMP/cache" \
    VIBRANIUM_NATIVE_STATE="$TMP/state/native" \
    VIBRANIUM_STATE="$TMP/state" \
    VB_NATIVE_JOBS=1 \
    PATH="$VIBRANIUM_DIR/src/commands:$PATH" \
    "$VIBRANIUM_DIR/src/commands/vb-native" "$@"
}

current_generation() {
  readlink -f "$TMP/native/current" 2>/dev/null || true
}

# launch_bundle <out-file> - start the public-link app holding, echo its pid.
launch_bundle() {
  local out="$1"
  "$FAKE_HOME/.local/bin/vibranium/vb-fakeapp-app" --hold >"$out" 2>&1 &
  local pid=$!
  OWN_PIDS+=("$pid")
  for _ in $(seq 1 100); do
    grep -aq "^exe=" "$out" 2>/dev/null && break
    sleep 0.05
  done
  printf '%s' "$pid"
}

t_section "flat generation staging (g1)"
t_status "reconcile installs g1" 0 run_native reconcile HEAD
G1_DIR="$(current_generation)"
t_file "binary staged once under bin/" "$G1_DIR/bin/vb-fakeapp-app"
t_file "app qml staged under qml/" "$G1_DIR/qml/Main.qml"
t_file "one Common copy under qml/Vibranium" "$G1_DIR/qml/Vibranium/Common/Core/qmldir"
t_file "the Host module is staged" "$G1_DIR/qml-host/Vibranium/Host/qmldir"
t_file "the Host plugin is staged" "$G1_DIR/qml-host/Vibranium/Host/libvb-host-qml.so"
t_no_file "the Host plugin is kept out of the app QML tree" "$G1_DIR/qml/Vibranium/Host"
t_no_file "no per-program bundles/ tree" "$G1_DIR/bundles"
t_contains "metadata records the program's qml roots" "qml_roots=Main.qml" \
  "$(cat "$G1_DIR"/metadata/apps__fakeapp.env)"
t_contains "app qml carries g1 marker" "marker one" "$(cat "$G1_DIR/qml/Main.qml")"
if [[ -d "$G1_DIR/qmlcache" ]]; then
  t_ok "install-time qmlcache directory exists" "$G1_DIR/qmlcache"
else
  t_no "install-time qmlcache directory exists" "$G1_DIR"
fi
if [[ -z "$(find "$G1_DIR" -type f -perm /222 -print -quit)" ]]; then
  t_ok "generation files are sealed read-only" "$G1_DIR"
else
  t_no "generation files are sealed read-only" "$(find "$G1_DIR" -type f -perm /222 | head -3)"
fi
t_eq "public link targets the generation binary" \
  "$G1_DIR/bin/vb-fakeapp-app" \
  "$(readlink -f "$FAKE_HOME/.local/bin/vibranium/vb-fakeapp-app")"
t_status "the g1 generation verifies" 0 run_native verify --required HEAD

t_section "activation files ship with the generation"
SVC="$FAKE_HOME/.local/share/dbus-1/services/org.vibranium.FakeApp.service"
t_file "D-Bus service staged in the generation" "$G1_DIR/share/dbus-1/services/org.vibranium.FakeApp.service"
t_file "named systemd unit staged beside it" "$G1_DIR/share/systemd/user/app-org.vibranium.FakeApp.service"
t_file "sibling path unit staged beside it" "$G1_DIR/share/systemd/user/app-org.vibranium.FakeApp.path"
t_file "desktop entry staged" "$G1_DIR/share/applications/org.vibranium.FakeApp.desktop"
t_file "template service staged without .in" "$G1_DIR/share/dbus-1/services/org.vibranium.FakeTemplate.service"
t_contains "template executable substituted" "Exec=$FAKE_HOME/.local/bin/vibranium/vb-fakeapp-app --daemon" \
  "$(<"$G1_DIR/share/dbus-1/services/org.vibranium.FakeTemplate.service")"
t_file "unit shipped in share staged beside the template" "$G1_DIR/share/systemd/user/fakeapp-share.service"
t_eq "the share unit links through current" \
  "$TMP/native/current/share/systemd/user/fakeapp-share.service" \
  "$(readlink "$FAKE_HOME/.config/systemd/user/fakeapp-share.service")"
t_eq "the template service links through current" \
  "$TMP/native/current/share/dbus-1/services/org.vibranium.FakeTemplate.service" \
  "$(readlink "$FAKE_HOME/.local/share/dbus-1/services/org.vibranium.FakeTemplate.service")"
t_eq "the migration-era service file was adopted as a link through current" \
  "$TMP/native/current/share/dbus-1/services/org.vibranium.FakeApp.service" "$(readlink "$SVC")"
t_contains "the service names the stable public link in server mode" \
  "Exec=$FAKE_HOME/.local/bin/vibranium/vb-fakeapp-app --dbus-activate" "$(cat "$SVC")"
t_eq "the unit is linked into the user unit dir" \
  "$TMP/native/current/share/systemd/user/app-org.vibranium.FakeApp.service" \
  "$(readlink "$FAKE_HOME/.config/systemd/user/app-org.vibranium.FakeApp.service")"
t_contains "the migrated unit uses the new activation flag" "--dbus-activate" \
  "$(cat "$FAKE_HOME/.config/systemd/user/app-org.vibranium.FakeApp.service")"
t_eq "the path unit is linked into the user unit dir" \
  "$TMP/native/current/share/systemd/user/app-org.vibranium.FakeApp.path" \
  "$(readlink "$FAKE_HOME/.config/systemd/user/app-org.vibranium.FakeApp.path")"
t_eq "an unrelated user service file is untouched" "user file" \
  "$(cat "$FAKE_HOME/.local/share/dbus-1/services/org.example.Mine.service")"

t_section "a running g1 process"
PID1="$(launch_bundle "$TMP/g1.out")"
t_contains "g1 launch runs from the g1 bundle" "exe=$G1_DIR/bin/vb-fakeapp-app" "$(cat "$TMP/g1.out")"

t_section "g2 installs over it"
printf 'marker two\n' > "$REPO/src/apps/fakeapp/qml/Main.qml"
sed -i 's/# act one/# act two/' "$REPO/src/apps/fakeapp/share/org.vibranium.FakeApp.service"
git -C "$REPO" add -A
git -C "$REPO" commit -qm g2
G2="$(git -C "$REPO" rev-parse HEAD)"
t_status "reconcile installs g2" 0 run_native reconcile HEAD
G2_DIR="$(current_generation)"
t_ne "g2 is a new generation" "$G1_DIR" "$G2_DIR"
t_contains "g2 qml carries the new marker" "marker two" "$(cat "$G2_DIR/qml/Main.qml")"
t_contains "the live activation file is g2's after the switch" "# act two" "$(cat "$SVC")"
t_eq "unchanged Common file shares g1's inode" \
  "$(stat -c %i "$G1_DIR/qml/Vibranium/Common/Core/qmldir")" \
  "$(stat -c %i "$G2_DIR/qml/Vibranium/Common/Core/qmldir")"
t_ne "changed app qml has its own inode" \
  "$(stat -c %i "$G1_DIR/qml/Main.qml")" "$(stat -c %i "$G2_DIR/qml/Main.qml")"
t_contains "g1 keeps its own marker after g2 installs" "marker one" "$(cat "$G1_DIR/qml/Main.qml")"
t_eq "g1 process still runs from g1" "$G1_DIR/bin/vb-fakeapp-app" \
  "$(readlink "/proc/$PID1/exe" 2>/dev/null)"

PID2="$(launch_bundle "$TMP/g2.out")"
t_contains "new launch runs from g2" "exe=$G2_DIR/bin/vb-fakeapp-app" "$(cat "$TMP/g2.out")"

t_section "package rollback: switch back to g1"
# The generation switch itself - the same atomic symlink flip
# _rollback performs after a failed install (vb-native has no
# separate rollback verb; reconcile to an older target refuses
# once HEAD has moved past it).
ln -sfn "generations/${G2_DIR##*/}" "$TMP/native/.previous.$$"
mv -Tf "$TMP/native/.previous.$$" "$TMP/native/previous"
ln -sfn "generations/${G1_DIR##*/}" "$TMP/native/.current.$$"
mv -Tf "$TMP/native/.current.$$" "$TMP/native/current"
t_eq "current is g1 again" "$G1_DIR" "$(current_generation)"
t_contains "the activation file switched back with current" "# act one" "$(cat "$SVC")"
t_eq "previous is g2" "$G2_DIR" "$(readlink -f "$TMP/native/previous" 2>/dev/null)"
t_eq "running g2 process keeps its g2 path" \
  "$G2_DIR/bin/vb-fakeapp-app" \
  "$(readlink "/proc/$PID2/exe" 2>/dev/null)"
PID3="$(launch_bundle "$TMP/g1b.out")"
t_contains "new launch after rollback is g1" "exe=$G1_DIR/bin/vb-fakeapp-app" "$(cat "$TMP/g1b.out")"
t_status "the rolled-back generation verifies" 0 run_native verify --required "$G1"

t_section "retention of a generation with a running process"
printf 'marker three\n' > "$REPO/src/apps/fakeapp/qml/Main.qml"
git -C "$REPO" add -A
git -C "$REPO" commit -qm g3
t_status "reconcile installs g3" 0 run_native reconcile HEAD
t_status "clean runs" 0 run_native clean
t_file "g2 retained while its process runs" "$G2_DIR/bin/vb-fakeapp-app"
kill "$PID2" 2>/dev/null || true
wait "$PID2" 2>/dev/null || true
t_status "clean after release runs" 0 run_native clean
t_no_file "released g2 generation pruned" "$G2_DIR"
G3_DIR="$(current_generation)"
t_contains "files g3 shared with pruned g2 survive" "module Vibranium.Common.Core" \
  "$(cat "$G3_DIR/qml/Vibranium/Common/Core/qmldir" 2>/dev/null)"
t_status "g3 still verifies after the prune" 0 run_native verify --required HEAD

t_summary
