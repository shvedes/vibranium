#!/bin/bash
# Suite: package-rollback - crash-safe kept-copy snapshots, the stable session
# launcher/dispatcher, three-failure trial rollback, confirmation markers and
# the named readiness probe.

source "$(dirname "${BASH_SOURCE[0]}")/../../../../tests/shell/lib/lib.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../../../../tests/shell/lib/harness.sh"

t_init "package-rollback" "kept-copy snapshot, launcher trial/rollback and readiness"

require_tools bash env grep mkdir mktemp python3 rm touch

ROOT="$VIBRANIUM_DIR"
SNAPSHOT="$ROOT/packaging/scripts/vb-pkg-snapshot"
LAUNCH="$ROOT/bin/vb-session-launch"
CONFIRM="$ROOT/bin/vb-pkg-confirm"
READY="$ROOT/bin/vb-session-ready"
T="$(mktemp -d "${TMPDIR:-/tmp}/vb-pkg-rollback.XXXXXX")"
trap_add 'chmod -R u+w "$T" 2>/dev/null || true; rm -rf "$T"'

make_db() {
  local db=$1 name=$2 version=$3 rel=$4
  local entry="$db/${name}-${version}-1"
  mkdir -p "$entry"
  printf '%%NAME%%\n%s\n\n%%VERSION%%\n%s-1\n' "$name" "$version" > "$entry/desc"
  printf '%%FILES%%\n%s\n' "$rel" > "$entry/files"
}

t_section "snapshot copies runtime files and keeps confirmed copies"
mkdir -p "$T/payload/usr/bin" "$T/payload/usr/share/vibranium" "$T/db"
printf '#!/bin/sh\necho runtime\n' > "$T/payload/usr/bin/vb-session-launch"
printf '0.1.0\n' > "$T/payload/usr/share/vibranium/version"
rel_bin="tmp/opencode/$(basename "$T")/payload/usr/bin/vb-session-launch"
# Use the real relative path from / when TMPDIR is under /: derive it dynamically.
abs_bin="$T/payload/usr/bin/vb-session-launch"
abs_ver="$T/payload/usr/share/vibranium/version"
rel_bin="usr/bin/vb-session-launch"
rel_ver="usr/share/vibranium/version"
make_db "$T/db" vibranium-core 0.1.0 "$rel_bin
$rel_ver"
printf '0.1.0\n' > "$T/version"
snap_root="$T/vb-root"
run_snapshot() {
  env -i PATH=/usr/bin:/bin VB_SNAPSHOT_ROOT="$snap_root" \
    VB_PACMAN_LOCAL_DB="$T/db" VB_VERSION_FILE="$T/version" \
    VB_SNAPSHOT_SOURCE_ROOT="$T/payload" "$SNAPSHOT" "$@"
}
run_snapshot >/dev/null 2>&1
t_eq "snapshot succeeds" "0" "$?"
t_file "the kept copy holds the runtime entrypoint" \
  "$snap_root/previous/usr/bin/vb-session-launch"
t_file "the kept copy writes metadata" "$snap_root/previous/snapshot.json"
t_contains "metadata records the package version" '"version": "0.1.0"' \
  "$(<"$snap_root/previous/snapshot.json")"

mkdir -p "$snap_root/confirmed.d"
: > "$snap_root/confirmed.d/0.1.0"
printf '0.2.0\n' > "$T/version"
: > "$snap_root/confirmed.d/0.2.0"
printf '#!/bin/sh\necho v2\n' > "$abs_bin"
run_snapshot >/dev/null 2>&1
t_eq "a confirmed newer version replaces the kept copy" "0" "$?"
t_contains "the new kept copy is the confirmed version" '"version": "0.2.0"' \
  "$(<"$snap_root/previous/snapshot.json")"
t_contains "the kept copy holds the new file content" 'echo v2' \
  "$(<"$snap_root/previous/usr/bin/vb-session-launch")"

printf '0.3.0\n' > "$T/version"
printf '#!/bin/sh\necho v3\n' > "$abs_bin"
run_snapshot > "$T/unconfirmed.out" 2>&1
t_eq "an unconfirmed update does not overwrite a confirmed snapshot" "0" "$?"
t_contains "the previous confirmed version is kept" '"version": "0.2.0"' \
  "$(<"$snap_root/previous/snapshot.json")"
t_contains "the snapshot reports the unconfirmed skip" 'unconfirmed' \
  "$(<"$T/unconfirmed.out")"
: > "$snap_root/confirmed.d/0.3.0"
run_snapshot >/dev/null 2>&1
t_contains "a confirmed version 0.3.0 replaces the kept copy" '"version": "0.3.0"' \
  "$(<"$snap_root/previous/snapshot.json")"

# An unreadable file aborts the copy without touching the existing snapshot.
printf '0.4.0\n' > "$T/version"
: > "$snap_root/confirmed.d/0.4.0"
chmod 000 "$abs_bin"
set +e
run_snapshot > "$T/abort.out" 2>&1
rc=$?
set -e
chmod 755 "$abs_bin"
t_eq "an aborted copy fails" "1" "$rc"
t_contains "an aborted copy leaves the confirmed snapshot intact" '"version": "0.3.0"' \
  "$(<"$snap_root/previous/snapshot.json")"

