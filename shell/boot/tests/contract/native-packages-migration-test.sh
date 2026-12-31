#!/bin/bash
_HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [[ -z ${VB_REPO_ROOT:-} ]]; then
  VB_REPO_ROOT="$(cd "$_HERE"/../../../.. && pwd)"
  export VB_REPO_ROOT
fi
# Suite: native-packages-migration - migration 1797500000 in a sandbox:
# missing ffmpeg/libmediainfo/libpipewire are installed in one transaction,
# already-present packages are left alone, and a failed install exits 1
# naming the manual command. pacman/sudo are stubbed against a fake
# installed-list; nothing touches the host package database.

source "$VB_REPO_ROOT/tests/shell/lib/lib.sh"
source "$VB_REPO_ROOT/tests/shell/lib/harness.sh"

t_init "native-packages-migration" "native media package provisioning migration in a simulated install"

require_tools bash grep

MIG="$VIBRANIUM_DIR/migrations/1797500000.sh"
t_file "the migration exists" "$MIG"
t_true "the migration is executable" test -x "$MIG"
t_contains "the migration names the media player and audio packages" \
  "required=(ffmpeg libmediainfo libpipewire)" "$(<"$MIG")"

ROOT="$(mktemp -d "${TMPDIR:-/tmp}/vb-pkg-mig.XXXXXX")"
trap_add 'rm -rf "$ROOT"'

setup() {
  local base="$1"
  rm -rf "$base"
  mkdir -p "$base/home/bin" "$base/home/.local/state"
  : > "$base/installed.txt"
  cat > "$base/home/bin/pacman" <<'STUB'
#!/bin/bash
list_file="$(dirname "$0")/../../installed.txt"
case "$1" in
  -Qq) grep -qx "$2" "$list_file" ;;
  -S)
    shift
    for a in "$@"; do
      case "$a" in
        -*) ;;
        *) grep -qx "$a" "$list_file" || echo "$a" >> "$list_file" ;;
      esac
    done
    echo "$@" >> "$(dirname "$0")/../../pacman.log"
    ;;
esac
STUB
  cat > "$base/home/bin/sudo" <<'STUB'
#!/bin/bash
[[ "$1" == "-n" ]] && shift
exec "$@"
STUB
  chmod +x "$base/home/bin/pacman" "$base/home/bin/sudo"
}

runmig() {
  local base="$1"
  env -i HOME="$base/home" PATH="$base/home/bin:/usr/bin:/bin" \
    VIBRANIUM="$VIBRANIUM_DIR" \
    bash "$MIG" > "$base/out.txt" 2>&1
}

#: nothing installed -> all three installed, exit 0.
B="$ROOT/s1"; setup "$B"
runmig "$B"
rc=$?
if [[ $rc -eq 0 ]] \
  && grep -qx ffmpeg "$B/installed.txt" \
  && grep -qx libmediainfo "$B/installed.txt" \
  && grep -qx libpipewire "$B/installed.txt"; then
  t_ok "missing packages installed in one transaction"
else
  t_no "missing packages installed" "rc=$rc $(cat "$B/out.txt" 2>/dev/null)"
fi

#: re-run is a no-op (pacman -S not called again).
runmig "$B"
if [[ $? -eq 0 ]] && [[ "$(wc -l < "$B/pacman.log" 2>/dev/null || echo 0)" == 1 ]]; then
  t_ok "re-run installs nothing again"
else
  t_no "re-run is idempotent" "$(cat "$B/out.txt" 2>/dev/null)"
fi

#: a failing installer exits 1 and names the manual command.
B="$ROOT/s3"; setup "$B"
printf '#!/bin/bash\nexit 1\n' > "$B/home/bin/sudo"
chmod +x "$B/home/bin/sudo"
runmig "$B"
rc=$?
if [[ $rc -eq 1 ]] && grep -q "sudo pacman -S --needed ffmpeg libmediainfo libpipewire" "$B/out.txt"; then
  t_ok "failed install exits 1 with the manual command"
else
  t_no "failed install fails loudly" "rc=$rc $(cat "$B/out.txt" 2>/dev/null)"
fi

t_summary
