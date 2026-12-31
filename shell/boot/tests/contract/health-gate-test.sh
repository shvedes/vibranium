#!/bin/bash
_HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [[ -z ${VB_REPO_ROOT:-} ]]; then
  VB_REPO_ROOT="$(cd "$_HERE"/../../../.. && pwd)"
  export VB_REPO_ROOT
fi
# Suite: static/health-gate - a newly installed generation is on trial until
# the shell reaches the played entrance. The shell unit's stop hook counts
# failed starts; three within two minutes roll back to previous and restart
# the shell once with the previous generation's activation files and drop-in.

source "$VB_REPO_ROOT/tests/shell/lib/lib.sh"
source "$VB_REPO_ROOT/tests/shell/lib/harness.sh"

t_init "health-gate" "trial confirm, stop-hook counter, three-failure rollback and restart"

require_tools bash flock grep date readlink sed timeout wc

TMP="$(mktemp -d "${TMPDIR:-/tmp}/vb-health-gate.XXXXXX")"
trap_add 'rm -rf "$TMP"'
ROOT="$TMP/native"
STATE="$TMP/state/native"
FAKE_HOME="$TMP/home"
FAKE_BIN="$TMP/bin"
REPO="$TMP/repo"
SYSTEMCTL_LOG="$TMP/systemctl.log"

mkdir -p "$ROOT/generations/g1/shell" "$ROOT/generations/g1/qml" \
  "$ROOT/generations/g2/shell" "$ROOT/generations/g2/qml" \
  "$STATE" "$FAKE_HOME/.config" "$FAKE_HOME/.local/share" \
  "$FAKE_HOME/.local/state" "$FAKE_HOME/.cache" "$FAKE_BIN" "$TMP/run" "$REPO/src/commands"
chmod 700 "$TMP/run"

printf 'import QtQuick\nItem {}\n' > "$ROOT/generations/g1/shell/shell.qml"
printf 'import QtQuick\nItem {}\n' > "$ROOT/generations/g2/shell/shell.qml"
ln -s generations/g1 "$ROOT/previous"
ln -s generations/g2 "$ROOT/current"

for script in vb-native vb-lib-cli vb-lib-core; do
  cp -a "$VIBRANIUM_DIR/src/commands/$script" "$REPO/src/commands/$script"
done

cat > "$FAKE_BIN/systemctl" << EOF
#!/bin/sh
printf 'systemctl %s\n' "\$*" >> "$SYSTEMCTL_LOG"
exit 0
EOF
cat > "$FAKE_BIN/busctl" << 'EOF'
#!/bin/sh
exit 0
EOF
chmod +x "$FAKE_BIN/systemctl" "$FAKE_BIN/busctl"
: > "$SYSTEMCTL_LOG"

run_native() {
  HOME="$FAKE_HOME" \
    XDG_CONFIG_HOME="$FAKE_HOME/.config" \
    XDG_DATA_HOME="$FAKE_HOME/.local/share" \
    XDG_STATE_HOME="$FAKE_HOME/.local/state" \
    XDG_CACHE_HOME="$FAKE_HOME/.cache" \
    XDG_RUNTIME_DIR="$TMP/run" \
    VIBRANIUM="$REPO" \
    VIBRANIUM_RUNTIME="$TMP/runtime/vibranium" \
    VIBRANIUM_NATIVE_ROOT="$ROOT" \
    VIBRANIUM_NATIVE_CACHE="$TMP/cache" \
    VIBRANIUM_NATIVE_STATE="$STATE" \
    VIBRANIUM_STATE="$TMP/state" \
    VB_NATIVE_ACTIVATION_RELOAD=1 \
    VB_LOCK_TIMEOUT=5 \
    PATH="$FAKE_BIN:$REPO/src/commands:$PATH" \
    "$REPO/src/commands/vb-native" "$@"
}

current_generation() {
  readlink -f "$ROOT/current" 2>/dev/null || true
}

dropin_value() {
  local key=$1 conf="$FAKE_HOME/.config/systemd/user/vibranium-shell.service.d/generation.conf"
  sed -n "s/^Environment=$key=//p" "$conf" 2>/dev/null | head -n 1
}

set_current() {
  ln -sfn "generations/$1" "$ROOT/current"
}

reset_trial() {
  printf '%s\n' "$1" > "$STATE/trial"
  rm -f "$STATE/shell-failures"
}

t_section "the shell unit counts stopped starts while the generation is on trial"
UNIT="$(<"$VIBRANIUM_DIR/data/system/systemd/user/vibranium-shell.service")"
t_contains "the shell unit has an ExecStopPost hook" \
  'ExecStopPost=%h/.local/lib/vibranium/current/scripts/vb-native shell-exit' "$UNIT"
