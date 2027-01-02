#!/bin/bash
# Suite: package-migration - hardened migration runner, per-hook first-run
# markers and vb-setup pristine/.vbnew behaviour.

source "$(dirname "${BASH_SOURCE[0]}")/../../../../tests/shell/lib/lib.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../../../../tests/shell/lib/harness.sh"

t_init "package-migration" "migration runner, vb-setup dotfile updates and per-hook first-run markers"

require_tools bash env git grep mkdir mktemp python3 rm sleep

ROOT="$VIBRANIUM_DIR"
MIGRATE="$ROOT/src/commands/vb-update-migrate"
SETUP="$ROOT/src/commands/vb-setup"
FIRSTRUN="$ROOT/src/commands/vb-util-first-run"
T="$(mktemp -d "${TMPDIR:-/tmp}/vb-pkg-mig.XXXXXX")"
trap_add 'rm -rf "$T"'

run_migrate() {
  local root=$1 state=$2 home=$3; shift 3
  env -i PATH=/usr/bin:/bin HOME="$home" XDG_CONFIG_HOME="$home/.config" \
    XDG_STATE_HOME="$home/.local/state" \
    VIBRANIUM="$root" VIBRANIUM_STATE="$state" "$MIGRATE" "$@"
}

t_section "migration identity and compatibility markers"
mkdir -p "$T/root/migrations" "$T/state/migrations" "$T/home/.config"
printf '#!/bin/bash\necho run >> "$HOME/count"\n' > "$T/root/migrations/100-a.sh"
chmod +x "$T/root/migrations/100-a.sh"
: > "$T/state/migrations/100-a.sh"
run_migrate "$T/root" "$T/state" "$T/home" >/dev/null 2>&1
t_eq "a legacy basename marker reads as applied" "0" "$?"
t_no_file "the legacy run script did not execute" "$T/home/count"
t_file "the legacy marker records the current content hash" "$T/state/migrations/.hashes/100-a.sh"
run_migrate "$T/root" "$T/state" "$T/home" --list > "$T/list.txt"
t_contains "list shows the applied hash state" $'100-a.sh\tapplied' "$(cat "$T/list.txt")"
printf '#!/bin/bash\necho run2 >> "$HOME/count"\n' > "$T/root/migrations/100-a.sh"
run_migrate "$T/root" "$T/state" "$T/home" >/dev/null 2>&1
t_eq "a changed content hash does not re-run the migration" "0" "$?"
t_no_file "no marker script runs after a content change" "$T/home/count"
run_migrate "$T/root" "$T/state" "$T/home" --list > "$T/list2.txt"
t_contains "list reports changed content" $'100-a.sh\tchanged' "$(cat "$T/list2.txt")"

t_section "failure restores declared paths and records non-interactive failure"
mkdir -p "$T/root2/migrations" "$T/state2" "$T/home2/.config/keep"
printf 'original\n' > "$T/home2/.config/keep/file"
printf '#!/bin/bash\n# vb-side-effects: state-files\n# vb-backup: ~/.config/keep\nprintf changed > "$HOME/.config/keep/file"\necho ran >> "$HOME/fail-count"\nexit 1\n' \
  > "$T/root2/migrations/100-fail.sh"
chmod +x "$T/root2/migrations/100-fail.sh"
set +e
run_migrate "$T/root2" "$T/state2" "$T/home2" --timeout 5 > "$T/fail.out" 2>&1
rc=$?
set -e
t_eq "a failing migration exits non-zero" "1" "$rc"
t_eq "the backed-up file is restored" "original" "$(cat "$T/home2/.config/keep/file")"
t_eq "the failed migration ran once" "1" "$(wc -l < "$T/home2/fail-count" | tr -d ' ')"
t_no_file "no success marker is written for a failed migration" "$T/state2/migrations/100-fail.sh"
t_file "the failure record is written" "$T/state2/migrations/migration-failure.json"
t_contains "history records failure and declared side effects" '"status": "failed"' \
  "$(cat "$T/state2/migrations/history.jsonl")"
t_contains "the failure record names the reason" '"reason": "exit 1"' \
  "$(cat "$T/state2/migrations/migration-failure.json")"

t_section "timeout kills the process group"
printf '#!/bin/bash\nsleep 30\n' > "$T/root2/migrations/100-fail.sh"
start=$SECONDS
set +e
run_migrate "$T/root2" "$T/state2" "$T/home2" --timeout 1 > "$T/timeout.out" 2>&1
rc=$?
set -e
elapsed=$((SECONDS - start))
t_eq "the timed-out migration exits non-zero" "1" "$rc"
t_true "the runner returns promptly after the timeout" test "$elapsed" -lt 10
t_contains "the failure records a timeout" 'timed out' "$(cat "$T/state2/migrations/migration-failure.json")"

