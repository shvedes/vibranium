#!/bin/bash
# Suite: package-rollback - crash-safe kept-copy snapshots, the stable session
# launcher/dispatcher, three-failure trial rollback, confirmation markers and
# the named readiness probe.

source "$(dirname "${BASH_SOURCE[0]}")/../../../../tests/shell/lib/lib.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../../../../tests/shell/lib/harness.sh"

t_init "package-rollback" "kept-copy snapshot, launcher trial/rollback and readiness"

require_tools bash env grep mkdir mktemp python3 rm sleep touch

ROOT="$VIBRANIUM_DIR"
SNAPSHOT="$ROOT/packaging/scripts/vb-pkg-snapshot"
LAUNCH="$ROOT/src/commands/vb-session-launch"
CONFIRM="$ROOT/src/commands/vb-pkg-confirm"
READY="$ROOT/src/commands/vb-session-ready"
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
cat > "$T/fakebin/qs" <<'EOF'
#!/bin/bash
if [[ -n ${FAKE_QS_ENV:-} ]]; then
  printf '%s|%s\n' "${VIBRANIUM_NATIVE_ROOT-unset}" "${VIBRANIUM_NATIVE_CACHE-unset}" > "$FAKE_QS_ENV"
fi
exit 1
EOF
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
t_contains "rollback state records the failed build" '"failed_build": "0.4.0"' \
  "$(<"$T/state/package-trial.json")"
state_before="$(cat "$T/state/package-trial.json")"
launch_env "$LAUNCH" --exec vb-probe hello >/dev/null
t_eq "dispatch does not rewrite trial state" "$state_before" \
  "$(<"$T/state/package-trial.json")"
printf '0.5.0\n' > "$T/current/usr/share/vibranium/version"
t_eq "a new package version resets the selection to the current root" "$T/current" \
  "$(launch_env "$LAUNCH" --print-root)"

cat > "$T/current/usr/bin/vb-envprobe" <<'EOF'
#!/bin/bash
printf '%s|%s\n' "${VIBRANIUM_NATIVE_ROOT-unset}" "${VIBRANIUM_NATIVE_CACHE-unset}"
EOF
chmod +x "$T/current/usr/bin/vb-envprobe"
t_eq "session dispatch strips VIBRANIUM_NATIVE_* variables" "unset|unset" \
  "$(launch_env VIBRANIUM_NATIVE_ROOT="$T/stale-native" VIBRANIUM_NATIVE_CACHE="$T/stale-cache" \
    "$LAUNCH" --exec vb-envprobe)"
launch_env VIBRANIUM_NATIVE_ROOT="$T/stale-native" VIBRANIUM_NATIVE_CACHE="$T/stale-cache" \
  FAKE_QS_ENV="$T/qs-env" "$LAUNCH" >/dev/null 2>&1 || true
t_eq "shell launch strips VIBRANIUM_NATIVE_* variables" "unset|unset" "$(<"$T/qs-env")"

t_section "same-version builds get distinct identities"
mkdir -p "$T/idpayload/usr/bin" "$T/idpayload/usr/share/vibranium" "$T/iddb" "$T/idroot/confirmed.d"
printf '#!/bin/sh\necho id\n' > "$T/idpayload/usr/bin/vb-session-launch"
printf '0.1.0\n' > "$T/idpayload/usr/share/vibranium/version"
printf 'build-a\n' > "$T/idpayload/usr/share/vibranium/build-id"
make_db "$T/iddb" vibranium-core 0.1.0 "usr/bin/vb-session-launch
usr/share/vibranium/version
usr/share/vibranium/build-id"
run_id_snapshot() {
  env -i PATH=/usr/bin:/bin VB_SNAPSHOT_ROOT="$T/idroot" \
    VB_PACMAN_LOCAL_DB="$T/iddb" \
    VB_VERSION_FILE="$T/idpayload/usr/share/vibranium/version" \
    VB_BUILD_ID_FILE="$T/idpayload/usr/share/vibranium/build-id" \
    VB_SNAPSHOT_SOURCE_ROOT="$T/idpayload" "$SNAPSHOT" "$@"
}
run_id_snapshot >/dev/null 2>&1
t_contains "snapshot metadata records the build identity" '"build_id": "build-a"' \
  "$(<"$T/idroot/previous/snapshot.json")"
