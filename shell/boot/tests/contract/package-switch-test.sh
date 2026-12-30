#!/bin/bash
# Suite: package-switch - guarded checkout-to-package switch cleanup, single
# install transaction and full-state rollback (pacman DB, setup store,
# migration markers, backup store, user links/units/configs).

source "$(dirname "${BASH_SOURCE[0]}")/../../../../tests/shell/lib/lib.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../../../../tests/shell/lib/harness.sh"

t_init "package-switch" "vb-switch-to-packages cleanup, install and full-state rollback"

require_tools bash bsdtar env grep mkdir mktemp python3 rm touch

ROOT="$VIBRANIUM_DIR"
SWITCH="$ROOT/bin/vb-switch-to-packages"
T="$(mktemp -d "${TMPDIR:-/tmp}/vb-pkg-switch.XXXXXX")"
trap_add 'rm -rf "$T"'

mkdir -p "$T/pkgs" "$T/fakebin" "$T/home" "$T/pacman/local" "$T/src/bin"
: > "$T/src/bin/vb-lib-core"
printf "#!/bin/bash\nexit 0\n" > "$T/src/bin/vb-shell"
chmod +x "$T/src/bin/vb-shell"
mkdir -p "$T/src/applications/hidden"
printf '[Desktop Entry]\nNoDisplay=true\n' > "$T/src/applications/hidden/foot.desktop"
make_pkg() {
  local name=$1 dir="$T/PKG_INFO_$$"
  mkdir -p "$dir"
  printf 'pkgname = %s\npkgver = 0.1.0-1\n' "$name" > "$dir/.PKGINFO"
  bsdtar -c --zstd -f "$T/pkgs/${name}-0.1.0-1-any.pkg.tar.zst" -C "$dir" .PKGINFO
  rm -rf "$dir"
}
for name in vibranium-core vibranium-daemon vibranium-shell vibranium-apps vibranium-themes vibranium; do
  make_pkg "$name"
done
printf 'old-pacman-db\n' > "$T/pacman/local/old" 
mkdir -p "$T/pacman/local/oldpkg-1-1"
printf 'old-entry\n' > "$T/pacman/local/oldpkg-1-1/desc"

cat > "$T/fakebin/sudo" <<'EOF'
#!/bin/bash
if [[ "$1" == "-v" ]]; then printf 'sudo -v\n' >> "$FAKE_LOG"; exit 0; fi
if [[ "$1" == "-n" ]]; then shift; fi
exec "$@"
EOF
cat > "$T/fakebin/pacman" <<'EOF'
#!/bin/bash
printf 'pacman %s\n' "$*" >> "$FAKE_LOG"
if [[ "$1" == "-U" && "${FAKE_PACMAN_FAIL_U:-0}" == 1 ]]; then exit 1; fi
if [[ "$1" == "-Rns" ]]; then exit 0; fi
exit 0
EOF
cat > "$T/fakebin/vb-setup" <<'EOF'
#!/bin/bash
printf 'vb-setup %s\n' "$*" >> "$FAKE_LOG"
if [[ "${1:-}" == remove ]]; then
  rm -f "$HOME/.config/created-by-switch"
  exit 0
fi
if [[ "${1:-}" == install && "${FAKE_SETUP_FAIL:-0}" == 1 ]]; then
  printf 'newly created file\n' > "$HOME/.config/created-by-switch"
  mkdir -p "$HOME/.local/state/vibranium/setup"
  printf 'new manifest\n' > "$HOME/.local/state/vibranium/setup/installed.tsv"
  exit 1
fi
exit 0
EOF
chmod +x "$T/fakebin/sudo" "$T/fakebin/pacman" "$T/fakebin/vb-setup"
bsdtar_dir="$(dirname "$(command -v bsdtar)")"

state="$T/home/.local/state/vibranium"
mkdir -p "$T/home/.config/uwsm" "$T/home/.config/systemd/user/vibranium-shell.service.d" \
  "$T/home/.local/share/applications" "$T/home/.local/share/dbus-1/services" \
  "$T/home/.local/bin" "$state/migrations" "$state/setup" "$state/backup"