t_section "backup quota and unknown side effects fail before running"
mkdir -p "$T/root3/migrations" "$T/state3" "$T/home3/big"
dd if=/dev/zero of="$T/home3/big/file" bs=1024 count=32 2>/dev/null
printf '#!/bin/bash\n# vb-backup: ~/big\necho ran >> "$HOME/quota-count"\n' > "$T/root3/migrations/100-big.sh"
chmod +x "$T/root3/migrations/100-big.sh"
set +e
env -i PATH=/usr/bin:/bin HOME="$T/home3" VIBRANIUM="$T/root3" \
  VIBRANIUM_STATE="$T/state3" VB_MIGRATION_BACKUP_QUOTA=1024 \
  "$MIGRATE" > "$T/quota.out" 2>&1
rc=$?
set -e
t_eq "a backup over quota fails" "1" "$rc"
t_no_file "the quota-failed migration did not run" "$T/home3/quota-count"
t_contains "the quota failure names quota" 'quota' "$(cat "$T/state3/migrations/migration-failure.json")"
t_eq "a quota failure leaves no temporary archive" "0" \
  "$(find "$T/state3/migrations/backups" -name '*.tmp-*' 2>/dev/null | wc -l | tr -d ' ')"
rm -f "$T/root3/migrations/100-big.sh" "$T/state3/migrations/migration-failure.json"
printf '#!/bin/bash\n# vb-side-effects: root-shell\necho ran >> "$HOME/unknown-count"\n' \
  > "$T/root3/migrations/100-unknown.sh"
chmod +x "$T/root3/migrations/100-unknown.sh"
set +e
run_migrate "$T/root3" "$T/state3" "$T/home3" > "$T/unknown.out" 2>&1
rc=$?
set -e
t_eq "an unknown declared side effect is rejected" "1" "$rc"
t_no_file "the rejected migration did not run" "$T/home3/unknown-count"
t_contains "the rejection is recorded" 'unknown declared side effect' \
  "$(cat "$T/state3/migrations/migration-failure.json")"

t_section "migration lock"
mkdir -p "$T/root4/migrations" "$T/state4/migrations"
printf '#!/bin/bash\nexit 0\n' > "$T/root4/migrations/100-lock.sh"
chmod +x "$T/root4/migrations/100-lock.sh"
( flock 9; sleep 2 ) 9>"$T/state4/migrations/.lock" &
locker=$!
sleep 0.2
set +e
env -i PATH=/usr/bin:/bin HOME="$T/home4" VIBRANIUM="$T/root4" \
  VIBRANIUM_STATE="$T/state4" VB_LOCK_TIMEOUT=0.2 \
  "$MIGRATE" > "$T/lock.out" 2>&1
rc=$?
set -e
wait "$locker" || true
t_eq "a held lock refuses a second runner" "2" "$rc"
t_no_file "the locked migration did not receive a marker" "$T/state4/migrations/100-lock.sh"

t_section "seed pre-seeds markers and hashes"
mkdir -p "$T/root5/migrations" "$T/state5"
printf '#!/bin/bash\necho seed >> "$HOME/seed-count"\n' > "$T/root5/migrations/100-seed.sh"
chmod +x "$T/root5/migrations/100-seed.sh"
run_migrate "$T/root5" "$T/state5" "$T/home" --seed >/dev/null 2>&1
t_file "seed writes the basename marker" "$T/state5/migrations/100-seed.sh"
t_file "seed writes the content hash sidecar" "$T/state5/migrations/.hashes/100-seed.sh"
run_migrate "$T/root5" "$T/state5" "$T/home" >/dev/null 2>&1
t_no_file "a seeded migration does not run" "$T/home/seed-count"

t_section "vb-setup pristine .vbnew and theme-rendered skip"
FIX="$T/fixture"
mkdir -p "$FIX/default/uwsm" "$FIX/config/vibranium/hooks/theme" \
  "$FIX/config/vibranium" "$FIX/applications" "$FIX/migrations" "$T/setup-home" "$T/fakebin"
