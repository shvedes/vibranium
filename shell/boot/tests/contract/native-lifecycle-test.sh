#!/bin/bash
_HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [[ -z ${VB_REPO_ROOT:-} ]]; then
  VB_REPO_ROOT="$(cd "$_HERE"/../../../.. && pwd)"
  export VB_REPO_ROOT
fi
# Suite: native-lifecycle - build generations, commit contracts, recovery,
# locking and PATH migration.

source "$VB_REPO_ROOT/tests/shell/lib/lib.sh"
source "$VB_REPO_ROOT/tests/shell/lib/harness.sh"

t_init "native-lifecycle" "native component lifecycle and recovery"

require_tools bash flock clang++ git make python3 readelf sort tar timeout wc

VIBRANIUM_BIN="$VIBRANIUM_DIR/src/commands"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/vb-native-lifecycle.XXXXXX")"
trap_add 'rm -rf "$TMP"'
REPO="$TMP/repo"
FAKE_HOME="$TMP/home"
FAKE_RUNTIME="$TMP/runtime/vibranium"
FAKE_BIN="$TMP/bin"
COUNTER="$TMP/migration-count"
mkdir -p "$REPO/src/apps/fake/src" "$REPO/src/apps/fake/qml/FakeApp" "$REPO/src/build" \
  "$REPO/src/commands" "$REPO/migrations" "$REPO/shell" "$REPO/src/ui-kit/Vibranium/Common" \
  "$REPO/src/ui-kit/Vibranium/Host" "$FAKE_HOME" "$FAKE_RUNTIME" "$FAKE_BIN"
printf 'import QtQuick\nItem {}\n' > "$REPO/shell/shell.qml"
printf 'module Vibranium.Common\n' > "$REPO/src/ui-kit/Vibranium/Common/qmldir"
printf 'QtObject {}\n' > "$REPO/src/ui-kit/Vibranium/Common/Common.qml"
printf 'module Vibranium.Host\n' > "$REPO/src/ui-kit/Vibranium/Host/qmldir"
printf 'QtObject {}\n' > "$REPO/src/ui-kit/Vibranium/Host/Host.qml"
printf 'dummyhostplugin' > "$REPO/src/ui-kit/Vibranium/Host/libvb-host-qml.so"
printf '// Main v1\nimport QtQuick\nItem {}\n' > "$REPO/src/apps/fake/qml/FakeApp/Main.qml"
printf 'module FakeApp\n' > "$REPO/src/apps/fake/qml/FakeApp/qmldir"
cp "$VIBRANIUM_DIR/src/build/component.mk" "$REPO/src/build/component.mk"
cp "$VIBRANIUM_DIR/data/system/banner.txt" "$REPO/banner.txt"
cp "$VIBRANIUM_BIN/vb-native" "$VIBRANIUM_BIN/vb-lib-core" \
  "$VIBRANIUM_BIN/vb-lib-themes" "$VIBRANIUM_BIN/vb-update-migrate" \
  "$REPO/src/commands/"
# Local vibranium-themes stand-in for the updater's pinned theme sync.
git init -q "$TMP/themes-src"
git -C "$TMP/themes-src" config user.email themes@example.com
git -C "$TMP/themes-src" config user.name Themes
printf 'theme_format=1\n' > "$TMP/themes-src/THEME_FORMAT"
printf 'themes/\n' > "$REPO/.gitignore"
git -C "$TMP/themes-src" add -A
git -C "$TMP/themes-src" commit -qm themes
THEMES_PIN="$(git -C "$TMP/themes-src" rev-parse HEAD)"
mkdir -p "$REPO/packaging"
printf '%s\n' "$THEMES_PIN" > "$REPO/packaging/themes.commit"
export VB_THEMES_REPO="$TMP/themes-src"
cat > "$REPO/migrations/100-update-recovery.sh" << EOF
#!/bin/bash
printf 'ran\n' >> "$TMP/update-migration"
EOF
chmod +x "$REPO/migrations/100-update-recovery.sh"

cat > "$REPO/src/apps/fake/Makefile" << 'EOF'
COMPONENT_DIR := $(abspath $(dir $(lastword $(MAKEFILE_LIST))))
COMPONENT_ID := apps/fake
COMPONENT_PROTOCOL := 1
COMPONENT_PROBE := 1
COMPONENT_EXECUTABLES := fake-daemon
COMPONENT_BUNDLE := fake
COMPONENT_BUNDLE_QML := qml
COMPONENT_SOURCE_PATHS := .
PKG_DEPS := fake
include ../../build/component.mk

STAGE_QML := $(BUILD_DIR)/qml

.PHONY: stage-qml
all: $(BIN_DIR)/fake-daemon stage-qml
$(BIN_DIR)/fake-daemon: src/main.cpp Makefile
	@mkdir -p $(@D)
	$(CXX) -O2 -o $@ $<

stage-qml:
	@mkdir -p $(STAGE_QML)
	rm -rf $(STAGE_QML)/FakeApp
	cp -a $(COMPONENT_DIR)/qml/FakeApp $(STAGE_QML)/FakeApp
EOF

cat > "$REPO/src/apps/fake/src/main.cpp" << 'EOF'
#include <cstdio>
int main() { std::puts(R"({"event":"ready","protocol":1})"); return 0; }
EOF

cat > "$FAKE_BIN/pkg-config" << 'EOF'
#!/bin/sh
case "$1" in
  --exists) exit 0 ;;
  --modversion) printf '%s\n' "${FAKE_PKG_VERSION:-1.0}" ;;
  *) exit 0 ;;
esac
EOF
chmod +x "$FAKE_BIN/pkg-config"