t_section "session launcher selects and dispatches the kept copy"
mkdir -p "$T/current/usr/bin" "$T/current/usr/share/vibranium" \
  "$T/snap/previous/usr/bin" "$T/snap/previous/usr/share/vibranium" \
  "$T/fakebin" "$T/runtime" "$T/state"
printf '0.4.0\n' > "$T/current/usr/share/vibranium/version"
printf '#!/bin/bash\necho current-exec "$@"\n' > "$T/current/usr/bin/vb-probe"
chmod +x "$T/current/usr/bin/vb-probe"
printf '0.3.0\n' > "$T/snap/previous/usr/share/vibranium/version"
printf '#!/bin/bash\necho snapshot-exec "$@"\n' > "$T/snap/previous/usr/bin/vb-probe"
chmod +x "$T/snap/previous/usr/bin/vb-probe"
printf '{}\n' > "$T/snap/previous/snapshot.json"
printf '#!/bin/bash\nexit 1\n' > "$T/fakebin/qs"
chmod +x "$T/fakebin/qs"
launch_env() {
  env -i PATH="$T/fakebin:/usr/bin:/bin" HOME="$T" \
    XDG_RUNTIME_DIR="$T/runtime" VIBRANIUM_STATE="$T/state" \
    VB_SESSION_CURRENT_ROOT="$T/current" VB_SNAPSHOT_ROOT="$T/snap" \
    VB_TRIAL_WINDOW=0.1 VB_TRIAL_FAILURE_LIMIT=3 "$@"
}
out=$(launch_env "$LAUNCH" --exec vb-probe hello)
t_eq "dispatch uses the current root before rollback" "current-exec hello" "$out"
for _ in 1 2 3; do
  set +e
  launch_env "$LAUNCH" >/dev/null 2>&1
  set -e
done
t_eq "three failed starts select the kept copy" "$T/snap/previous" \
  "$(launch_env "$LAUNCH" --print-root)"
out=$(launch_env "$LAUNCH" --exec vb-probe hello)
t_eq "dispatch routes entrypoints to the kept copy after rollback" \
  "snapshot-exec hello" "$out"
t_contains "rollback state records the failed version" '"failed_version": "0.4.0"' \
  "$(<"$T/state/package-trial.json")"
printf '0.5.0\n' > "$T/current/usr/share/vibranium/version"
t_eq "a new package version resets the selection to the current root" "$T/current" \
  "$(launch_env "$LAUNCH" --print-root)"

t_section "first-paint confirmation and readiness probe"
mkdir -p "$T/confirm-root/usr/share/vibranium" "$T/confirm-confirmed.d" "$T/confirm-state"
printf '0.5.0\n' > "$T/confirm-root/usr/share/vibranium/version"
printf '{"trial": true, "failures": 2, "selected": "/"}\n' > "$T/confirm-state/package-trial.json"
env -i PATH=/usr/bin:/bin HOME="$T" XDG_STATE_HOME="$T/confirm-state-home" \
  VIBRANIUM_STATE="$T/confirm-state" VB_RUNTIME_ROOT="$T/confirm-root" \
  VB_SNAPSHOT_ROOT="$T/confirm-snap" "$CONFIRM" >/dev/null 2>&1
t_eq "confirm succeeds" "0" "$?"
t_contains "confirm clears the trial" '"trial": false' \
  "$(<"$T/confirm-state/package-trial.json")"
mkdir -p "$T/confirm-snap/confirmed.d"
env -i PATH=/usr/bin:/bin HOME="$T" XDG_STATE_HOME="$T/confirm-state-home" \
  VIBRANIUM_STATE="$T/confirm-state" VB_RUNTIME_ROOT="$T/confirm-root" \
  VB_SNAPSHOT_ROOT="$T/confirm-snap" "$CONFIRM" >/dev/null 2>&1
t_file "confirm records the confirmed version in the system drop directory" \
  "$T/confirm-snap/confirmed.d/0.5.0"

printf '#!/bin/sh\necho "shell-ready"\nexit 0\n' > "$T/fakebin/vb-shell"
chmod +x "$T/fakebin/vb-shell"
out=$(env -i PATH="$T/fakebin:/usr/bin:/bin" XDG_RUNTIME_DIR="$T/runtime" \
  VB_READY_REQUIRE_UNIT=0 "$READY" 1 2>/dev/null || true)
t_contains "the readiness probe succeeds when the shell IPC answers" "shell-ready" "$out"
rm -f "$T/fakebin/vb-shell"
set +e
env -i PATH="$T/fakebin:/usr/bin:/bin" XDG_RUNTIME_DIR="$T/runtime" \
  VB_READY_REQUIRE_UNIT=0 "$READY" 1 > "$T/notready.out" 2>&1
rc=$?
set -e
t_eq "the readiness probe times out when IPC is unavailable" "1" "$rc"
t_contains "the readiness failure is named" "shell-not-ready" "$(<"$T/notready.out")"

t_summary