printf 'export VIBRANIUM=/usr/share/vibranium\n' > "$FIX/default/uwsm/env"
printf '# environment v1\n' > "$FIX/config/vibranium/environment"
printf '# shipped bashrc\n' > "$FIX/config/.bashrc"
printf '# theme hook v1\n' > "$FIX/config/vibranium/hooks/theme/example.sh"
printf '#!/bin/bash\nexit 0\n' > "$FIX/migrations/100-seed.sh"
chmod +x "$FIX/migrations/100-seed.sh"
printf '#!/bin/sh\nexit 0\n' > "$T/fakebin/xdg-mime"
printf '#!/bin/sh\nexit 0\n' > "$T/fakebin/systemctl"
chmod +x "$T/fakebin/xdg-mime" "$T/fakebin/systemctl"
run_setup() {
  env -i PATH="$T/fakebin:/usr/bin:/bin" HOME="$T/setup-home" \
    XDG_CONFIG_HOME="$T/setup-home/.config" XDG_DATA_HOME="$T/setup-home/.local/share" \
    XDG_STATE_HOME="$T/setup-home/.local/state" \
    VB_SETUP_SHARE="$FIX" VB_SETUP_SKIP_SYSTEMD=1 "$SETUP" "$@"
}
mkdir -p "$T/setup-home/.local/share/vibranium" \
  "$T/setup-home/.local/state/vibranium/backup/20270102T000000-1/system"
printf 'backup\n' > "$T/setup-home/.local/state/vibranium/backup/20270102T000000-1/system/logind.conf"
run_setup install >/dev/null 2>&1
t_eq "vb-setup install succeeds" "0" "$?"
t_file "vb-setup installs dotfiles" "$T/setup-home/.config/vibranium/environment"
t_file "vb-setup seeds migrations on first install" "$T/setup-home/.local/state/vibranium/migrations/100-seed.sh"
t_file "vb-setup creates the first-run marker only for a fresh setup" \
  "$T/setup-home/.local/state/vibranium/first-run"
t_contains "vb-setup configures the FileChooser portal on a fresh install" \
  "org.freedesktop.impl.portal.FileChooser=vibranium;gtk" \
  "$(cat "$T/setup-home/.config/xdg-desktop-portal/portals.conf" 2>/dev/null || true)"
printf 'user edit\n' >> "$T/setup-home/.config/vibranium/environment"
printf '# environment v2\n' > "$FIX/config/vibranium/environment"
mkdir -p "$T/setup-home/.local/state/vibranium/theme"
printf 'rendered\n' > "$T/setup-home/.local/state/vibranium/theme/rendered"
rm -f "$T/setup-home/.config/vibranium/hooks/theme/example.sh"
ln -sfn "$T/setup-home/.local/state/vibranium/theme/rendered" \
  "$T/setup-home/.config/vibranium/hooks/theme/example.sh"
printf '# theme hook v2\n' > "$FIX/config/vibranium/hooks/theme/example.sh"
rm -f "$T/setup-home/.local/state/vibranium/first-run"
run_setup install >/dev/null 2>&1
t_eq "a second install succeeds" "0" "$?"
t_contains "user edits are preserved" 'user edit' "$(<"$T/setup-home/.config/vibranium/environment")"
t_file "a changed template is offered as .vbnew" "$T/setup-home/.config/vibranium/environment.vbnew"
t_contains ".vbnew contains the new pristine template" '# environment v2' \
  "$(<"$T/setup-home/.config/vibranium/environment.vbnew")"
t_true "a theme-rendered symlink is ignored" \
  test -L "$T/setup-home/.config/vibranium/hooks/theme/example.sh"
t_no_file "no .vbnew is produced for a theme-rendered file" \
  "$T/setup-home/.config/vibranium/hooks/theme/example.sh.vbnew"
t_no_file "a non-fresh install does not re-arm first-run" \
  "$T/setup-home/.local/state/vibranium/first-run"

t_section "installer takeover backs up and replaces shipped conflicts"
TO="$T/takeover-home"
mkdir -p "$TO/.config/uwsm" "$TO/.config/vibranium" "$TO/.local/share/vibranium/data/system/uwsm" \
  "$TO/.local/state" "$TO/.local/share"
ln -s old-target "$TO/.local/share/vibranium/data/system/uwsm/env"
ln -s "$TO/.local/share/vibranium/data/system/uwsm/env" "$TO/.config/uwsm/env"
printf 'old user env\n' > "$TO/.config/vibranium/environment"
printf '# default arch bashrc\n' > "$TO/.bashrc"
env -i PATH="$T/fakebin:/usr/bin:/bin" HOME="$TO" \
  XDG_CONFIG_HOME="$TO/.config" XDG_DATA_HOME="$TO/.local/share" \
  XDG_STATE_HOME="$TO/.local/state" \
  VB_SETUP_SHARE="$FIX" VB_SETUP_SKIP_SYSTEMD=1 \
  VB_SETUP_TAKEOVER=1 VB_SETUP_FRESH=1 _VB_BACKUP_RUN=takeover-run \
  "$SETUP" install >/dev/null 2>&1
t_eq "vb-setup takeover install succeeds" "0" "$?"
t_eq "a shipped config replaces the pre-existing file" '# environment v2' \
  "$(<"$TO/.config/vibranium/environment")"