# The migration removes retired packages and installs the native runtime
# packages. Keep the host untouched: the fake host records transactions and
# reports only the seeded set as installed.
cat > "$TMP/pacman-state" << 'EOF'
thunar
thunar-archive-plugin
thunar-volman
xarchiver
lrzip
unrar
unzip
lhasa
lzip
lzop
7zip
arj
zip
gcc
make
pkgconf
qt6-base
EOF
cat > "$FAKE_BIN/pacman" << EOF
#!/bin/sh
case "\$1" in
  -Qq)
    grep -qx -- "\$2" "$TMP/pacman-state" 2> /dev/null
    exit \$?
    ;;
  -Rns)
    echo "\$*" >> "$TMP/pacman-removed"
    shift
    for package in "\$@"; do
      case "\$package" in --*) continue ;; esac
      grep -vx -- "\$package" "$TMP/pacman-state" > "$TMP/pacman-state.next"
      mv "$TMP/pacman-state.next" "$TMP/pacman-state"
    done
    ;;
  -S)
    echo "\$*" >> "$TMP/pacman-installed"
    shift
    for package in "\$@"; do
      case "\$package" in --*) continue ;; esac
      grep -qx -- "\$package" "$TMP/pacman-state" ||
        echo "\$package" >> "$TMP/pacman-state"
    done
    ;;
esac
EOF
cat > "$FAKE_BIN/sudo" << EOF
#!/bin/sh
if [ "\$1" = "-n" ]; then
  shift
  [ -e "$TMP/sudo-blocked" ] && exit 1
  exec "\$@"
fi
if [ "\$1" = "-v" ]; then
  echo "sudo -v" >> "$TMP/sudo-primed"
  [ -e "$TMP/sudo-deny" ] && exit 1
  rm -f "$TMP/sudo-blocked"
  exit 0
fi
exec "\$@"
EOF
chmod +x "$FAKE_BIN/pacman" "$FAKE_BIN/sudo"

git -C "$REPO" init -q
git -C "$REPO" config user.email test@example.com
git -C "$REPO" config user.name Test
git -C "$REPO" add -A
git -C "$REPO" commit -qm initial
git init --bare -q "$TMP/remote.git"
git -C "$TMP/remote.git" symbolic-ref HEAD refs/heads/master
git -C "$REPO" remote add origin "$TMP/remote.git"
git -C "$REPO" push -q -u origin master

export FAKE_PKG_VERSION=1.0
export TEST_LOCK_TIMEOUT=300
export VB_STATE=""

run_native() {
  HOME="$FAKE_HOME" \
    VIBRANIUM="$REPO" \
    VIBRANIUM_RUNTIME="$FAKE_RUNTIME" \
    VIBRANIUM_NATIVE_ROOT="$TMP/native" \
    VIBRANIUM_NATIVE_CACHE="$TMP/cache" \
    VIBRANIUM_NATIVE_STATE="$TMP/state/native" \
    VIBRANIUM_STATE="${VB_STATE:-$TMP/state}" \
    VB_LOCK_TIMEOUT="$TEST_LOCK_TIMEOUT" \
    VB_NATIVE_ACTIVATION_RELOAD=0 \
    PKG_CONFIG="$FAKE_BIN/pkg-config" \
    VB_NATIVE_JOBS=1 \
    "$VIBRANIUM_BIN/vb-native" "$@"
}

current_generation() {
  readlink -f "$TMP/native/current" 2> /dev/null || true
}

current_target() {
  cat "$TMP/native/current/target" 2> /dev/null || true
}

t_section "a shell that has not reloaded UWSM"
t_status "vb-native derives the new native paths and reports status" 0 \
  env -u VIBRANIUM_NATIVE_ROOT -u VIBRANIUM_NATIVE_CACHE \
  HOME="$FAKE_HOME" VIBRANIUM="$REPO" VIBRANIUM_RUNTIME="$FAKE_RUNTIME" \
  VIBRANIUM_STATE="$TMP/state" VIBRANIUM_NATIVE_STATE="$TMP/state/native" \
  XDG_DATA_HOME="$TMP/xdg-data" XDG_CACHE_HOME="$TMP/xdg-cache" \
  "$VIBRANIUM_BIN/vb-native" status

t_section "build updates the spinner line"
BUILD_STATUS=0
BUILD_OUT=$(run_native build --force 2>&1) || BUILD_STATUS=$?
t_eq "the build succeeds" "0" "$BUILD_STATUS"
t_eq "the build leaves one line" "1" "$(printf '%s\n' "$BUILD_OUT" | wc -l | tr -d ' ')"
t_contains "the build shares the prefix" "[*]" "$BUILD_OUT"
t_contains "the build reports completion" "Built" "$BUILD_OUT"
t_contains "the build names the target" "apps/fake" "$BUILD_OUT"
t_match "the build reports elapsed seconds" \
  '\[[0-9]+ seconds\]|\[[0-9]+m [0-9]+s\]' "$BUILD_OUT"
t_not_contains "the build has no separate progress line" "Building" "$BUILD_OUT"
t_not_contains "the build prints no artifact path" "->" "$BUILD_OUT"

t_section "a piped build still spins on the terminal"
if command -v script > /dev/null; then
  cat > "$TMP/piped-build.sh" << EOF
#!/bin/bash
"$VIBRANIUM_BIN/vb-native" build --force 2>&1 | tee "$TMP/tee.out" | while IFS= read -r line || [[ -n "\$line" ]]; do printf '%s\n' "\$line"; done
EOF
  PIPED_STATUS=0
  PIPED_OUT=$(script -qec \
    "env HOME='$FAKE_HOME' VIBRANIUM='$REPO' VIBRANIUM_RUNTIME='$FAKE_RUNTIME' \
VIBRANIUM_NATIVE_ROOT='$TMP/native' VIBRANIUM_NATIVE_CACHE='$TMP/cache' \
VIBRANIUM_NATIVE_STATE='$TMP/state/native' VIBRANIUM_STATE='$TMP/state' \
PKG_CONFIG='$FAKE_BIN/pkg-config' VB_NATIVE_JOBS=1 PATH='$FAKE_BIN:$VIBRANIUM_BIN:$PATH' \
bash '$TMP/piped-build.sh'" /dev/null 2>&1) || PIPED_STATUS=$?
  t_eq "the piped build succeeds" "0" "$PIPED_STATUS"
  t_contains "the piped build shows the live spinner on the terminal" "Building" "$PIPED_OUT"
  t_contains "the piped build reports completion on the terminal" "Built" "$PIPED_OUT"
  t_contains "the tee capture keeps the finished build line" "Built" "$(<"$TMP/tee.out")"
  t_not_contains "the tee capture carries no spinner frames" "Building" "$(<"$TMP/tee.out")"
  t_not_contains "the tee capture carries no carriage returns" $'\r' "$(<"$TMP/tee.out")"