printf 'old env\n' > "$T/home/.config/uwsm/env"
ln -sfn "$T/src/default/uwsm/env" "$T/home/.config/uwsm/env.link"
printf 'old unit\n' > "$T/home/.config/systemd/user/vibranium-shell.service"
printf 'old dropin\n' > "$T/home/.config/systemd/user/vibranium-shell.service.d/generation.conf"
printf 'old desktop\n' > "$T/home/.local/share/applications/org.vibranium.TextEditor.desktop"
printf '[Desktop Entry]\nX-Vibranium-Component=apps/text-editor\n' \
  > "$T/home/.local/share/applications/org.vibranium.TextEditor.desktop"
printf 'user app\n' > "$T/home/.local/share/applications/keep.desktop"
printf '[Desktop Entry]\nNoDisplay=true\n' > "$T/home/.local/share/applications/foot.desktop"
ln -sfn "$T/src/share/applications/old.desktop" "$T/home/.local/share/applications/old.desktop"
printf 'old dbus\n' > "$T/home/.local/share/dbus-1/services/org.freedesktop.FileManager1.service"
printf '#!/bin/sh\nexit 1\n' > "$T/home/.local/share/dbus-1/services/org.freedesktop.FileManager1.service"
# A FileManager service referencing the checkout is removed; one with another
# body is left for the system package.
printf 'Exec=/nonexistent/other\n' > "$T/home/.local/share/dbus-1/services/org.freedesktop.FileManager1.service.keep"
printf 'old link\n' > "$T/home/.local/bin/vibranium"
rm -f "$T/home/.local/bin/vibranium"
ln -sfn "$T/src/bin/vb-shell" "$T/home/.local/bin/vibranium"
printf 'marker\n' > "$state/migrations/1700000000.sh"
printf 'setup\n' > "$state/setup/installed.tsv"
printf 'backup\n' > "$state/backup/store"

run_switch() {
  env -i PATH="$T/fakebin:$bsdtar_dir:/usr/bin:/bin" HOME="$T/home" \
    XDG_CONFIG_HOME="$T/home/.config" XDG_DATA_HOME="$T/home/.local/share" \
    XDG_STATE_HOME="$T/home/.local/state" XDG_RUNTIME_DIR="$T/run" \
    VIBRANIUM_STATE="$state" VB_PACKAGE_SOURCE="$T/src" \
    VB_PACKAGE_BIN_DIR="$T/fakebin" VB_PACMAN_DB="$T/pacman" \
    VB_SETUP_SKIP_SYSTEMD=1 FAKE_LOG="$T/log" "$@"
}

t_section "dry run changes nothing"
run_switch "$SWITCH" --packages "$T/pkgs" --source "$T/src" --dry-run > "$T/dry.out" 2>&1
t_eq "dry run succeeds" "0" "$?"
t_contains "dry run prints the package plan" "vibranium-core" "$(<"$T/dry.out")"
t_file "dry run leaves the old generation symlink" "$T/home/.local/bin/vibranium"

t_section "successful switch cleans user generation state and installs packages"
: > "$T/log"
run_switch "$SWITCH" --packages "$T/pkgs" --source "$T/src" --yes --no-restart > "$T/ok.out" 2>&1
t_eq "the switch succeeds" "0" "$?"
t_false "the old generation link is removed" test -e "$T/home/.local/bin/vibranium"
t_no_file "the generation drop-in is removed" \
  "$T/home/.config/systemd/user/vibranium-shell.service.d/generation.conf"
t_no_file "the copied old shell unit is removed" \
  "$T/home/.config/systemd/user/vibranium-shell.service"
t_no_file "the old copied desktop entry is removed" \
  "$T/home/.local/share/applications/org.vibranium.TextEditor.desktop"
t_false "the old desktop symlink is removed" \
  test -e "$T/home/.local/share/applications/old.desktop"
t_no_file "stale hidden desktop shadows are removed for refresh" \
  "$T/home/.local/share/applications/foot.desktop"
t_file "unrelated user desktop entries are kept" \
  "$T/home/.local/share/applications/keep.desktop"
