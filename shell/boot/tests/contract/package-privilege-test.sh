#!/bin/bash
# Suite: package-privilege - behaviour of the fixed root helper, the local
# app2unit compatibility shim and the optional wshift policy without reading
# product source text.

source "$(dirname "${BASH_SOURCE[0]}")/../../../../tests/shell/lib/lib.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../../../../tests/shell/lib/harness.sh"

t_init "package-privilege" "fixed root helper, local app2unit shim and optional wshift"

require_tools bash env grep mkdir mktemp rm

ROOT="$VIBRANIUM_DIR"
T="$(mktemp -d "${TMPDIR:-/tmp}/vb-pkg-priv.XXXXXX")"
trap_add 'rm -rf "$T"'
mkdir -p "$T/fakebin"

t_section "fixed root helper refuses direct invocation"
SYS="$ROOT/packaging/scripts/vb-sys"
set +e
out=$(env -i PATH=/usr/bin:/bin "$SYS" user-group-add docker 2>&1)
rc=$?
set -e
t_true "vb-sys refuses a non-root direct invocation" test "$rc" -ne 0
t_contains "the refusal names sudo" "sudo" "$out"
set +e
out=$(env -i PATH=/usr/bin:/bin "$SYS" refresh-desktop 2>&1)
rc=$?
set -e
t_true "vb-sys rejects every unprivileged command" test "$rc" -ne 0
t_contains "the refusal names the sudo mechanism" "sudo" "$out"

t_section "packaged ALPM user-hook helper stays fixed-subcommand"
HOOK="$ROOT/packaging/scripts/vb-libalpm-hook"
out=$(env -i PATH=/usr/bin:/bin "$HOOK" --help 2>&1)
t_contains "the hook helper lists its fixed actions" "editor-code" "$out"
set +e
out=$(env -i PATH=/usr/bin:/bin "$HOOK" arbitrary 2>&1)
rc=$?
set -e
t_true "the hook helper rejects unknown actions" test "$rc" -ne 0
for removed in spotify discord; do
  set +e
  out=$(env -i PATH=/usr/bin:/bin "$HOOK" "$removed" 2>&1)
  rc=$?
  set -e
  t_true "the hook helper rejects removed $removed action" test "$rc" -ne 0
  t_contains "the removed $removed action is reported unknown" "unknown action" "$out"
done
if [[ ${EUID:-$(id -u)} -eq 0 ]]; then
  if command -v runuser >/dev/null 2>&1 && runuser -u nobody -- test -r "$HOOK" 2>/dev/null; then
    out=$(runuser -u nobody -- env -i PATH=/usr/bin:/bin "$HOOK" editor-code 2>&1) || rc=$?
  else
    out="root-container skip"
  fi
else
  out=$(env -i PATH=/usr/bin:/bin "$HOOK" editor-code 2>&1) || rc=$?
fi
if [[ "$out" == "root-container skip" ]]; then
  t_skip "the hook helper refuses direct non-root invocation" "running as root without an unprivileged runner"
else
  t_contains "the hook helper refuses direct non-root invocation" "root" "$out"
fi

t_section "packaged user-hook helper resolves the target user and session environment"
# shellcheck source=/dev/null
source "$ROOT/packaging/scripts/vb-libalpm-hook-lib"
cat > "$T/fakebin/getent" <<'EOF'
#!/bin/bash
case "${1:-}:${2:-}" in
  passwd:1001) printf 'desk:x:1001:1001::/home/desk:/bin/bash\n' ;;
  passwd:1002) printf 'guest:x:1002:1002::/home/guest:/bin/bash\n' ;;
  passwd:desk) printf 'desk:x:1001:1001::/home/desk:/bin/bash\n' ;;
  passwd:guest) printf 'guest:x:1002:1002::/home/guest:/bin/bash\n' ;;
  passwd:greeter) printf 'greeter:x:1003:1003::/home/greeter:/bin/bash\n' ;;
  *) exit 1 ;;
esac
EOF
cat > "$T/fakebin/loginctl" <<'EOF'
#!/bin/bash
if [[ "$1" == list-sessions ]]; then
  printf '1 1002 guest - tty active\n2 1001 desk seat0 wayland active\n3 1003 greeter seat0 wayland active\n'
  exit 0
fi
if [[ "$1" == show-session ]]; then
  session=$2; prop=$4
  case "$session:$prop" in
    1:Active) printf 'yes\n' ;;
    1:Class) printf 'user\n' ;;
    1:Name) printf 'guest\n' ;;
    1:Seat) printf -- '-\n' ;;
    1:Type) printf 'tty\n' ;;
    2:Active) printf 'yes\n' ;;
    2:Class) printf 'user\n' ;;
    2:Name) printf 'desk\n' ;;
    2:Seat) printf 'seat0\n' ;;
    2:Type) printf 'wayland\n' ;;
    3:Active) printf 'yes\n' ;;
    3:Class) printf 'greeter\n' ;;
    3:Name) printf 'greeter\n' ;;
    3:Seat) printf 'seat0\n' ;;
    3:Type) printf 'wayland\n' ;;
    *) exit 1 ;;
  esac
  exit 0