else
  t_skip "a piped build still spins on the terminal" "script is unavailable"
fi

t_section "prepare, commit and verify"
t_status "prepare builds and validates a generation" 0 run_native prepare HEAD
t_file "the pending file records the target" "$TMP/state/native/native-pending.json"
t_no_file "prepare stages no tree under the build cache" "$TMP/cache/stage"
t_eq "prepare stages directly under the install root" "1" \
  "$(find "$TMP/native/.staging" -mindepth 1 -maxdepth 1 -type d 2> /dev/null | wc -l | tr -d ' ')"
COMMIT_OUTPUT="$(run_native commit HEAD 2>&1)"
COMMIT_STATUS=$?
t_eq "commit installs the prepared generation" 0 "$COMMIT_STATUS"
t_no_file "commit removes the install staging directory" "$TMP/native/.staging"
t_contains "commit announces the installed generation with the shared prefix" "Installed" "$COMMIT_OUTPUT"
t_not_contains "commit replaces the installing line" "Installing" "$COMMIT_OUTPUT"
t_status "verify accepts the installed runtime" 0 run_native verify --required HEAD
t_file "the executable is in the current generation" "$TMP/native/current/bin/fake-daemon"
t_contains "the build tree executable keeps its symbol table" ".symtab" \
  "$(readelf -W -S "$TMP/cache/build/apps__fake/bin/fake-daemon")"
t_not_contains "the installed executable has no debug sections" ".debug" \
  "$(readelf -W -S "$TMP/native/current/bin/fake-daemon")"
t_not_contains "the installed executable has no symbol table" ".symtab" \
  "$(readelf -W -S "$TMP/native/current/bin/fake-daemon")"
t_file "the stable PATH symlink points at current" "$FAKE_HOME/.local/bin/vibranium/fake-daemon"
t_eq "the generation records its target" "$(git -C "$REPO" rev-parse HEAD)" "$(current_target)"

t_section "missing artifacts are repaired"
GENERATION="$(current_generation)"
rm -f "$GENERATION/bin/fake-daemon"
t_status "verify rejects a missing executable" 1 run_native verify --required HEAD
t_status "reconcile repairs it" 0 run_native reconcile HEAD
t_status "the repaired runtime verifies" 0 run_native verify --required HEAD

t_section "user executables are never shadowed"
LINK="$FAKE_HOME/.local/bin/vibranium/fake-daemon"
rm -f "$LINK"
printf 'user binary\n' > "$LINK"
t_status "prepare a replacement" 0 run_native prepare HEAD
BEFORE="$(current_generation)"
t_status "commit fails on an executable collision" 1 run_native commit HEAD
t_eq "the colliding install did not switch current" "$BEFORE" "$(current_generation)"
rm -f "$LINK"
t_status "reconcile restores the managed link" 0 run_native reconcile HEAD
t_status "the restored link verifies" 0 run_native verify --required HEAD


t_section "protocol mismatches never become current"
BEFORE="$(current_generation)"
sed -i 's/"protocol":1/"protocol":2/' "$REPO/src/apps/fake/src/main.cpp"
git -C "$REPO" add -A
git -C "$REPO" commit -qm protocol-mismatch
t_status "prepare rejects an incompatible protocol" 1 run_native prepare HEAD
t_eq "the old generation remains current" "$BEFORE" "$(current_generation)"
sed -i 's/"protocol":2/"protocol":1/' "$REPO/src/apps/fake/src/main.cpp"
git -C "$REPO" add -A
git -C "$REPO" commit -qm protocol-fixed
t_status "the fixed target installs" 0 run_native reconcile HEAD
t_status "the fixed target verifies" 0 run_native verify --required HEAD

t_section "dependency and source changes invalidate the fingerprint"
BEFORE="$(current_generation)"
export FAKE_PKG_VERSION=2.0
t_status "a package version change rebuilds" 0 run_native reconcile HEAD
export FAKE_PKG_VERSION=1.0
t_ne "the fingerprint change creates a new generation" "$BEFORE" "$(current_generation)"
t_status "the rebuilt runtime verifies" 0 run_native verify --required HEAD

t_section "unrelated files do not rebuild a component"
fake_fp() {
  PKG_CONFIG="$FAKE_BIN/pkg-config" \
    make -s --no-print-directory -C "$REPO/src/apps/fake" "$@"
}
FP_BEFORE="$(fake_fp fingerprint)"
BFP_BEFORE="$(fake_fp build-fingerprint)"
printf '# Fake component\n' > "$REPO/src/apps/fake/ARCHITECTURE.md"
t_eq "a documentation change keeps the full fingerprint" \
  "$FP_BEFORE" "$(fake_fp fingerprint)"
t_eq "a documentation change keeps the build fingerprint" \
  "$BFP_BEFORE" "$(fake_fp build-fingerprint)"
DOCS_OUT="$(run_native build 2>&1)"
t_contains "documentation leaves the build up to date" "Up to date" "$DOCS_OUT"
INODE_BEFORE="$(stat -c %i "$REPO/src/apps/fake/build/bin/fake-daemon")"
printf '// Main v2\nimport QtQuick\nItem {}\n' > "$REPO/src/apps/fake/qml/FakeApp/Main.qml"
t_ne "a QML change changes the full fingerprint" \
  "$FP_BEFORE" "$(fake_fp fingerprint)"
