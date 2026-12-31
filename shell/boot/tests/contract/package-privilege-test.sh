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
out=$(env -i PATH=/usr/bin:/bin "$HOOK" editor-code 2>&1) || rc=$?
t_contains "the hook helper refuses direct non-root invocation" "root" "$out"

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
