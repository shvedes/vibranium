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

t_section "local app2unit compatibility shim"
cat > "$T/fakebin/systemd-run" <<'EOF'
#!/bin/bash
printf '%s\n' "$*" >> "$FAKE_SYSTEMD_LOG"
exit 0
EOF
chmod +x "$T/fakebin/systemd-run"
AP2="$ROOT/bin/app2unit"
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

t_section "wshift stays optional until pinned"
set +e
out=$(env -i PATH="$ROOT/bin:/usr/bin:/bin" "$ROOT/bin/vb-setup-wshift" 2>&1)
rc=$?
set -e
t_true "vb-setup-wshift does not perform an unpinned install" test "$rc" -ne 0
t_contains "the refusal explains the optional pinned policy" "pinned" "$out"

t_summary