t_eq "a QML change keeps the build fingerprint" \
  "$BFP_BEFORE" "$(fake_fp build-fingerprint)"
QML_OUT="$(run_native build 2>&1)"
t_contains "a QML change refreshes the payload instead of recompiling" \
  "Refreshed" "$QML_OUT"
t_eq "the binary was not recompiled" \
  "$INODE_BEFORE" "$(stat -c %i "$REPO/src/apps/fake/build/bin/fake-daemon")"
t_contains "the staged QML payload refreshed" "Main v2" \
  "$(<"$REPO/src/apps/fake/build/qml/FakeApp/Main.qml")"
# Settle the cache build at the restored package version first: the cache
# still holds the 2.0 build, so an install here would legitimately rebuild.
t_status "settle the cache build" 0 run_native reconcile HEAD
GEN_BEFORE_QML="$(current_generation)"
CACHE_INODE_BEFORE="$(stat -c %i "$TMP/cache/build/apps__fake/bin/fake-daemon")"
t_status "install picks up a QML-only change" 0 run_native install
t_ne "a QML-only change installs a new generation" \
  "$GEN_BEFORE_QML" "$(current_generation)"
t_contains "the installed generation carries the new QML" "Main v2" \
  "$(<"$TMP/native/current/qml/FakeApp/Main.qml")"
t_eq "the cache binary was not recompiled on refresh" \
  "$CACHE_INODE_BEFORE" "$(stat -c %i "$TMP/cache/build/apps__fake/bin/fake-daemon")"
mkdir -p "$REPO/src/apps/fake/share" "$REPO/data/system/systemd/user"
printf '[D-BUS Service]\nName=org.vibranium.Fake\nExec=@EXECUTABLE@\nSystemdService=app-org.vibranium.Fake.service\n' \
  > "$REPO/src/apps/fake/share/org.vibranium.Fake.service"
printf '[Unit]\nDescription=one\n' \
  > "$REPO/data/system/systemd/user/app-org.vibranium.Fake.service"
BFP_UNIT="$(fake_fp build-fingerprint)"
printf '[Unit]\nDescription=two\n' \
  > "$REPO/data/system/systemd/user/app-org.vibranium.Fake.service"
t_ne "a systemd unit change changes the build fingerprint" \
  "$BFP_UNIT" "$(fake_fp build-fingerprint)"
git -C "$REPO" checkout -- src/apps/fake/qml/FakeApp/Main.qml
rm -rf "$REPO/src/apps/fake/ARCHITECTURE.md" \
  "$REPO/src/apps/fake/share" "$REPO/data/skel/config"

# A build fingerprint persisted by the new rules is needed before the next
# reuse check; settle the dev build directory back to the clean source tree.
run_native build > /dev/null 2>&1 || true

t_section "a moved checkout refuses a stale commit"
t_status "prepare the old target" 0 run_native prepare HEAD
git -C "$REPO" commit --allow-empty -qm moved
BEFORE="$(current_generation)"
t_status "commit refuses when HEAD moved" 1 run_native commit HEAD
t_eq "the current generation did not change" "$BEFORE" "$(current_generation)"
t_status "reconcile installs the new HEAD" 0 run_native reconcile HEAD

t_section "a failed build leaves the current runtime intact"
BEFORE="$(current_generation)"
printf '\n#error deliberate\n' >> "$REPO/src/apps/fake/src/main.cpp"
git -C "$REPO" add -A
git -C "$REPO" commit -qm broken
t_status "reconcile fails on a broken component" 1 run_native reconcile HEAD
t_eq "the current generation survived" "$BEFORE" "$(current_generation)"
git -C "$REPO" reset --hard HEAD~1 -q
t_status "reconcile recovers after the source is fixed" 0 run_native reconcile HEAD

t_section "locks are keyed by the native root, not the state directory"
t_status "prepare for the lock test" 0 run_native prepare HEAD
exec {hold_fd}> "$TMP/native/.lock"
flock "$hold_fd"
export VB_STATE="$TMP/state-other"
export TEST_LOCK_TIMEOUT=1
t_status "a different state override still contends" 1 run_native commit HEAD
export VB_STATE=""
export TEST_LOCK_TIMEOUT=300
flock -u "$hold_fd"
exec {hold_fd}>&-
t_status "the waiting commit succeeds after release" 0 run_native commit HEAD

exec {update_hold}> "$REPO/.git/vibranium-update.lock"
flock "$update_hold"
t_status "the update lock ignores a state override" 1 env HOME="$FAKE_HOME" VIBRANIUM="$REPO" \
  VIBRANIUM_RUNTIME="$FAKE_RUNTIME" VIBRANIUM_STATE="$TMP/state-other" VB_LOCK_TIMEOUT=1 \
  bash -c 'source "$1/src/commands/vb-lib-core"; vb::lock_update' _ "$VIBRANIUM_DIR"
flock -u "$update_hold"
exec {update_hold}>&-
t_status "the update lock is available after release" 0 env HOME="$FAKE_HOME" VIBRANIUM="$REPO" \
  VIBRANIUM_RUNTIME="$FAKE_RUNTIME" VIBRANIUM_STATE="$TMP/state-other" VB_LOCK_TIMEOUT=1 \
  bash -c 'source "$1/src/commands/vb-lib-core"; vb::lock_update' _ "$VIBRANIUM_DIR"

