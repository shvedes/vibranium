#!/bin/bash
# Suite: chromium-vm-flags - --ignore-gpu-blocklist crashes Chromium on virtual
# GPUs, so the installer, migration 1799000000 and vb-refresh-config all drop it
# in a VM and leave real hardware alone.

source "$(dirname "${BASH_SOURCE[0]}")/../../lib/lib.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/harness.sh"

t_init "chromium-vm-flags" "Chromium GPU flags in virtual machines"

require_tools bash sed grep

FLAG=--ignore-gpu-blocklist
SHIPPED="$VIBRANIUM_DIR/config/chromium-flags.conf"
WITHOUT="$(grep -vx -- "$FLAG" "$SHIPPED")"

ROOT="$(mktemp -d "${TMPDIR:-/tmp}/vb-chromium-flags.XXXXXX")"
trap_add 'rm -rf "$ROOT"'

run() {
  local home="$1" chassis="$2"
  shift 2
  env -i HOME="$home" USER=test PATH="$VIBRANIUM_DIR/bin:/usr/bin:/bin" \
    XDG_CONFIG_HOME="$home/.config" XDG_RUNTIME_DIR="$home" \
    VIBRANIUM="$VIBRANIUM_DIR" VIBRANIUM_STATE="$home/state" \
    CHASSIS_TYPE="$chassis" bash "$@" > "$home/out.txt" 2>&1
}

for chassis in vm desktop; do
  want="$(<"$SHIPPED")"
  [[ $chassis == vm ]] && want="$WITHOUT"

  t_section "$chassis"
  for way in migration refresh install; do
    home="$ROOT/$chassis-$way"
    flags="$home/.config/chromium-flags.conf"
    mkdir -p "$home/.config" "$home/state"
    case "$way" in
      migration)
        cp "$SHIPPED" "$flags"
        run "$home" "$chassis" "$VIBRANIUM_DIR/migrations/1799000000.sh"
        ;;
      refresh)
        run "$home" "$chassis" "$VIBRANIUM_DIR/bin/vb-refresh-config" chromium-flags.conf
        ;;
      install)
        run "$home" "$chassis" -c '
          helpers::log::info() { :; }
          helpers::copy() { [[ "$1" != */chromium-flags.conf ]] || cp "$1" "$2"; }
          source "$VIBRANIUM/install/post-install/00-configs.sh"'
        ;;
    esac
    t_eq "$way exits 0" 0 "$?"
    t_eq "$way writes the expected flags" "$want" "$(cat "$flags" 2>&1)"
  done
done

t_section "migration edge cases"
home="$ROOT/vm-migration"
run "$home" vm "$VIBRANIUM_DIR/migrations/1799000000.sh"
t_eq "a second run changes nothing" "$WITHOUT" "$(<"$home/.config/chromium-flags.conf")"
mkdir -p "$ROOT/none"
run "$ROOT/none" vm "$VIBRANIUM_DIR/migrations/1799000000.sh"
t_eq "a missing flags file is fine" 0 "$?"

t_summary