t_eq "the replaced file is backed up" 'old user env' \
  "$(<"$TO/.local/state/vibranium/backup/takeover-run/home/.config/vibranium/environment")"
t_file "the takeover backup has a manifest" \
  "$TO/.local/state/vibranium/backup/takeover-run/manifest.log"
t_true "the old uwsm env symlink is replaced by the packaged file" \
  test ! -L "$TO/.config/uwsm/env"
t_eq "the packaged uwsm env content is installed" \
  'export VIBRANIUM=/usr/share/vibranium' "$(<"$TO/.config/uwsm/env")"
t_eq "a shipped root dotfile replaces the pre-existing .bashrc" '# shipped bashrc' \
  "$(<"$TO/.bashrc")"
t_eq "the old .bashrc is backed up" '# default arch bashrc' \
  "$(<"$TO/.local/state/vibranium/backup/takeover-run/home/.bashrc")"
t_eq "the replaced uwsm env symlink is backed up" \
  "$TO/.local/share/vibranium/data/system/uwsm/env" \
  "$(readlink "$TO/.local/state/vibranium/backup/takeover-run/home/.config/uwsm/env")"
printf 'second old env\n' > "$TO/.config/vibranium/environment"
env -i PATH="$T/fakebin:/usr/bin:/bin" HOME="$TO" \
  XDG_CONFIG_HOME="$TO/.config" XDG_DATA_HOME="$TO/.local/share" \
  XDG_STATE_HOME="$TO/.local/state" \
  VB_SETUP_SHARE="$FIX" VB_SETUP_SKIP_SYSTEMD=1 \
  VB_SETUP_TAKEOVER=1 VB_SETUP_FRESH=1 _VB_BACKUP_RUN=takeover-run-2 \
  "$SETUP" install >/dev/null 2>&1
t_eq "a repeat takeover still replaces a managed conflict" "0" "$?"
t_eq "the replaced managed file carries the packaged template" '# environment v2' \
  "$(<"$TO/.config/vibranium/environment")"
run_setup remove >/dev/null 2>&1
t_eq "vb-setup remove succeeds" "0" "$?"
t_file "remove keeps the user-modified file" "$T/setup-home/.config/vibranium/environment"
t_no_file "remove keeps user data and drops .vbnew" "$T/setup-home/.config/vibranium/environment.vbnew"

t_section "package install removes pathless legacy checkout units"
CLEAN="$T/legacy-cleanup-home"
mkdir -p "$CLEAN/.config/systemd/user/default.target.wants" \
  "$CLEAN/.local/state"
for unit in alacritty.service fetch-arch-updates.timer vibranium-update.timer \
  vibranium-audio.path vibranium-shell.service; do
  printf '[Unit]\nDescription=legacy %s\n' "$unit" \
    > "$CLEAN/.config/systemd/user/$unit"
done
printf '[Unit]\nDescription=user unit\n' \
  > "$CLEAN/.config/systemd/user/custom.service"
ln -s ../vibranium-update.timer \
  "$CLEAN/.config/systemd/user/default.target.wants/vibranium-update.timer"
ln -s ../custom.service \
  "$CLEAN/.config/systemd/user/default.target.wants/custom.service"
env -i PATH="$T/fakebin:/usr/bin:/bin" HOME="$CLEAN" \
  XDG_CONFIG_HOME="$CLEAN/.config" \
  XDG_DATA_HOME="$CLEAN/.local/share" \
  XDG_STATE_HOME="$CLEAN/.local/state" \
  _VB_BACKUP_RUN=legacy-cleanup \
  bash -c 'source "$1"; source "$2"; cleanup_legacy_session_files' _ \
  "$ROOT/data/system/install/helpers/05-backup.sh" \
  "$ROOT/data/system/install/helpers/30-session-cleanup.sh" > /dev/null 2>&1
t_eq "legacy session cleanup succeeds" "0" "$?"
for unit in alacritty.service fetch-arch-updates.timer vibranium-update.timer \
  vibranium-audio.path vibranium-shell.service; do
  t_no_file "legacy user unit $unit is removed" \
    "$CLEAN/.config/systemd/user/$unit"
  t_file "legacy user unit $unit is backed up" \
    "$CLEAN/.local/state/vibranium/backup/legacy-cleanup/home/.config/systemd/user/$unit"
done
t_no_file "the removed timer's wants link is removed" \
  "$CLEAN/.config/systemd/user/default.target.wants/vibranium-update.timer"
t_file "an unrelated user unit is kept" \
  "$CLEAN/.config/systemd/user/custom.service"
t_file "an unrelated wants link is kept" \
  "$CLEAN/.config/systemd/user/default.target.wants/custom.service"