printf 'build-b\n' > "$T/idpayload/usr/share/vibranium/build-id"
run_id_snapshot > "$T/idunconfirmed.out" 2>&1
t_contains "an unconfirmed same-version build keeps the confirmed copy" \
  '"build_id": "build-a"' "$(<"$T/idroot/previous/snapshot.json")"
: > "$T/idroot/confirmed.d/build-b"
run_id_snapshot >/dev/null 2>&1
t_contains "a confirmed same-version build replaces the kept copy" \
  '"build_id": "build-b"' "$(<"$T/idroot/previous/snapshot.json")"

t_section "upgrade trial starts when the installed build changes"
mkdir -p "$T/up-current/usr/share/vibranium" "$T/up-current/usr/bin" \
  "$T/up-snap/previous/usr/share/vibranium" "$T/up-snap/previous/usr/bin" \
  "$T/up-state" "$T/up-fakebin" "$T/up-runtime"
printf '0.1.0\n' > "$T/up-current/usr/share/vibranium/version"
printf 'build-b\n' > "$T/up-current/usr/share/vibranium/build-id"
printf '#!/bin/bash\necho current-version\n' > "$T/up-current/usr/bin/vb-probe"
chmod +x "$T/up-current/usr/bin/vb-probe"
printf '0.1.0\n' > "$T/up-snap/previous/usr/share/vibranium/version"
printf 'build-a\n' > "$T/up-snap/previous/usr/share/vibranium/build-id"
printf '{}' > "$T/up-snap/previous/snapshot.json"
printf '#!/bin/bash\nexit 1\n' > "$T/up-fakebin/qs"
chmod +x "$T/up-fakebin/qs"
printf '{"confirmed_build": "build-a", "confirmed_at": "2026-01-01T00:00:00+00:00", "failures": 0, "select": "", "selected": "/", "selected_build": "build-a", "trial": false}\n' \
  > "$T/up-state/package-trial.json"
launch_upgrade() {
  env -i PATH="$T/up-fakebin:/usr/bin:/bin" HOME="$T" \
    XDG_RUNTIME_DIR="$T/up-runtime" VIBRANIUM_STATE="$T/up-state" \
    VB_SESSION_CURRENT_ROOT="$T/up-current" VB_SNAPSHOT_ROOT="$T/up-snap" \
    VB_TRIAL_WINDOW=0.1 VB_TRIAL_FAILURE_LIMIT=3 "$@"
}
for _ in 1 2 3; do
  set +e
  launch_upgrade "$LAUNCH" >/dev/null 2>&1
  set -e
done
t_eq "a changed build starts a trial and rolls back after three failures" \
  "$T/up-snap/previous" "$(launch_upgrade "$LAUNCH" --print-root)"
t_contains "rollback records the failed new build" '"failed_build": "build-b"' \
  "$(<"$T/up-state/package-trial.json")"
printf 'build-c\n' > "$T/up-current/usr/share/vibranium/build-id"
t_eq "a fixed rebuild with the same version is tried again" "$T/up-current" \
  "$(launch_upgrade "$LAUNCH" --print-root)"

t_section "readiness alone does not confirm a trial"
mkdir -p "$T/ready-current/usr/share/vibranium" "$T/ready-state" \
  "$T/ready-retry" "$T/ready-fakebin" "$T/ready-runtime"
