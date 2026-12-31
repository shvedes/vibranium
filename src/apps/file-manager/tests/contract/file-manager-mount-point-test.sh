#!/bin/bash
_HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [[ -z ${VB_REPO_ROOT:-} ]]; then
  VB_REPO_ROOT="$(cd "$_HERE"/../../../../.. && pwd)"
  export VB_REPO_ROOT
fi
# Suite: static/file-manager-mount-point - File Manager Set mount point.
# The backend calls UDisks2 and systemd over Qt D-Bus with no privileged
# helper and no child process; the pure header helpers are checked directly,
# and the JSON-lines backend is driven against fake services on a private bus.

source "$VB_REPO_ROOT/tests/shell/lib/lib.sh"
source "$VB_REPO_ROOT/tests/shell/lib/harness.sh"
source "$VB_REPO_ROOT/tests/shell/lib/nativebuild.sh"

t_init "file-manager-mount-point" "File Manager mount-point validation and D-Bus persistence with simulated services"
require_tools c++ dbus-daemon grep make pkg-config python3 sed timeout

FM_BACKEND="$VIBRANIUM_DIR/src/apps/file-manager"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/vb-fm-mountpoint.XXXXXX")"
trap_add 'rm -rf "$TMP"'

BIN="${VB_FILE_MANAGER_HARNESS_BIN:-}"
if [[ -z "$BIN" || ! -x "$BIN" ]]; then
  if native_build "$FM_BACKEND" "$TMP/build" \
      "$VIBRANIUM_DIR/src/lib/ipc" "$VIBRANIUM_DIR/src/build" \
      >"$TMP/build.log" 2>&1; then
    BIN="$TMP/build/tests/file-manager-backend-harness"
    if [[ ! -x "$BIN" ]]; then
      make -s -C "$FM_BACKEND" BUILD_DIR="$TMP/build" backend-harness \
        >>"$TMP/build.log" 2>&1 || true
    fi
    if [[ ! -x "$BIN" ]]; then
      t_no "the File Manager backend harness builds" "$(tail -n 40 "$TMP/build.log")"
      t_summary
      exit 1
    fi
  else
    t_no "the File Manager backend harness builds" "$(tail -n 40 "$TMP/build.log")"
    t_summary
    exit 1
  fi
fi
t_file "the backend harness is executable" "$BIN"
t_true "the privileged helper is removed" test ! -e "$VIBRANIUM_DIR/data/system/extras/usr/local/bin/vb-mount-point"
t_true "the helper polkit policy is removed" test ! -e \
  "$VIBRANIUM_DIR/data/system/extras/usr/share/polkit-1/actions/io.github.shvedes.vibranium.mount-point.policy"
t_true "the helper migration is removed" test ! -e "$VIBRANIUM_DIR/migrations/1799000000.sh"
if grep -Eq "QProcess|startDetached|vb-mount-point" "$FM_BACKEND"/src/deviceservice.cpp "$FM_BACKEND"/src/deviceservice_*.cpp; then
  t_no "mount-point persistence launches no child process" "found process launch in deviceservice.cpp"
else
  t_ok "mount-point persistence launches no child process" ""
fi

UNIT_BIN="$TMP/file-manager-mountpoint-test"
if c++ -std=c++17 -fPIC \
    "$TESTS_SHELL_DIR/fixtures/static/fixtures/file-manager-mountpoint-test.cpp" \
    -I "$FM_BACKEND/src" -o "$UNIT_BIN" \
    $(pkg-config --cflags --libs Qt6Core) >"$TMP/unit-build.log" 2>&1; then
  if output=$("$UNIT_BIN" 2>&1); then
    t_ok "mount-point path, option, identity and escape helpers pass" "$output"
  else
    t_no "mount-point path, option, identity and escape helpers pass" "$output"
  fi
else
  t_no "the mount-point helper unit test compiles" "$(cat "$TMP/unit-build.log")"
fi

if [[ -x "$UNIT_BIN" ]]; then
  if output=$(VB_FM_HARNESS_BIN="$BIN" VB_FM_ESCAPE_HELPER="$UNIT_BIN" \
      python3 -B "$TESTS_SHELL_DIR/fixtures/static/fixtures/file-manager-mount-point.py" 2>&1); then
    t_ok "mount-point backend flows pass against fake D-Bus services" "$(tail -n 4 <<<"$output")"
  else
    t_no "mount-point backend flows pass against fake D-Bus services" "$output"
  fi
fi

t_summary