t_section "package install prepares a blobless update source cache"
CACHE_HOME="$T/source-cache-home"
run_source_cache() {
  env -i PATH="$T/fakebin:/usr/bin:/bin" HOME="$CACHE_HOME" \
    XDG_CACHE_HOME="$CACHE_HOME/.cache" VB_INSTALL_REPO_URL="$1" \
    bash -c 'source "$1"; prepare_package_source_cache' _ \
    "$ROOT/data/system/install/helpers/40-package-source-cache.sh" \
    > /dev/null 2>&1
}
run_source_cache "https://example.invalid/vibranium-one"
t_eq "the package source cache is prepared" "0" "$?"
run_source_cache "https://example.invalid/vibranium-two"
t_eq "preparing the source cache is idempotent" "0" "$?"
SOURCE_CACHE="$CACHE_HOME/.cache/vibranium/source"
t_eq "the source cache origin is updated" "https://example.invalid/vibranium-two" \
  "$(git -C "$SOURCE_CACHE" remote get-url origin)"
t_eq "the source cache marks origin promisor" "true" \
  "$(git -C "$SOURCE_CACHE" config remote.origin.promisor)"
t_eq "the source cache is a blobless partial clone" "blob:none" \
  "$(git -C "$SOURCE_CACHE" config remote.origin.partialclonefilter)"

t_section "first-run hooks split pre-login/in-session with per-hook markers"
FR="$T/firstrun-root"
mkdir -p "$FR/install/first-run" "$T/fr-state" "$T/fr-home"
for name in 11-mimetype.sh 81-copy-desktop-files.sh 99-directories.sh; do
  printf '#!/bin/bash\necho %s >> "$HOME/fr-count"\n' "$name" > "$FR/install/first-run/$name"
  chmod +x "$FR/install/first-run/$name"
done
printf '#!/bin/bash\necho session >> "$HOME/fr-count"\n' > "$FR/install/first-run/20-session.sh"
chmod +x "$FR/install/first-run/20-session.sh"
printf '#!/bin/bash\necho fail >> "$HOME/fr-count"\n[[ ! -f "$HOME/fr-fixed" ]] && exit 1\nexit 0\n' \
  > "$FR/install/first-run/30-fail.sh"
chmod +x "$FR/install/first-run/30-fail.sh"
: > "$T/fr-state/first-run"
run_fr() {
  env -i PATH="$T/fakebin:/usr/bin:/bin" HOME="$T/fr-home" \
    XDG_CONFIG_HOME="$T/fr-home/.config" XDG_STATE_HOME="$T/fr-home/.local/state" \
    VIBRANIUM="$FR" VIBRANIUM_STATE="$T/fr-state" "$FIRSTRUN" "$@"
}
run_fr --phase pre-login >/dev/null 2>&1
t_eq "pre-login phase runs only pre-login hooks" "3" \
  "$(wc -l < "$T/fr-home/fr-count" | tr -d ' ')"
t_file "pre-login hooks get per-hook success markers" \
  "$T/fr-state/first-run.d/11-mimetype.sh.done"
t_no_file "pre-login phase does not mark in-session hooks" \
  "$T/fr-state/first-run.d/20-session.sh.done"
t_file "the legacy marker survives a partial phase" "$T/fr-state/first-run"
set +e
run_fr --phase in-session >/dev/null 2>&1
set -e
t_file "in-session hooks run and mark success" "$T/fr-state/first-run.d/20-session.sh.done"
t_file "a failed hook records only its own failed marker" \
  "$T/fr-state/first-run.d/30-fail.sh.failed"
t_no_file "a failed hook is not marked done" "$T/fr-state/first-run.d/30-fail.sh.done"
t_file "the legacy marker remains until every hook succeeds" "$T/fr-state/first-run"
t_eq "a failed hook did not delete another hook's marker" "1" \
  "$(grep -c session "$T/fr-home/fr-count")"
before=$(grep -c '^fail$' "$T/fr-home/fr-count")
: > "$T/fr-home/fr-fixed"
run_fr >/dev/null 2>&1
t_eq "retry runs only the failed hook" "$((before + 1))" \
  "$(grep -c '^fail$' "$T/fr-home/fr-count")"
t_eq "successful hooks are not rerun" "1" "$(grep -c session "$T/fr-home/fr-count")"
t_no_file "the legacy marker clears after all hooks succeed" "$T/fr-state/first-run"

t_section "theme wallpapers do not trip the backup quota"
mkdir -p "$T/root7/migrations" "$T/state7" \
  "$T/home7/.config/vibranium/themes/demo/backgrounds"
dd if=/dev/zero of="$T/home7/.config/vibranium/themes/demo/backgrounds/wall.png" \
  bs=1024 count=32 2>/dev/null