t_contains "the stop hook executes the staged native script" \
  'current/scripts/vb-native' "$UNIT"

t_section "confirm clears the trial marker after a healthy entrance"
reset_trial g2
printf '101\n' > "$STATE/shell-failures"
run_native confirm > "$TMP/confirm.log" 2>&1
t_eq "confirm succeeds" "0" "$?"
t_no_file "confirm clears the trial marker" "$STATE/trial"
t_no_file "confirm clears the failure counter" "$STATE/shell-failures"
t_eq "confirm keeps current on the trial generation" "$ROOT/generations/g2" \
  "$(current_generation)"
run_native confirm > /dev/null 2>&1
t_eq "confirm is idempotent without a trial" "0" "$?"

t_section "shell-exit outside a trial changes nothing"
rm -f "$STATE/trial" "$STATE/shell-failures"
: > "$SYSTEMCTL_LOG"
run_native shell-exit > /dev/null 2>&1
t_eq "shell-exit without a trial succeeds" "0" "$?"
t_no_file "shell-exit without a trial records no failure" "$STATE/shell-failures"
t_not_contains "shell-exit without a trial does not restart the shell" \
  'restart vibranium-shell' "$(<"$SYSTEMCTL_LOG")"

t_section "three failed starts within two minutes roll back and restart once"
set_current g2
reset_trial g2
: > "$SYSTEMCTL_LOG"
run_native shell-exit > /dev/null 2>&1
t_eq "the first failed start is recorded" "1" \
  "$(wc -l < "$STATE/shell-failures" | tr -d ' ')"
t_eq "the first failed start keeps the trial generation" "$ROOT/generations/g2" \
  "$(current_generation)"
run_native shell-exit > /dev/null 2>&1
t_eq "the second failed start is recorded" "2" \
  "$(wc -l < "$STATE/shell-failures" | tr -d ' ')"
t_not_contains "the first two failed starts do not restart the shell" \
  'restart vibranium-shell' "$(<"$SYSTEMCTL_LOG")"
run_native shell-exit > "$TMP/shell-exit.log" 2>&1
t_eq "the third failed start succeeds" "0" "$?"
t_eq "the third failed start rolls back to previous" "$ROOT/generations/g1" \
  "$(current_generation)"
t_no_file "rollback clears the trial marker" "$STATE/trial"
t_no_file "rollback clears the failure counter" "$STATE/shell-failures"
t_eq "rollback rewrites QS_CONFIG_PATH for the previous generation" \
  "$ROOT/generations/g1/shell" "$(dropin_value QS_CONFIG_PATH)"
t_eq "rollback rewrites QML_IMPORT_PATH for the previous generation" \
  "$ROOT/generations/g1/qml:$ROOT/generations/g1/qml-host" "$(dropin_value QML_IMPORT_PATH)"
t_contains "rollback re-reads the shell unit" \
  'systemctl --user daemon-reload' "$(<"$SYSTEMCTL_LOG")"
t_eq "rollback schedules the shell restart once" "1" \
  "$(grep -c 'restart vibranium-shell' "$SYSTEMCTL_LOG" | tr -d ' ')"

t_section "failures older than two minutes do not count"
set_current g2
reset_trial g2
: > "$SYSTEMCTL_LOG"
NOW=$(date +%s)
printf '%s\n' "$((NOW - 200))" > "$STATE/shell-failures"
run_native shell-exit > /dev/null 2>&1
t_eq "an old failure is pruned before the new one is recorded" "1" \
  "$(wc -l < "$STATE/shell-failures" | tr -d ' ')"
run_native shell-exit > /dev/null 2>&1
t_eq "two recent failures are recorded" "2" \
  "$(wc -l < "$STATE/shell-failures" | tr -d ' ')"
t_eq "old failures do not trigger an early rollback" "$ROOT/generations/g2" \
  "$(current_generation)"
run_native shell-exit > /dev/null 2>&1
t_eq "three recent failures roll back" "$ROOT/generations/g1" \
  "$(current_generation)"

t_section "the shell confirms from the played boot endpoint"
BOOT_QML="$(<"$VIBRANIUM_DIR/shell/boot/Boot.qml")"
t_contains "Boot.qml defines the generation confirm helper" \
  'function _confirmGeneration()' "$BOOT_QML"
t_contains "Boot.qml calls confirm when entrancePlayed fires" \
  'boot._confirmGeneration()' "$BOOT_QML"
t_contains "the confirm command goes through BootConfirm" \
  'BootConfirm.command(' "$BOOT_QML"
t_contains "the confirm call is detached from the boot path" \
  'Exec.detached(argv)' "$BOOT_QML"

t_summary