t_contains "one package transaction installs the set" "pacman -U --noconfirm" "$(<"$T/log")"
t_contains "vb-setup installs the package user state" "vb-setup install" "$(<"$T/log")"
t_eq "one sudo prompt is used" "1" "$(grep -c '^sudo -v$' "$T/log")"
backup_dir="$(find "$state/switch-backup" -mindepth 1 -maxdepth 1 -type d | head -n1)"
t_true "a full-state backup is retained" test -d "$backup_dir"
t_file "the backup holds the pacman database" "$backup_dir/pacman.tar"
t_file "the backup holds the setup store" "$backup_dir/files$state/setup/installed.tsv"
t_file "the backup holds migration markers" "$backup_dir/files$state/migrations/1700000000.sh"
t_file "the backup holds the backup store" "$backup_dir/files$state/backup/store"
t_file "the backup holds the removed user link" "$backup_dir/files$T/home/.local/bin/vibranium"

t_section "failed install rolls back the full state"
# Reset the pre-switch state for a rollback run.
rm -rf "$T/home/.config/uwsm" "$T/home/.config/systemd" \
  "$T/home/.local/share/applications" "$T/home/.local/share/dbus-1/services" \
  "$T/home/.local/bin" "$state"
state="$T/home/.local/state/vibranium"
mkdir -p "$T/home/.config/uwsm" "$T/home/.config/systemd/user/vibranium-shell.service.d" \
  "$T/home/.local/share/applications" "$T/home/.local/share/dbus-1/services" \
  "$T/home/.local/bin" "$state/migrations" "$state/setup" "$state/backup"
printf 'old env\n' > "$T/home/.config/uwsm/env"
printf 'old unit\n' > "$T/home/.config/systemd/user/vibranium-shell.service"
printf 'old dropin\n' > "$T/home/.config/systemd/user/vibranium-shell.service.d/generation.conf"
ln -sfn "$T/src/bin/vb-shell" "$T/home/.local/bin/vibranium"
printf 'old desktop\n' > "$T/home/.local/share/applications/keep.desktop"
printf '[Desktop Entry]\nNoDisplay=true\n' > "$T/home/.local/share/applications/foot.desktop"
printf '[Desktop Entry]\nX-Vibranium-Component=apps/old\n' \
  > "$T/home/.local/share/applications/org.vibranium.Old.desktop"
printf 'old marker\n' > "$state/migrations/1700000000.sh"
printf 'old setup\n' > "$state/setup/installed.tsv"
printf 'old backup\n' > "$state/backup/store"
printf 'old-pacman-db\n' > "$T/pacman/local/old"
: > "$T/log"
set +e
run_switch FAKE_SETUP_FAIL=1 "$SWITCH" --packages "$T/pkgs" --source "$T/src" --yes --no-restart \
  > "$T/rollback.out" 2>&1
rc=$?
set -e
t_true "a failed setup makes the switch exit non-zero" test "$rc" -ne 0
t_contains "rollback reports itself" "rolling back" "$(<"$T/rollback.out")"
t_true "the old user link is restored" test -L "$T/home/.local/bin/vibranium"
t_eq "the old user link target is restored" "$T/src/bin/vb-shell" \
  "$(readlink "$T/home/.local/bin/vibranium")"
t_eq "the old env is restored" "old env" "$(<"$T/home/.config/uwsm/env")"
t_file "the old systemd unit is restored" "$T/home/.config/systemd/user/vibranium-shell.service"
t_file "the old drop-in is restored" \
  "$T/home/.config/systemd/user/vibranium-shell.service.d/generation.conf"
t_file "the old desktop copy is restored" \
  "$T/home/.local/share/applications/org.vibranium.Old.desktop"
t_file "the old hidden shadow is restored" \
  "$T/home/.local/share/applications/foot.desktop"
t_eq "the old migration marker is restored" "old marker" \
  "$(<"$state/migrations/1700000000.sh")"
t_eq "the old setup store is restored" "old setup" "$(<"$state/setup/installed.tsv")"
t_eq "the old backup store is restored" "old backup" "$(<"$state/backup/store")"
t_no_file "a file created by the failed setup is removed" \
  "$T/home/.config/created-by-switch"
t_contains "rollback removes the installed packages" "pacman -Rns --noconfirm" "$(<"$T/log")"
t_eq "the old pacman database entry is restored" "old-entry" \
  "$(<"$T/pacman/local/oldpkg-1-1/desc")"

t_summary