t_section "a generation used by a process is retained"
IN_USE="$(current_generation)"
cp /bin/sleep "$IN_USE/bin/vb-hold"
"$IN_USE/bin/vb-hold" 30 &
HOLD_PID=$!
git -C "$REPO" commit --allow-empty -qm generation-b
t_status "install a second generation" 0 run_native reconcile HEAD
git -C "$REPO" commit --allow-empty -qm generation-c
t_status "install a third generation" 0 run_native reconcile HEAD
t_file "the generation with a running process is retained" "$IN_USE/bin/vb-hold"
kill "$HOLD_PID" 2> /dev/null || true
wait "$HOLD_PID" 2> /dev/null || true
tail -f "$IN_USE/target" > /dev/null &
TAIL_PID=$!
# Wait for the reader to actually hold the file open instead of guessing how
# long tail needs to start on a loaded machine.
for _ in $(seq 1 300); do
  for fd in "/proc/$TAIL_PID/fd"/*; do
    [[ $(readlink "$fd" 2>/dev/null) == "$IN_USE/target" ]] && break 2
  done
  sleep 0.01
done
t_status "clean keeps a generation with an open resource" 0 run_native clean
t_file "the generation with an open resource is retained" "$IN_USE/target"
kill "$TAIL_PID" 2> /dev/null || true
wait "$TAIL_PID" 2> /dev/null || true
CLEAN_OUTPUT="$(run_native clean 2>&1)"
CLEAN_STATUS=$?
t_eq "clean prunes the released generation" 0 "$CLEAN_STATUS"
t_contains "clean reports the removed generations" "Removed old generations" "$CLEAN_OUTPUT"
t_not_contains "clean replaces the removing line" "Removing old generations" "$CLEAN_OUTPUT"
t_no_file "the released generation is gone" "$IN_USE"

t_section "migration markers are idempotent"
MIG="$TMP/migration-repo"
mkdir -p "$MIG/migrations" "$TMP/migration-state"
cat > "$MIG/migrations/100-test.sh" << EOF
#!/bin/bash
printf 'run\n' >> "$COUNTER"
EOF
chmod +x "$MIG/migrations/100-test.sh"
for _ in 1 2; do
  HOME="$FAKE_HOME" VIBRANIUM="$MIG" VIBRANIUM_RUNTIME="$FAKE_RUNTIME" \
    VIBRANIUM_STATE="$TMP/migration-state" "$VIBRANIUM_BIN/vb-update-migrate" > /dev/null
done
t_eq "a succeeded migration runs once" "1" "$(wc -l < "$COUNTER" | tr -d ' ')"

t_section "UWSM is the single PATH source"
t_contains "UWSM appends the native directory once" \
  'path_add "$HOME/.local/bin/vibranium"' "$(<"$VIBRANIUM_DIR/data/system/uwsm/env")"

for file in "$VIBRANIUM_DIR/data/skel/config/bash/conf.d/01-environment.sh" \
  "$VIBRANIUM_DIR/data/skel/config/zsh/conf.d/01-environment.zsh" \
  "$VIBRANIUM_DIR/data/skel/config/fish/conf.d/03-env.fish"; do
  t_not_contains "the default shell config leaves PATH to UWSM" 'vibranium' "$(cat "$file")"
done

t_section "the base packages match the native File Manager backends"
BASE_PACKAGES="$(grep -v '^[[:space:]]*#' "$VIBRANIUM_DIR/data/system/install/vb-base.pkgs")"
for package in gvfs gvfs-smb gvfs-mtp gvfs-gphoto2 gvfs-afc gvfs-nfs gvfs-dnssd libarchive libzip xz libgit2; do
  t_contains "the base list includes $package" "$package" "$BASE_PACKAGES"
done
for package in lrzip unrar unzip lhasa lzip lzop 7zip arj zip mpv; do
  t_eq "the base list no longer installs $package" "" \
    "$(printf '%s\n' "$BASE_PACKAGES" | grep -x -- "$package")"
done

t_section "a fresh install leaves the clipboard unit to the native build"
UNIT_BIN="$TMP/unit-bin"
mkdir -p "$UNIT_BIN"
cat > "$UNIT_BIN/systemctl" <<EOF
#!/bin/bash
printf 'systemctl %s\n' "\$*" >> "$TMP/unit-calls"
exit 0
EOF
cat > "$UNIT_BIN/sudo" <<'EOF'
#!/bin/bash
"$@"
EOF
chmod +x "$UNIT_BIN/systemctl" "$UNIT_BIN/sudo"
: > "$TMP/unit-calls"
UNIT_STATUS=0
env CHASSIS_TYPE=vm PATH="$UNIT_BIN:$PATH" bash -c '
  helpers::log::info() { :; }
  export -f helpers::log::info
  bash "$1"
' _ "$VIBRANIUM_DIR/data/system/install/post-install/20-systemd.sh" \
  > "$TMP/unit.out" 2>&1 || UNIT_STATUS=$?
t_eq "20-systemd succeeds before the native generation exists" "0" "$UNIT_STATUS"
t_contains "20-systemd enables the shell unit" \
  "systemctl --user enable vibranium-shell" "$(<"$TMP/unit-calls")"
t_contains "20-systemd enables the update timer" \
  "systemctl --user enable vibranium-update.timer" "$(<"$TMP/unit-calls")"
t_contains "20-systemd masks the accessibility bus" \
  "systemctl --user mask at-spi-dbus-bus" "$(<"$TMP/unit-calls")"
t_not_contains "20-systemd leaves clipboard enablement to the native build" \
  "vibranium-clipboard" "$(<"$TMP/unit-calls")"

t_section "the native migration removes the retired file managers"
mkdir -p "$TMP/pkg-home/.config/bash/conf.d" "$TMP/pkg-home/.local/share/applications"
printf '# Managed by Vibranium native PATH. Delete this file to opt out.\n' \
  > "$TMP/pkg-home/.config/bash/conf.d/99-vibranium-native-path.sh"
printf 'user dropin\n' > "$TMP/pkg-home/.config/bash/conf.d/99-vibranium-native-path-user.sh"
printf '[Desktop Entry]\nName=Thunar\n' \
  > "$TMP/pkg-home/.local/share/applications/thunar.desktop"
printf 'NoExtract = usr/share/foo\nNoExtract = usr/lib/thunarx-3/thunar-wallpaper-plugin.so\n' \
  > "$TMP/pkg-pacman.conf"
: > "$TMP/pacman-removed"
HOME="$TMP/pkg-home" XDG_CONFIG_HOME="$TMP/pkg-home/.config" \
  XDG_DATA_HOME="$TMP/pkg-home/.local/share" VIBRANIUM="$REPO" VIBRANIUM_STATE="$TMP/pkg-state" \
  XDG_CACHE_HOME="$TMP/pkg-cache" PACMAN_CONF="$TMP/pkg-pacman.conf" \
  PATH="$FAKE_BIN:$VIBRANIUM_BIN:$PATH" \
  PKG_CONFIG="$FAKE_BIN/pkg-config" VB_NATIVE_JOBS=1 \
  bash "$VIBRANIUM_DIR/migrations/1796849601.sh" > /dev/null 2>&1 || true
t_eq "all retired packages are removed in one protected transaction" \
  "-Rns --noconfirm thunar thunar-archive-plugin thunar-volman xarchiver lrzip unrar unzip lhasa lzip lzop 7zip arj zip" \
  "$(tail -n 1 "$TMP/pacman-removed")"

t_contains "the missing runtime packages are installed in one transaction" \
  "-S --needed --noconfirm libarchive libzip xz libvips ffmpegthumbnailer cups gvfs gvfs-smb gvfs-mtp gvfs-gphoto2 gvfs-afc gvfs-nfs gvfs-dnssd" \
  "$(<"$TMP/pacman-installed")"
t_no_file "the superseded PATH drop-in is removed" \
  "$TMP/pkg-home/.config/bash/conf.d/99-vibranium-native-path.sh"
t_file "an unmanaged lookalike is kept" \
  "$TMP/pkg-home/.config/bash/conf.d/99-vibranium-native-path-user.sh"
t_no_file "the copied Thunar launcher is removed" \
  "$TMP/pkg-home/.local/share/applications/thunar.desktop"
t_not_contains "the stale pacman NoExtract rule is removed" \
  "thunar-wallpaper-plugin" "$(<"$TMP/pkg-pacman.conf")"
t_contains "other pacman NoExtract entries survive" \
  "usr/share/foo" "$(<"$TMP/pkg-pacman.conf")"

t_section "the native migration primes sudo once"
if command -v script > /dev/null; then
  printf 'thunar\nzip\n' >> "$TMP/pacman-state"
  grep -vx -e '^libvips$' -e '^gvfs-smb$' "$TMP/pacman-state" \
    > "$TMP/pacman-state.next"
  mv "$TMP/pacman-state.next" "$TMP/pacman-state"
  printf 'NoExtract = usr/share/foo\nNoExtract = usr/lib/thunarx-3/thunar-wallpaper-plugin.so\n' \
    > "$TMP/pkg-pacman.conf"
  printf '[Desktop Entry]\nName=Thunar\n' \
    > "$TMP/pkg-home/.local/share/applications/thunar.desktop"
  : > "$TMP/pacman-removed"
  : > "$TMP/pacman-installed"
  : > "$TMP/sudo-primed"
  touch "$TMP/sudo-blocked"
  PRIME_STATUS=0
  PRIME_OUT=$(script -qec \
    "env HOME='$TMP/pkg-home' XDG_CONFIG_HOME='$TMP/pkg-home/.config' \
XDG_DATA_HOME='$TMP/pkg-home/.local/share' VIBRANIUM='$REPO' \
VIBRANIUM_STATE='$TMP/pkg-state' XDG_CACHE_HOME='$TMP/pkg-cache' \
PACMAN_CONF='$TMP/pkg-pacman.conf' PATH='$FAKE_BIN:$VIBRANIUM_BIN:$PATH' \
PKG_CONFIG='$FAKE_BIN/pkg-config' VB_NATIVE_JOBS=1 \
bash '$VIBRANIUM_DIR/migrations/1796849601.sh'" /dev/null 2>&1) || PRIME_STATUS=$?
  t_eq "the primed migration succeeds" "0" "$PRIME_STATUS"
  t_eq "sudo is primed exactly once" "1" \
    "$(wc -l < "$TMP/sudo-primed" | tr -d ' ')"
  t_no_file "priming clears the blocked credential" "$TMP/sudo-blocked"
  t_contains "the prompt announces sudo before asking" \
    "sudo is needed" "$PRIME_OUT"
  t_not_contains "no raw sudo credential error leaks" \
    "a password is required" "$PRIME_OUT"
  t_eq "retired packages are removed after priming" \
    "-Rns --noconfirm thunar zip" "$(tail -n 1 "$TMP/pacman-removed")"
  t_eq "missing runtime packages are installed after priming" \
    "-S --needed --noconfirm libvips gvfs-smb" "$(<"$TMP/pacman-installed")"
  t_not_contains "the stale pacman NoExtract rule is removed after priming" \
    "thunar-wallpaper-plugin" "$(<"$TMP/pkg-pacman.conf")"
  t_no_file "the copied Thunar launcher is removed after priming" \
    "$TMP/pkg-home/.local/share/applications/thunar.desktop"
else
  t_skip "the migration primes sudo under a terminal" "script is unavailable"
fi

t_section "the native migration without usable sudo names the manual repair"
printf 'thunar\n' >> "$TMP/pacman-state"
grep -vx -e '^libvips$' "$TMP/pacman-state" > "$TMP/pacman-state.next"
mv "$TMP/pacman-state.next" "$TMP/pacman-state"
printf 'NoExtract = usr/share/foo\nNoExtract = usr/lib/thunarx-3/thunar-wallpaper-plugin.so\n' \
  > "$TMP/pkg-pacman.conf"
: > "$TMP/pacman-removed"
: > "$TMP/pacman-installed"
touch "$TMP/sudo-blocked" "$TMP/sudo-deny"
DENY_STATUS=0
DENY_OUT=$(HOME="$TMP/pkg-home" XDG_CONFIG_HOME="$TMP/pkg-home/.config" \
  XDG_DATA_HOME="$TMP/pkg-home/.local/share" VIBRANIUM="$REPO" \
  VIBRANIUM_STATE="$TMP/pkg-state" XDG_CACHE_HOME="$TMP/pkg-cache" \
  PACMAN_CONF="$TMP/pkg-pacman.conf" \
  PATH="$FAKE_BIN:$VIBRANIUM_BIN:$PATH" PKG_CONFIG="$FAKE_BIN/pkg-config" \
  VB_NATIVE_JOBS=1 bash "$VIBRANIUM_DIR/migrations/1796849601.sh" 2>&1) || DENY_STATUS=$?
rm -f "$TMP/sudo-blocked" "$TMP/sudo-deny"
t_eq "missing runtime packages fail the migration without sudo" \
  "1" "$DENY_STATUS"
t_eq "no transaction runs on unprimed sudo" \
  "" "$(<"$TMP/pacman-removed")$(<"$TMP/pacman-installed")"
t_contains "the manual install command is named" \
  "sudo pacman -S --needed libvips" "$DENY_OUT"
t_not_contains "no raw sudo credential error leaks" \
  "a password is required" "$DENY_OUT"
t_contains "the stale pacman NoExtract rule is left named, not half-edited" \
  "thunar-wallpaper-plugin" "$(<"$TMP/pkg-pacman.conf")"

t_section "an up-to-date update recovers a pending reload"
git -C "$REPO" push -q -f origin HEAD:master
git -C "$REPO" fetch -q origin
UPDATE_STATE="$TMP/update-state"
mkdir -p "$UPDATE_STATE"
printf '{"version":1,"phase":"reloading","target":"%s"}\n' \
  "$(git -C "$REPO" rev-parse HEAD)" > "$UPDATE_STATE/pending.json"
: > "$TMP/update-migration"
cat > "$FAKE_BIN/vb-cmd-reload" << EOF
#!/bin/bash
touch "$TMP/update-reloaded"
EOF
cat > "$FAKE_BIN/vb-theme-set" << 'EOF'
#!/bin/bash
exit 0
EOF
chmod +x "$FAKE_BIN/vb-cmd-reload" "$FAKE_BIN/vb-theme-set"
PTY_STATUS=0
env HOME="$FAKE_HOME" VIBRANIUM="$REPO" VIBRANIUM_RUNTIME="$FAKE_RUNTIME" \
  VIBRANIUM_NATIVE_ROOT="$TMP/native" VIBRANIUM_NATIVE_CACHE="$TMP/cache" \
  VIBRANIUM_STATE="$UPDATE_STATE" VB_LOCK_TIMEOUT=5 PKG_CONFIG="$FAKE_BIN/pkg-config" \
  VB_NATIVE_JOBS=1 PATH="$FAKE_BIN:$VIBRANIUM_BIN:$PATH" TERM=xterm \
  python3 - "$VIBRANIUM_BIN/vb-update" "$TMP/update.log" << 'PY' || PTY_STATUS=$?
import errno, os, pty, select, sys, time

cmd, log_path = sys.argv[1:3]
log = open(log_path, "wb")
pid, fd = pty.fork()
if pid == 0:
    os.execv(cmd, [os.path.basename(cmd)])

buffer = b""
def read_until(needle, timeout=60):
    global buffer
    deadline = time.time() + timeout
    while needle not in buffer:
        left = deadline - time.time()
        if left <= 0:
            sys.stderr.write("timeout waiting for %r; recent output: %r\n" % (needle, buffer[-2000:]))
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
        sys.stderr.write("missing %r; recent output: %r\n" % (needle, buffer[-2000:]))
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
_, status = os.waitpid(pid, 0)
sys.exit(os.waitstatus_to_exitcode(status))
PY
if ((PTY_STATUS != 0)); then
  t_note "up-to-date update output: $(tail -20 "$TMP/update.log" | tr -d '\r' | tr '\n' ' ')"
fi
t_eq "the up-to-date update completed" 0 "$PTY_STATUS"
t_contains "native reconciliation reported no change" "Native unchanged" \
  "$(cat "$TMP/update.log")"
for _ in {1..50}; do
  [[ -f "$TMP/update-reloaded" ]] && break
  sleep 0.1
done
t_file "the pending reload reached the shell reload command" "$TMP/update-reloaded"
t_no_file "the recovered lifecycle file was cleared" "$UPDATE_STATE/pending.json"
t_eq "the interrupted migration ran once" 1 "$(wc -l < "$TMP/update-migration" | tr -d ' ')"
t_eq "the native runtime still targets the checked-out commit" \
  "$(git -C "$REPO" rev-parse HEAD)" "$(cat "$TMP/native/current/target")"

t_section "first rollout under the old updater"
mkdir -p "$TMP/rollout-home"
t_status "the migration builds a runtime without the new UWSM paths" 0 \
  env -u VIBRANIUM_NATIVE_ROOT -u VIBRANIUM_NATIVE_CACHE \
  HOME="$TMP/rollout-home" VIBRANIUM="$REPO" VIBRANIUM_RUNTIME="$FAKE_RUNTIME" \
  VIBRANIUM_STATE="$TMP/rollout-state" XDG_DATA_HOME="$TMP/rollout-data" \
  XDG_CACHE_HOME="$TMP/rollout-cache" PKG_CONFIG="$FAKE_BIN/pkg-config" \
  PATH="$FAKE_BIN:$VIBRANIUM_BIN:$PATH" VB_NATIVE_JOBS=1 \
  bash "$VIBRANIUM_DIR/migrations/1796849601.sh"
t_eq "the first-rollout generation targets HEAD" "$(git -C "$REPO" rev-parse HEAD)" \
  "$(cat "$TMP/rollout-home/.local/lib/vibranium/current/target")"
t_file "the first-rollout generation has the executable" \
  "$TMP/rollout-home/.local/lib/vibranium/current/bin/fake-daemon"
mkdir -p "$TMP/no-qt"
cat > "$TMP/no-qt/pkg-config" << 'EOF'
#!/bin/sh
exit 1
EOF
chmod +x "$TMP/no-qt/pkg-config"
t_status "a missing Qt toolchain fails the migration for the old runner" 1 \
  env -u VIBRANIUM_NATIVE_ROOT -u VIBRANIUM_NATIVE_CACHE \
  HOME="$TMP/rollout-home" VIBRANIUM="$REPO" VIBRANIUM_RUNTIME="$FAKE_RUNTIME" \
  VIBRANIUM_STATE="$TMP/rollout-state" XDG_DATA_HOME="$TMP/rollout-data" \
  XDG_CACHE_HOME="$TMP/rollout-cache" \
  PATH="$TMP/no-qt:$FAKE_BIN:$VIBRANIUM_BIN:$PATH" VB_NATIVE_JOBS=1 \
  bash "$VIBRANIUM_DIR/migrations/1796849601.sh"

t_section "a developer installs from a dirty worktree"
sed -i 's/"protocol":1/"protocol":1,"dirty":true/' "$REPO/src/apps/fake/src/main.cpp"
t_status "install accepts uncommitted source" 0 run_native install
t_eq "the installed generation records the working tree" "worktree" "$(current_target)"
t_eq "the uncommitted edit is still in the worktree" "1" \
  "$(git -C "$REPO" status --porcelain | wc -l | tr -d ' ')"
t_contains "the installed executable carries the uncommitted change" '"dirty":true' \
  "$("$TMP/native/current/bin/fake-daemon")"
t_status "the working-tree generation verifies" 0 run_native verify --required
t_status "a forced install rebuilds the same worktree" 0 run_native install --force

# Its target is deliberately not a commit, so an explicit target must not
# silently accept it.
t_status "verify rejects a mismatched explicit target" 1 \
  run_native verify "$(git -C "$REPO" rev-parse HEAD)"

git -C "$REPO" checkout -- src/apps/fake/src/main.cpp
t_status "reconcile returns to a commit-targeted generation" 0 run_native reconcile HEAD
t_status "the committed runtime verifies" 0 run_native verify --required HEAD

t_section "a prepared generation stages the materialized themes"
mkdir -p "$REPO/src/services/vibranium/src" "$REPO/shell/common/settings" \
  "$REPO/data/templates" "$REPO/data/hypr/animations" "$REPO/themes/alpha"
printf 'theme_format=1\n' > "$REPO/themes/THEME_FORMAT"
printf 'name = Alpha\n' > "$REPO/themes/alpha/theme.info"
printf '%s\n' \
  'COMPONENT_DIR := $(abspath $(dir $(lastword $(MAKEFILE_LIST))))' \
  'COMPONENT_ID := services/vibranium' 'COMPONENT_PROTOCOL := 0' \
  'COMPONENT_PROBE := 0' 'COMPONENT_EXECUTABLES := vibranium' \
  'COMPONENT_SOURCE_PATHS := .' 'include ../../build/component.mk' '' \
  'all: $(BIN_DIR)/vibranium' \
  '$(BIN_DIR)/vibranium: src/main.cpp Makefile' '	@mkdir -p $(@D)' \
  '	$(CXX) -O2 -o $@ $<' > "$REPO/src/services/vibranium/Makefile"
printf 'int main() { return 0; }\n' > "$REPO/src/services/vibranium/src/main.cpp"
printf '{}\n' > "$REPO/shell/common/settings/catalog.jsonc"
printf 'template\n' > "$REPO/data/templates/example.tpl"
printf 'animation\n' > "$REPO/data/hypr/animations/example.lua"
git -C "$REPO" add -A
git -C "$REPO" commit -qm theme-service
t_status "prepare builds a generation with daemon assets and themes" 0 run_native prepare HEAD
t_status "commit installs the theme-bearing generation" 0 run_native commit HEAD
t_file "the generation carries the materialized themes" "$TMP/native/current/share/vibranium/themes/THEME_FORMAT"
t_eq "the staged theme keeps its metadata" "0" \
  "$(cmp -s "$REPO/themes/alpha/theme.info" "$TMP/native/current/share/vibranium/themes/alpha/theme.info"; echo $?)"
t_file "the generation carries the tracked daemon assets" "$TMP/native/current/share/vibranium/default/themed/example.tpl"

t_section "the removal spinner is visible with a color preference"
if command -v script > /dev/null; then
  mkdir -p "$TMP/native/generations/old-spinner"
  printf 'old\n' > "$TMP/native/generations/old-spinner/marker"
  SPINNER_OUT=$(NO_COLOR=1 script -qec \
    "env HOME='$FAKE_HOME' VIBRANIUM='$REPO' VIBRANIUM_RUNTIME='$FAKE_RUNTIME' \
VIBRANIUM_NATIVE_ROOT='$TMP/native' VIBRANIUM_NATIVE_CACHE='$TMP/cache' \
VIBRANIUM_STATE='$TMP/state' PATH='$FAKE_BIN:$VIBRANIUM_BIN:$PATH' \
'$VIBRANIUM_BIN/vb-native' clean" /dev/null 2>&1)
  t_contains "NO_COLOR does not hide the removal spinner" "Removing old generations" "$SPINNER_OUT"
else
  t_skip "NO_COLOR does not hide the removal spinner" "script is unavailable"
fi

# The remove must happen before the summary, which is the suite's last line.
t_summary