printf '#!/bin/bash\n# vb-side-effects: state-files\necho wall >> "$HOME/wall-count"\n' \
  > "$T/root7/migrations/100-wall.sh"
chmod +x "$T/root7/migrations/100-wall.sh"
env -i PATH=/usr/bin:/bin HOME="$T/home7" XDG_CONFIG_HOME="$T/home7/.config" \
  VIBRANIUM="$T/root7" VIBRANIUM_STATE="$T/state7" VB_MIGRATION_BACKUP_QUOTA=4096 \
  "$MIGRATE" >/dev/null 2>&1
t_eq "a migration succeeds when only wallpapers exceed the quota" "0" "$?"
t_eq "the wallpaper migration ran" "1" "$(wc -l < "$T/home7/wall-count" | tr -d ' ')"

t_section "failed migration restore preserves skipped wallpaper trees"
mkdir -p "$T/root8/migrations" "$T/state8" \
  "$T/home8/.config/vibranium/themes/demo/backgrounds"
printf 'original\n' > "$T/home8/.config/vibranium/settings.json"
printf 'wallpaper\n' > "$T/home8/.config/vibranium/themes/demo/backgrounds/wall.png"
printf '#!/bin/bash\n# vb-side-effects: state-files\nprintf changed > "$HOME/.config/vibranium/settings.json"\nexit 1\n' \
  > "$T/root8/migrations/100-fail-theme.sh"
chmod +x "$T/root8/migrations/100-fail-theme.sh"
set +e
env -i PATH=/usr/bin:/bin HOME="$T/home8" XDG_CONFIG_HOME="$T/home8/.config" \
  XDG_STATE_HOME="$T/home8/.local/state" VIBRANIUM="$T/root8" \
  VIBRANIUM_STATE="$T/state8" VB_MIGRATION_BACKUP_QUOTA=4096 \
  "$MIGRATE" --timeout 5 > "$T/theme-fail.out" 2>&1
rc=$?
set -e
t_eq "the failing theme migration exits non-zero" "1" "$rc"
t_eq "the declared file is restored on failure" "original" \
  "$(<"$T/home8/.config/vibranium/settings.json")"
t_eq "a skipped wallpaper tree survives restore" "wallpaper" \
  "$(<"$T/home8/.config/vibranium/themes/demo/backgrounds/wall.png")"

t_section "only root migrations ask for sudo and keep the controlling session"
mkdir -p "$T/root9/migrations" "$T/state9" "$T/home9" "$T/sudo-bin"
cat > "$T/sudo-bin/sudo" <<'EOF'
#!/bin/bash
printf '%s\n' "$*" >> "${SUDO_LOG:?}"
exit 0
EOF
chmod +x "$T/sudo-bin/sudo"
printf '#!/bin/bash\nawk %s /proc/$$/stat > "$HOME/noroot-sid"\necho ok >> "$HOME/noroot-ran"\n' \
  "'{print \$6}'" > "$T/root9/migrations/100-noroot.sh"
chmod +x "$T/root9/migrations/100-noroot.sh"
run_migrate_sudo() {
  env -i PATH="$T/sudo-bin:/usr/bin:/bin" HOME="$T/home9" \
    XDG_CONFIG_HOME="$T/home9/.config" XDG_STATE_HOME="$T/home9/.local/state" \
    VIBRANIUM="$T/root9" VIBRANIUM_STATE="$T/state9" SUDO_LOG="$T/sudo.log" \
    "$MIGRATE" "$@"
}
test_sid="$(awk '{print $6}' /proc/$$/stat)"
run_migrate_sudo >/dev/null 2>&1
t_eq "a non-root migration succeeds" "0" "$?"
t_no_file "a non-root migration does not ask for sudo" "$T/sudo.log"
t_ne "a non-root migration runs detached from the terminal session" \
  "$test_sid" "$(<"$T/home9/noroot-sid")"
printf '#!/bin/bash\n# vb-needs-root: true\nawk %s /proc/$$/stat > "$HOME/root-sid"\n' \
  "'{print \$6}'" > "$T/root9/migrations/200-root.sh"
chmod +x "$T/root9/migrations/200-root.sh"
run_migrate_sudo >/dev/null 2>&1
t_eq "a root migration succeeds" "0" "$?"
t_contains "a root migration authenticates sudo once" "-n true" "$(<"$T/sudo.log")"
t_eq "a root migration keeps the controlling session" \
  "$test_sid" "$(<"$T/home9/root-sid")"