printf '7.0.0\n' > "$T/ready-current/usr/share/vibranium/version"
printf 'build-ready\n' > "$T/ready-current/usr/share/vibranium/build-id"
printf '#!/bin/bash\nsleep 5\n' > "$T/ready-fakebin/qs"
printf '#!/bin/sh\nexit 0\n' > "$T/ready-fakebin/vb-shell"
chmod +x "$T/ready-fakebin/qs" "$T/ready-fakebin/vb-shell"
: > "$T/ready-runtime/shell.sock"
set +e
env -i PATH="$T/ready-fakebin:/usr/bin:/bin" HOME="$T" \
  XDG_RUNTIME_DIR="$T/ready-runtime" VIBRANIUM_STATE="$T/ready-state" \
  VB_SESSION_CURRENT_ROOT="$T/ready-current" VB_SNAPSHOT_ROOT="$T/ready-retry" \
  VB_TRIAL_WINDOW=0.2 VB_TRIAL_FAILURE_LIMIT=3 "$LAUNCH" >/dev/null 2>&1
set -e
t_contains "an unconfirmed shell counts a failed start even when IPC is up" \
  '"failures": 1' "$(<"$T/ready-state/package-trial.json")"

t_section "first-paint confirmation and readiness probe"
mkdir -p "$T/confirm-root/usr/share/vibranium" "$T/confirm-confirmed.d" "$T/confirm-state"
printf '0.5.0\n' > "$T/confirm-root/usr/share/vibranium/version"
printf 'build-5\n' > "$T/confirm-root/usr/share/vibranium/build-id"
printf '{"trial": true, "failures": 2, "selected": "/"}\n' > "$T/confirm-state/package-trial.json"
mkdir -p "$T/confirm-snap/confirmed.d"
env -i PATH=/usr/bin:/bin HOME="$T" XDG_STATE_HOME="$T/confirm-state-home" \
  VIBRANIUM_STATE="$T/confirm-state" VB_RUNTIME_ROOT="$T/confirm-root" \
  VB_SNAPSHOT_ROOT="$T/confirm-snap" "$CONFIRM" >/dev/null 2>&1
t_eq "confirm succeeds" "0" "$?"
t_contains "confirm clears the trial" '"trial": false' \
  "$(<"$T/confirm-state/package-trial.json")"
t_contains "confirm records the build identity in state" \
  '"confirmed_build": "build-5"' "$(<"$T/confirm-state/package-trial.json")"
t_file "confirm records the build identity in the system drop directory" \
  "$T/confirm-snap/confirmed.d/build-5"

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

t_section "a confirmed shell stops cleanly on logout"
mkdir -p "$T/logout-current/usr/share/vibranium" "$T/logout-state" \
  "$T/logout-fakebin" "$T/logout-snap" "$T/logout-runtime"
printf '1.0.0\n' > "$T/logout-current/usr/share/vibranium/version"
printf 'build-logout\n' > "$T/logout-current/usr/share/vibranium/build-id"
cat > "$T/logout-fakebin/qs" <<EOF
#!/bin/bash
"$CONFIRM" >/dev/null 2>&1
touch "$T/logout-confirmed"
exec sleep 30
EOF
chmod +x "$T/logout-fakebin/qs"
env -i PATH="$T/logout-fakebin:/usr/bin:/bin" HOME="$T" \
  XDG_STATE_HOME="$T/logout-state-home" VIBRANIUM_STATE="$T/logout-state" \
  VB_SESSION_CURRENT_ROOT="$T/logout-current" VB_SNAPSHOT_ROOT="$T/logout-snap" \
  VB_TRIAL_WINDOW=5 VB_TRIAL_FAILURE_LIMIT=3 "$LAUNCH" >"$T/logout.out" 2>&1 &
logout_pid=$!
for _ in $(seq 1 100); do [[ -f "$T/logout-confirmed" ]] && break; sleep 0.1; done
for _ in $(seq 1 100); do
  grep -q '"trial": false' "$T/logout-state/package-trial.json" 2>/dev/null && break
  sleep 0.1
done
sleep 1
kill -TERM "$logout_pid"
set +e
wait "$logout_pid"
logout_rc=$?
set -e
t_eq "stopping a confirmed shell exits 0" "0" "$logout_rc"

t_summary