fi
exit 1
EOF
chmod +x "$T/fakebin/getent" "$T/fakebin/loginctl"
selected=$(env -u SUDO_USER -u PKEXEC_UID PATH="$T/fakebin:$PATH" \
  bash -c 'source "$1"; vb_libalpm_hook_resolve_user "$2"' _ \
  "$ROOT/packaging/scripts/vb-libalpm-hook-lib" "$T/fakebin/loginctl")
t_eq "the hook helper skips the SSH session and greeter for the desktop user" "desk" "$selected"
selected=$(env -u PKEXEC_UID SUDO_USER=guest PATH="$T/fakebin:$PATH" \
  bash -c 'source "$1"; vb_libalpm_hook_resolve_user "$2"' _ \
  "$ROOT/packaging/scripts/vb-libalpm-hook-lib" "$T/fakebin/loginctl")
t_eq "the hook helper prefers SUDO_USER over the session lookup" "guest" "$selected"
selected=$(env -u SUDO_USER PKEXEC_UID=1002 PATH="$T/fakebin:$PATH" \
  bash -c 'source "$1"; vb_libalpm_hook_resolve_user "$2"' _ \
  "$ROOT/packaging/scripts/vb-libalpm-hook-lib" "$T/fakebin/loginctl")
t_eq "the hook helper prefers PKEXEC_UID over the session lookup" "guest" "$selected"
cp "$(command -v sleep)" "$T/fakebin/Hyprland"
env VB_TEST_SESSION_KEY=session-marker "$T/fakebin/Hyprland" 5 &
FAKE_HYPRLAND_PID=$!
sleep 0.2
marker=$(vb_libalpm_hook_session_env VB_TEST_SESSION_KEY "$(id -u)" "fallback")
default_env=$(vb_libalpm_hook_session_env MISSING_VAR "$(id -u)" "fallback")
kill "$FAKE_HYPRLAND_PID" 2>/dev/null || true
wait "$FAKE_HYPRLAND_PID" 2>/dev/null || true
t_eq "the hook helper reads the graphical session environment" "session-marker" "$marker"
t_eq "the hook helper falls back when the session variable is absent" "fallback" "$default_env"

t_section "local app2unit compatibility shim"
cat > "$T/fakebin/systemd-run" <<'EOF'
#!/bin/bash
printf '%s\n' "$*" >> "$FAKE_SYSTEMD_LOG"
exit 0
EOF
cat > "$T/fakebin/xdg-terminal-exec" <<'EOF'
#!/bin/bash
printf '%s\n' "$*" >> "$FAKE_TERM_LOG"
exit 0
EOF
chmod +x "$T/fakebin/systemd-run" "$T/fakebin/xdg-terminal-exec"
AP2="$ROOT/src/commands/app2unit"
set +e
out=$(env -i PATH="$T/fakebin:/usr/bin:/bin" FAKE_SYSTEMD_LOG="$T/systemd.log" \
  "$AP2" -S both -s app-graphical.slice -- xdg-open "a path" 2>&1)
rc=$?
set -e
t_eq "the shim starts a transient systemd unit and succeeds" "0" "$rc"
t_contains "the shim preserves the command and argument boundary" "xdg-open a path" \
  "$(<"$T/systemd.log")"
t_contains "the shim maps -s to a systemd slice" "--slice=app-graphical.slice" \
  "$(<"$T/systemd.log")"
: > "$T/systemd.log"
set +e
out=$(env -i PATH="$T/fakebin:/usr/bin:/bin" FAKE_SYSTEMD_LOG="$T/systemd.log" \
  FAKE_TERM_LOG="$T/term.log" "$AP2" -T --app-id=org.vb.term.float \
  --title=vb-update --dir=/tmp -- echo hi 2>&1)
rc=$?
set -e
t_eq "the shim opens a terminal for -T and succeeds" "0" "$rc"
t_contains "the shim passes terminal options and command to xdg-terminal-exec" \
  "xdg-terminal-exec --app-id=org.vb.term.float --title=vb-update --dir=/tmp -- echo hi" \
  "$(<"$T/systemd.log")"
: > "$T/systemd.log"
set +e
out=$(env -i PATH="$T/fakebin:/usr/bin:/bin" FAKE_SYSTEMD_LOG="$T/systemd.log" \
  FAKE_TERM_LOG="$T/term.log" "$AP2" -T 2>&1)
rc=$?
set -e
t_eq "the shim opens the default terminal for bare -T" "0" "$rc"
t_contains "bare -T launches xdg-terminal-exec without a command" "xdg-terminal-exec" \
  "$(<"$T/systemd.log")"
mkdir -p "$T/notermbin"
cp "$T/fakebin/systemd-run" "$T/notermbin/systemd-run"
chmod +x "$T/notermbin/systemd-run"
set +e
out=$(env -i PATH="$T/notermbin" "$AP2" -T echo hi 2>&1)
rc=$?
set -e
t_eq "the shim fails when no terminal launcher is available" "1" "$rc"
t_contains "the failure names xdg-terminal-exec" "xdg-terminal-exec" "$out"

t_section "wshift stays optional until pinned"
set +e
out=$(env -i PATH="$ROOT/src/commands:/usr/bin:/bin" "$ROOT/src/commands/vb-setup-wshift" 2>&1)
rc=$?
set -e
t_true "vb-setup-wshift does not perform an unpinned install" test "$rc" -ne 0
t_contains "the refusal explains the optional pinned policy" "pinned" "$out"

t_summary