t_section "migration 1800000001 keeps explicit MIME choices"
mkdir -p "$T/migrate8/config" "$T/migrate8/data/applications" "$T/migrate8/bin"
printf '[Default Applications]\ntext/plain=kate.desktop\n' > "$T/migrate8/config/mimeapps.list"
cat > "$T/migrate8/bin/xdg-mime" <<'EOF'
#!/bin/bash
printf '%s\n' "$*" >> "$FAKE_XDG_LOG"
EOF
chmod +x "$T/migrate8/bin/xdg-mime"
: > "$T/migrate8/xdg.log"
env -i PATH="$T/migrate8/bin:/usr/bin:/bin" HOME="$T/migrate8" \
  XDG_CONFIG_HOME="$T/migrate8/config" XDG_DATA_HOME="$T/migrate8/data" \
  FAKE_XDG_LOG="$T/migrate8/xdg.log" bash "$ROOT/migrations/1800000001.sh"
t_not_contains "an explicit text/plain default is preserved" "text/plain" \
  "$(<"$T/migrate8/xdg.log")"
t_contains "missing defaults are still filled" "inode/directory" \
  "$(<"$T/migrate8/xdg.log")"
t_contains "the existing mimeapps entry is unchanged" "text/plain=kate.desktop" \
  "$(<"$T/migrate8/config/mimeapps.list")"

t_section "migration 1800000002 retires a Tyrian theme selection"
mkdir -p "$T/migrate9/state" "$T/migrate9/config/vibranium/themes"
printf 'tyrian\n' > "$T/migrate9/state/theme.name"
env -i PATH=/usr/bin:/bin HOME="$T/migrate9" XDG_STATE_HOME="$T/migrate9/state-home" \
  XDG_CONFIG_HOME="$T/migrate9/config" VIBRANIUM_STATE="$T/migrate9/state" \
  bash "$ROOT/migrations/1800000002.sh"
t_eq "a Tyrian selection falls back to vibranium" "vibranium" \
  "$(<"$T/migrate9/state/theme.name")"
printf 'tyrian\n' > "$T/migrate9/state/theme.name"
mkdir -p "$T/migrate9/config/vibranium/themes/tyrian"
env -i PATH=/usr/bin:/bin HOME="$T/migrate9" \
  XDG_CONFIG_HOME="$T/migrate9/config" VIBRANIUM_STATE="$T/migrate9/state" \
  bash "$ROOT/migrations/1800000002.sh"
t_eq "a user-installed Tyrian theme selection is kept" "tyrian" \
  "$(<"$T/migrate9/state/theme.name")"

t_section "migration 1800000003 retargets checkout data paths in user files"
mkdir -p "$T/migrate10/home/.config/uwsm" "$T/migrate10/home/.config/hypr/hyprland.conf.d" \
  "$T/migrate10/home/.config/vibranium"
ln -sfn "$ROOT/default/uwsm/env" "$T/migrate10/home/.config/uwsm/env"
ln -sfn "$ROOT/default/hypr/animations/fast.lua" \
  "$T/migrate10/home/.config/hypr/hyprland.conf.d/animations.lua"
printf 'local vibranium_install = os.getenv("VIBRANIUM")\nlocal VIBRANIUM = vibranium_install .. "/default/hypr"\n' \
  > "$T/migrate10/home/.config/hypr/hyprland.lua"
printf '  source "$VIBRANIUM/default/uwsm/gpu-env"\n' \
  > "$T/migrate10/home/.config/vibranium/environment"
env -i PATH=/usr/bin:/bin HOME="$T/migrate10/home" \
  XDG_CONFIG_HOME="$T/migrate10/home/.config" VIBRANIUM="$ROOT" \
  bash "$ROOT/migrations/1800000003.sh"
t_eq "the checkout-path migration succeeds" "0" "$?"
t_eq "the uwsm env link follows the data home" "$ROOT/data/system/uwsm/env" \
  "$(readlink "$T/migrate10/home/.config/uwsm/env")"
t_eq "the animation preset link follows the data home" "$ROOT/data/hypr/animations/fast.lua" \
  "$(readlink "$T/migrate10/home/.config/hypr/hyprland.conf.d/animations.lua")"
t_contains "the Hyprland loader prefers the checkout data home" "/data/hypr" \
  "$(<"$T/migrate10/home/.config/hypr/hyprland.lua")"
t_contains "the environment falls back to the checkout gpu env" "data/system/uwsm/gpu-env" \
  "$(<"$T/migrate10/home/.config/vibranium/environment")"

t_section "vb-setup does not re-arm first-run hooks for existing installs"
mkdir -p "$FIX/install/first-run" "$T/existing-home/.local/state/vibranium"
printf '#!/bin/bash\necho ran >> "$HOME/hook-ran"\n' > "$FIX/install/first-run/10-old.sh"
chmod +x "$FIX/install/first-run/10-old.sh"
printf 'old state\n' > "$T/existing-home/.local/state/vibranium/state"
env -i PATH="$T/fakebin:/usr/bin:/bin" HOME="$T/existing-home" \
  XDG_CONFIG_HOME="$T/existing-home/.config" XDG_DATA_HOME="$T/existing-home/.local/share" \
  XDG_STATE_HOME="$T/existing-home/.local/state" \
  VB_SETUP_SHARE="$FIX" VB_SETUP_SKIP_SYSTEMD=1 "$SETUP" install >/dev/null 2>&1
t_eq "vb-setup install succeeds for an existing install" "0" "$?"
t_no_file "an existing install does not re-arm the first-run marker" \
  "$T/existing-home/.local/state/vibranium/first-run"
t_file "existing installs get per-hook done markers" \
  "$T/existing-home/.local/state/vibranium/first-run.d/10-old.sh.done"
t_no_file "existing installs do not re-run new-user hooks" "$T/existing-home/hook-ran"

t_section "startup continues after a failing first-run hook"
mkdir -p "$T/startup-root/default/hooks/startup" \
  "$T/startup-home/.config/autostart" "$T/startup-home/.local/state/vibranium" \
  "$T/startup-fakebin" "$T/startup-runtime" "$T/startup-cache"
printf '#!/bin/bash\necho firstrun >> "$HOME/firstrun-ran"\nexit 1\n' \
  > "$T/startup-fakebin/vb-util-first-run"
printf '#!/bin/bash\nprintf "%%s\\n" "$*" >> "$HOME/autostart-ran"\n' \
  > "$T/startup-fakebin/app2unit"
printf '#!/bin/bash\necho hook >> "$HOME/startup-hook-ran"\n' \
  > "$T/startup-root/default/hooks/startup/10-hook.sh"
chmod +x "$T/startup-fakebin/vb-util-first-run" "$T/startup-fakebin/app2unit" \
  "$T/startup-root/default/hooks/startup/10-hook.sh"
printf '[Desktop Entry]\nExec=example-app --flag\n' \
  > "$T/startup-home/.config/autostart/example.desktop"
: > "$T/startup-home/.local/state/vibranium/first-run"
env -i PATH="$T/startup-fakebin:$ROOT/src/commands:/usr/bin:/bin" HOME="$T/startup-home" \
  XDG_CONFIG_HOME="$T/startup-home/.config" \
  VIBRANIUM="$T/startup-root" VIBRANIUM_STATE="$T/startup-home/.local/state/vibranium" \
  VIBRANIUM_CACHE="$T/startup-cache" VIBRANIUM_RUNTIME="$T/startup-runtime" \
  "$ROOT/src/commands/vb-core-startup" >/dev/null 2>&1
for _ in $(seq 1 30); do
  [[ -f "$T/startup-home/autostart-ran" && -f "$T/startup-home/startup-hook-ran" ]] && break
  sleep 0.1
done
t_file "a failing first-run hook still ran" "$T/startup-home/firstrun-ran"
t_file "autostart entries still start after a failing hook" "$T/startup-home/autostart-ran"
t_file "startup hooks still start after a failing hook" "$T/startup-home/startup-hook-ran"

t_section "failure notification offers Retry and Show log without blocking"
mkdir -p "$T/notifybin" "$T/root6/migrations" "$T/state6" "$T/home6"
cat > "$T/notifybin/notify-send" <<'EOF'
#!/bin/bash
printf '%s\n' "$*" >> "$FAKE_NOTIFY_LOG"
exit 0
EOF
chmod +x "$T/notifybin/notify-send"
printf '#!/bin/bash\nexit 1\n' > "$T/root6/migrations/100-notify.sh"
chmod +x "$T/root6/migrations/100-notify.sh"
start=$SECONDS
set +e
env -i PATH="$T/notifybin:/usr/bin:/bin" HOME="$T/home6" \
  FAKE_NOTIFY_LOG="$T/notify.log" VIBRANIUM="$T/root6" \
  VIBRANIUM_STATE="$T/state6" "$MIGRATE" > "$T/notify.out" 2>&1
rc=$?
set -e
elapsed=$((SECONDS - start))
t_eq "the failing migration exits non-zero" "1" "$rc"
t_true "the runner returns without waiting for the notification" test "$elapsed" -lt 5
for _ in $(seq 1 30); do [[ -s "$T/notify.log" ]] && break; sleep 0.1; done
t_file "the failure notification is sent" "$T/notify.log"
t_contains "the notification has a Retry action" "retry=Retry" "$(<"$T/notify.log")"
t_contains "the notification has a Show log action" "log=Show log" "$(<"$T/notify.log")"
t_contains "the notification names the migration" "100-notify.sh" "$(<"$T/notify.log")"

t_summary
