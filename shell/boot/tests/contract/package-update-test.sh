#!/bin/bash
# Suite: package-update - Update Vibranium local-build path, compatibility
# preflight, single Vibranium-only transaction, fenced package tools and the
# bounded update/fetch paths.

source "$(dirname "${BASH_SOURCE[0]}")/../../../../tests/shell/lib/lib.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../../../../tests/shell/lib/harness.sh"

t_init "package-update" "Update Vibranium package path, fences and bounded fetch"

require_tools bash bsdtar env git grep mkdir mktemp python3 rm touch

ROOT="$VIBRANIUM_DIR"
UPDATE_PACKAGES="$ROOT/src/commands/vb-update-packages"
UPDATE="$ROOT/src/commands/vb-update"
FETCH="$ROOT/src/commands/vb-update-fetch"
ARCH_FETCH="$ROOT/src/commands/vb-cmd-fetch-arch-updates"
PKG_UPDATE="$ROOT/src/commands/vb-pkg-update"
PKG_INSTALL="$ROOT/src/commands/vb-pkg-install"
VERSION="$ROOT/src/commands/vb-version"
COMPAT="$ROOT/tools/package/compat.py"
T="$(mktemp -d "${TMPDIR:-/tmp}/vb-pkg-update.XXXXXX")"
trap_add 'rm -rf "$T"'

mkdir -p "$T/src/packaging" "$T/src/tools/package" "$T/src/src/commands" \
  "$T/pkgs" "$T/home" "$T/fakebin" "$T/state" "$T/cache" "$T/run"
cp "$ROOT/packaging/compatibility.toml" "$T/src/packaging/compatibility.toml"
cp "$COMPAT" "$T/src/tools/package/compat.py"
: > "$T/src/tools/package/build.py"
: > "$T/src/src/commands/vb-lib-core"
make_pkg() {
  local name=$1 dir="$T/PKG_INFO_$$"
  mkdir -p "$dir"
  printf 'pkgname = %s\npkgver = 0.2.0-1\n' "$name" > "$dir/.PKGINFO"
  bsdtar -c --zstd -f "$T/pkgs/${name}-0.2.0-1-any.pkg.tar.zst" -C "$dir" .PKGINFO
  rm -rf "$dir"
}
for name in vibranium-core vibranium-daemon vibranium-shell vibranium-apps vibranium-themes vibranium; do
  make_pkg "$name"
done

cat > "$T/fakebin/sudo" <<'EOF'
#!/bin/bash
if [[ "$1" == "-v" ]]; then
  printf 'sudo -v\n' >> "$FAKE_LOG"
  exit 0
fi
if [[ "$1" == "-n" ]]; then shift; fi
exec "$@"
EOF
cat > "$T/fakebin/pacman" <<'EOF'
#!/bin/bash
printf 'pacman %s\n' "$*" >> "$FAKE_LOG"
case "$1" in
  -Up)
    if [[ "${FAKE_PACMAN_UP_FAIL:-0}" == 1 ]]; then exit 1; fi
    if [[ -n "${FAKE_PACMAN_EXTRA:-}" ]]; then printf '%s\n' "$FAKE_PACMAN_EXTRA"; fi
    for p in "$FAKE_PKGS"/*.pkg.tar.zst; do
      bsdtar -xOf "$p" .PKGINFO | sed -n 's/^pkgname = //p'
    done
    ;;
  -Q)
    if [[ "$2" == "vibranium-core" ]]; then echo "vibranium-core ${FAKE_INSTALLED_VERSION:-0.1.0-1}"; fi
    ;;
  -Qq)
    if [[ "$2" == "vibranium-core" && "${FAKE_NO_VIBRANIUM_CORE:-0}" != 1 ]]; then exit 0; else exit 1; fi
    ;;
  -Syu) exit 0 ;;
esac
EOF
cat > "$T/fakebin/notify-send" <<'EOF'
#!/bin/bash
printf '%s\n' "$*" >> "$FAKE_NOTIFY_LOG"
exit 0
EOF
cat > "$T/fakebin/vb-cmd-reload" <<'EOF'
#!/bin/bash
printf 'vb-cmd-reload %s\n' "$*" >> "$FAKE_LOG"
exit 0
EOF
cat > "$T/fakebin/ping" <<'EOF'
#!/bin/bash
printf 'ping %s\n' "$*" >> "$FAKE_PING_LOG"
exit 0
EOF
chmod +x "$T/fakebin/sudo" "$T/fakebin/pacman" "$T/fakebin/notify-send"   "$T/fakebin/vb-cmd-reload" "$T/fakebin/ping"
bsdtar_dir="$(dirname "$(command -v bsdtar)")"

base_env() {
  env -i PATH="$T/fakebin:$ROOT/src/commands:$bsdtar_dir:/usr/bin:/bin" HOME="$T/home" \
    XDG_CACHE_HOME="$T/cache" XDG_STATE_HOME="$T/home/.local/state" \
    XDG_RUNTIME_DIR="$T/run" \
    FAKE_LOG="$T/log" FAKE_NOTIFY_LOG="$T/notify.log" FAKE_PING_LOG="$T/ping.log" \
    FAKE_PKGS="$T/pkgs" \
    VB_PACKAGE_SOURCE="$T/src" VB_PACKAGE_PREBUILT_DIR="$T/pkgs" \
    VB_TEST_VERSION_QT6_BASE=6.13.0 VB_TEST_VERSION_QUICKSHELL=0.4.0 \
    VB_TEST_VERSION_HYPRLAND=0.60.0 "$@"
}

t_section "compatibility preflight refuses an older system"
: > "$T/log"
set +e
env -i PATH="$T/fakebin:$bsdtar_dir:/usr/bin:/bin" HOME="$T/home" \
  FAKE_LOG="$T/log" FAKE_PKGS="$T/pkgs" \
  XDG_CACHE_HOME="$T/cache" XDG_STATE_HOME="$T/home/.local/state" \
  VB_PACKAGE_SOURCE="$T/src" VB_PACKAGE_PREBUILT_DIR="$T/pkgs" \
  VB_TEST_VERSION_QT6_BASE=6.10.0 VB_TEST_VERSION_QUICKSHELL=0.4.0 \
  VB_TEST_VERSION_HYPRLAND=0.60.0 \
  "$UPDATE_PACKAGES" > "$T/compat.out" 2>&1
rc=$?
set -e
t_eq "an incompatible Qt refuses Update Vibranium" "1" "$rc"
t_contains "the refusal names compatibility" "compatibility" "$(<"$T/compat.out")"
t_not_contains "no package transaction starts on incompatibility" "pacman -U" "$(<"$T/log")"
t_not_contains "no sudo prompt is requested on incompatibility" "sudo -v" "$(<"$T/log")"

t_section "Update Vibranium installs only Vibranium packages in one transaction"
: > "$T/log"
printf '0.2.0\n' > "$T/state/update.available"
base_env VIBRANIUM_STATE="$T/state" "$UPDATE_PACKAGES" > "$T/update.out" 2>&1
t_eq "the package update succeeds" "0" "$?"
t_eq "one sudo password request is made" "1" "$(grep -c '^sudo -v$' "$T/log")"
t_eq "one pacman -U transaction is made" "1" "$(grep -c 'pacman -U --noconfirm' "$T/log")"
t_contains "the transaction contains the packages" "vibranium-core-0.2.0-1-any.pkg.tar.zst" "$(<"$T/log")"
t_not_contains "no repo refresh is performed" "-Sy" "$(<"$T/log")"
t_not_contains "no partial install is performed" "pacman -S " "$(<"$T/log")"
t_no_file "the update marker is cleared" "$T/state/update.available"

t_section "non-Vibranium transaction is refused before sudo"
: > "$T/log"
set +e
base_env VIBRANIUM_STATE="$T/state" FAKE_PACMAN_EXTRA=firefox \
  "$UPDATE_PACKAGES" > "$T/foreign.out" 2>&1
rc=$?
set -e
t_eq "a transaction touching another package is refused" "1" "$rc"
t_contains "the refusal names the foreign package" "firefox" "$(<"$T/foreign.out")"
t_contains "the refusal tells the user what to install" "install them" \
  "$(<"$T/foreign.out")"
t_not_contains "the refused transaction never installs" "pacman -U --noconfirm" "$(<"$T/log")"
: > "$T/log"
set +e
base_env VIBRANIUM_STATE="$T/state" FAKE_PACMAN_UP_FAIL=1 \
  "$UPDATE_PACKAGES" > "$T/upfail.out" 2>&1
rc=$?
set -e
t_eq "a failed transaction query stops the update" "1" "$rc"
t_contains "the failed query is reported" "could not compute" "$(<"$T/upfail.out")"
t_not_contains "a failed query never installs" "pacman -U --noconfirm" "$(<"$T/log")"

t_section "a busy application stops the package update before sudo"
mkdir -p "$T/busy-src/src/commands" "$T/busy-src/packaging" "$T/busy-src/tools/package"
cp "$ROOT/packaging/compatibility.toml" "$T/busy-src/packaging/compatibility.toml"
cp "$COMPAT" "$T/busy-src/tools/package/compat.py"
: > "$T/busy-src/tools/package/build.py"
printf 'vb::all_busy() { echo "busy: unsaved document"; return 0; }\n' \
  > "$T/busy-src/src/commands/vb-lib-core"
: > "$T/log"
set +e
base_env VIBRANIUM_STATE="$T/state" VB_PACKAGE_SOURCE="$T/busy-src" VB_PACKAGE_PREBUILT_DIR="$T/pkgs" \
  "$UPDATE_PACKAGES" > "$T/busy.out" 2>&1
rc=$?
set -e
t_eq "a busy app refuses the update" "1" "$rc"
t_contains "the busy refusal names the application state" "unsaved document" "$(<"$T/busy.out")"
t_not_contains "a busy app prevents the package transaction" "pacman -U --noconfirm" "$(<"$T/log")"

t_section "vb-update delegates package mode and rejects --nuke"
base_env VIBRANIUM_STATE="$T/state" VB_TEST_VERSION_QT6_BASE=6.10.0 \
  "$UPDATE" --nuke > "$T/nuke.out" 2>&1 && nuke_rc=0 || nuke_rc=$?
t_eq "vb-update --nuke is refused in package mode" "1" "$nuke_rc"
: > "$T/log"
base_env VIBRANIUM_STATE="$T/state" "$UPDATE" release > "$T/update-delegate.out" 2>&1
t_eq "vb-update in package mode delegates to the package updater" "0" "$?"
t_eq "delegated update runs one transaction" "1" "$(grep -c 'pacman -U --noconfirm' "$T/log")"

t_section "package tools are fenced in package mode"
set +e
base_env VB_PACKAGE_MODE=1 "$PKG_INSTALL" --help > "$T/inst.out" 2>&1
inst_rc=$?
set -e
t_eq "vb-pkg-install keeps its help in package mode" "0" "$inst_rc"
base_env VB_PACKAGE_MODE=1 "$PKG_UPDATE" --help > "$T/pkgu.out" 2>&1
t_eq "vb-pkg-update keeps its help in package mode" "0" "$?"
t_eq "no package tool process remains after help" "0" \
  "$(pgrep -fc "src/commands/vb-pkg-(install|update) --help" 2>/dev/null || true)"
: > "$T/log"
set +e
out=$(base_env VB_PACKAGE_MODE=1 "$PKG_INSTALL" --no-logo 2>&1)
rc=$?
set -e
t_eq "vb-pkg-install refuses its -Sy path in package mode" "1" "$rc"
t_contains "vb-pkg-install names the package-mode fence" "fenced in package mode" "$out"
t_contains "vb-pkg-install points to Update system" "pacman -Syu" "$out"
set +e
out=$(base_env VB_PACKAGE_MODE=1 "$PKG_UPDATE" --no-logo 2>&1)
rc=$?
set -e
t_eq "vb-pkg-update refuses its -Sy path in package mode" "1" "$rc"
t_contains "vb-pkg-update names the package-mode fence" "fenced in package mode" "$out"
t_not_contains "the fenced tools never refresh repositories" "-Sy" "$(<"$T/log")"
set +e
out=$(base_env FAKE_NO_VIBRANIUM_CORE=1 VB_PKG_RELAUNCHED=1 "$PKG_INSTALL" --no-logo 2>&1)
rc=$?
set -e
t_eq "vb-pkg-install still requires an interactive terminal in checkout mode" "1" "$rc"
t_contains "checkout mode keeps the terminal requirement" "interactive terminal" "$out"
out=$(base_env VB_PACKAGE_MODE=1 "$VERSION" -q)
t_eq "vb-version reads the package version" "0.1.0" "$out"

t_section "Update system uses the dedicated full -Syu action"
: > "$T/log"
base_env VB_PACKAGE_MODE=1 "$ROOT/src/commands/vb-update-system" > "$T/sysupdate.out" 2>&1
t_eq "vb-update-system succeeds" "0" "$?"
t_contains "Update system performs a full -Syu" "pacman -Syu" "$(<"$T/log")"
t_not_contains "Update system never performs a partial -Sy" "pacman -Sy " "$(<"$T/log")"
t_not_contains "Update system never performs a Vibranium-only -U" "pacman -U" "$(<"$T/log")"
base_env VB_PACKAGE_MODE=1 "$ROOT/src/commands/vb-update-system" --help > "$T/syshelp.out" 2>&1
t_eq "vb-update-system --help succeeds" "0" "$?"

t_section "vb-update-fetch is bounded and package-aware"
printf '0.2.0\n' > "$T/src/packaging/VERSION"
base_env VB_PACKAGE_MODE=1 VIBRANIUM_STATE="$T/state" "$FETCH" > "$T/fetch.out" 2>&1
t_eq "the package update check succeeds" "0" "$?"
t_eq "the newer local-source version is recorded" "0.2.0" "$(<"$T/state/update.available")"
printf '0.1.0\n' > "$T/src/packaging/VERSION"
base_env VB_PACKAGE_MODE=1 VIBRANIUM_STATE="$T/state" "$FETCH" >/dev/null 2>&1
t_no_file "the update marker clears when up to date" "$T/state/update.available"
t_section "vb-update-fetch follows the selected package channel"
REPO="$T/git-src"
git init -q -b master "$REPO"
git -C "$REPO" config user.email test@example.com
git -C "$REPO" config user.name Test
printf 'one\n' > "$REPO/file"
git -C "$REPO" add file
git -C "$REPO" commit -qm one
git -C "$REPO" tag v0.9.0
printf 'two\n' >> "$REPO/file"
git -C "$REPO" commit -qam two
git -C "$REPO" remote add origin "$REPO"
head_commit="$(git -C "$REPO" rev-parse HEAD)"
mkdir -p "$T/inst/usr/share/vibranium"
printf '%s\n' "$head_commit" > "$T/inst/usr/share/vibranium/build-commit"
base_env VB_PACKAGE_MODE=1 VIBRANIUM_STATE="$T/state" VB_PACKAGE_SOURCE="$REPO" \
  VB_RUNTIME_ROOT="$T/inst" VB_PACKAGE_CHANNEL=upstream "$FETCH" >/dev/null 2>&1
t_eq "fetch on the upstream channel succeeds" "0" "$?"
t_no_file "an installed upstream commit does not report the older release tag" \
  "$T/state/update.available"
base_env VB_PACKAGE_MODE=1 VIBRANIUM_STATE="$T/state" VB_PACKAGE_SOURCE="$REPO" \
  VB_RUNTIME_ROOT="$T/inst" VB_PACKAGE_CHANNEL=release "$FETCH" >/dev/null 2>&1
t_eq "the release channel reports the latest tag" "0.9.0" \
  "$(<"$T/state/update.available")"
base_env VIBRANIUM_STATE="$T/state" "$UPDATE_PACKAGES" upstream >/dev/null 2>&1
t_eq "package update on the upstream channel succeeds" "0" "$?"
t_eq "the selected package channel is persisted" "upstream" \
  "$(<"$T/state/package-channel")"
base_env VIBRANIUM_STATE="$T/state" "$UPDATE_PACKAGES" >/dev/null 2>&1
t_eq "a plain package update succeeds" "0" "$?"
t_eq "a plain package update keeps the saved channel" "upstream" \
  "$(<"$T/state/package-channel")"
rm -f "$T/state/package-channel"
set +e
base_env VIBRANIUM_STATE="$T/state" FAKE_PACMAN_UP_FAIL=1 \
  "$UPDATE_PACKAGES" release >/dev/null 2>&1
rc=$?
set -e
t_eq "a failed package update exits non-zero" "1" "$rc"
t_no_file "a failed package update does not persist the channel" \
  "$T/state/package-channel"

cat > "$T/fakebin/checkupdates" <<'EOF'
#!/bin/bash
i=0
while (( i < 130 )); do
  printf 'pkg%s 1.0-1 -> 1.1-1\n' "$i"
  i=$((i + 1))
done
EOF
chmod +x "$T/fakebin/checkupdates"
base_env VB_PACKAGE_MODE=1 VIBRANIUM_CACHE="$T/cache/vibranium" \
  "$ARCH_FETCH" > "$T/arch.out" 2>&1
t_eq "the bounded arch update fetch succeeds" "0" "$?"
t_eq "the cached update list contains every row" "130" \
  "$(wc -l < "$T/cache/vibranium/pkg-updates.list" | tr -d ' ')"
t_contains "the heavy-backlog notification is sent" "130 Packages" "$(<"$T/notify.log")"
t_no_file "no update check uses a public-IP ping probe" "$T/ping.log"

t_section "only release/upstream are package channels"
rm -f "$T/state/package-channel"
: > "$T/log"
set +e
out=$(base_env VIBRANIUM_STATE="$T/state" "$UPDATE_PACKAGES" feature-branch 2>&1)
rc=$?
set -e
t_eq "vb-update-packages refuses a named branch channel" "1" "$rc"
t_contains "the refusal names developer overlay" "vb-dev overlay on" "$out"
t_contains "the refusal names local build" "vb-dev install" "$out"
t_not_contains "a refused branch never installs packages" "pacman -U --noconfirm" "$(<"$T/log")"
set +e
out=$(base_env VIBRANIUM_STATE="$T/state" "$UPDATE" feature-branch 2>&1)
rc=$?
set -e
t_eq "vb-update refuses a named branch in package mode" "1" "$rc"
t_contains "vb-update gives developer guidance" "vb-dev" "$out"
t_no_file "a refused channel does not persist package-channel" "$T/state/package-channel"
printf 'feature-branch\n' > "$T/state/package-channel"
set +e
out=$(base_env VIBRANIUM_STATE="$T/state" "$UPDATE_PACKAGES" 2>&1)
rc=$?
set -e
t_eq "a branch saved in package-channel is refused" "1" "$rc"
t_contains "the saved-channel refusal names developer state" "not a package channel" "$out"
set +e
out=$(base_env VIBRANIUM_STATE="$T/state" VB_PACKAGE_CHANNEL=feature-branch \
  "$FETCH" 2>&1)
rc=$?
set -e
t_eq "vb-update-fetch refuses a branch passed by environment" "1" "$rc"
t_contains "fetch names developer guidance" "vb-dev" "$out"
base_env VIBRANIUM_STATE="$T/state" "$FETCH" >/dev/null 2>&1
t_eq "fetch repairs an invalid saved channel to release" "release" \
  "$(<"$T/state/package-channel")"

t_section "vb-dev-switch-channel follows the authoritative channel policy"
SWITCH="$ROOT/src/commands/vb-dev-switch-channel"
rm -f "$T/state/package-channel"
: > "$T/log"
base_env VIBRANIUM_STATE="$T/state" "$SWITCH" upstream > "$T/switch.out" 2>&1
t_eq "package-mode switch to upstream succeeds" "0" "$?"
t_eq "package-mode switch saves upstream" "upstream" "$(<"$T/state/package-channel")"
t_contains "package-mode switch asks for vb-update" "vb-update" "$(<"$T/switch.out")"
t_not_contains "package-mode switch runs no package transaction" "pacman -U" "$(<"$T/log")"
base_env VIBRANIUM_STATE="$T/state" "$SWITCH" release >/dev/null 2>&1
t_eq "package-mode switch to release succeeds" "0" "$?"
t_eq "package-mode switch saves release" "release" "$(<"$T/state/package-channel")"
set +e
out=$(base_env VIBRANIUM_STATE="$T/state" "$SWITCH" feature-branch 2>&1)
rc=$?
set -e
t_eq "package-mode switch refuses a named branch" "1" "$rc"
t_contains "the refusal directs to the developer overlay" "vb-dev overlay on" "$out"
t_eq "a refused branch leaves the saved channel intact" "release" \
  "$(<"$T/state/package-channel")"

# A checkout with a stash must never be reinterpreted as a package channel.
STASH_REPO="$T/stash-checkout"
git init -q -b master "$STASH_REPO"
git -C "$STASH_REPO" config user.email test@example.com
git -C "$STASH_REPO" config user.name Test
printf 'base\n' > "$STASH_REPO/file"
git -C "$STASH_REPO" add file
git -C "$STASH_REPO" commit -qm base
printf 'stashed\n' > "$STASH_REPO/file"
git -C "$STASH_REPO" stash push -q -m dev-work
set +e
out=$(base_env VIBRANIUM_STATE="$T/state" VIBRANIUM="$STASH_REPO" \
  VB_PACKAGE_MODE=1 "$SWITCH" release 2>&1)
rc=$?
set -e
t_eq "stashed edits block a package-channel switch" "1" "$rc"
t_contains "the stash refusal names developer state" "developer state" "$out"
set +e
out=$(base_env VIBRANIUM_STATE="$T/state" VIBRANIUM="$STASH_REPO" \
  "$SWITCH" upstream 2>&1)
rc=$?
set -e
t_eq "stashed edits block a checkout channel switch" "1" "$rc"
t_contains "checkout stash refusal names the overlay" "vb-dev overlay on" "$out"

t_section "vb-dev run/session use isolated private environments"
DEV="$ROOT/src/commands/vb-dev"
base_env VIBRANIUM_STATE="$T/state" "$DEV" --help > "$T/dev-help.out" 2>&1
t_eq "vb-dev --help succeeds" "0" "$?"
t_contains "vb-dev help lists overlay" "overlay on" "$(<"$T/dev-help.out")"
base_env VIBRANIUM_STATE="$T/state" "$DEV" run text-editor --print-env > "$T/dev-run.out" 2>&1
t_eq "vb-dev run --print-env succeeds" "0" "$?"
t_contains "run uses a private home" "VB_DEV_ISOLATED=1" "$(<"$T/dev-run.out")"
t_contains "run sets VB_DEV_MODE=run" "VB_DEV_MODE=run" "$(<"$T/dev-run.out")"
t_not_contains "run never inherits a live session bus" "DBUS_SESSION_BUS_ADDRESS" \
  "$(<"$T/dev-run.out")"
base_env VIBRANIUM_STATE="$T/state" "$DEV" session --print-env > "$T/dev-session.out" 2>&1
t_eq "vb-dev session --print-env succeeds" "0" "$?"
t_contains "session requests private D-Bus" "VB_DEV_PRIVATE_DBUS=1" \
  "$(<"$T/dev-session.out")"
t_contains "session requests a private home" "VB_DEV_PRIVATE_HOME=1" \
  "$(<"$T/dev-session.out")"
t_contains "session sets VB_DEV_MODE=session" "VB_DEV_MODE=session" \
  "$(<"$T/dev-session.out")"

t_section "vb-dev overlay is reversible with durable 3-strike removal"
CHECKOUT="$T/dev-checkout"
mkdir -p "$CHECKOUT/packaging/systemd/user" "$CHECKOUT/bin" \
  "$CHECKOUT/shell" "$CHECKOUT/data/skel/config" "$CHECKOUT/migrations" \
  "$T/state/migrations" "$T/devconfig"
cp "$ROOT/packaging/compatibility.toml" "$CHECKOUT/packaging/compatibility.toml"
cp "$ROOT/packaging/systemd/user/vibranium.service" \
  "$CHECKOUT/packaging/systemd/user/vibranium.service"
printf '#!/bin/bash\nexit 0\n' > "$CHECKOUT/bin/vibranium"
chmod +x "$CHECKOUT/bin/vibranium"
printf 'live settings\n' > "$T/state/settings.json"
printf '#!/bin/bash\n' > "$CHECKOUT/migrations/1999999999.sh"
dev_env() {
  base_env VIBRANIUM_STATE="$T/state" XDG_CONFIG_HOME="$T/devconfig" \
    VB_DEV_NO_SYSTEMCTL=1 "$@"
}
set +e
out=$(dev_env "$DEV" overlay on daemon --checkout "$CHECKOUT" --live-data 2>&1)
rc=$?
set -e
t_eq "--live-data refuses unreleased migrations" "1" "$rc"
t_contains "the live-data refusal names the migration" "1999999999.sh" "$out"
dev_env "$DEV" overlay on daemon --checkout "$CHECKOUT" > "$T/overlay-on.out" 2>&1
t_eq "overlay on succeeds with copied settings" "0" "$?"
t_contains "overlay on reports the drop-in" "1 drop-in(s)" "$(<"$T/overlay-on.out")"
t_file_contains "drop-in resets ExecStart" "ExecStart=" \
  "$T/devconfig/systemd/user/vibranium.service.d/10-vibranium-dev-overlay.conf"
t_file_contains "drop-in points VIBRANIUM_STATE at copied settings" \
  "dev-overlay/settings" \
  "$T/devconfig/systemd/user/vibranium.service.d/10-vibranium-dev-overlay.conf"
t_eq "settings were copied" "live settings" \
  "$(<"$T/state/dev-overlay/settings/settings.json")"
dev_env "$DEV" overlay status > "$T/overlay-status.out" 2>&1
t_contains "overlay status reports active" "active: daemon" "$(<"$T/overlay-status.out")"
# An active overlay blocks package updates.
: > "$T/log"
set +e
out=$(dev_env "$UPDATE_PACKAGES" 2>&1)
rc=$?
set -e
t_eq "an active overlay blocks package updates" "1" "$rc"
t_contains "the block tells the user to disable the overlay" "vb-dev overlay off" "$out"
t_not_contains "an active overlay prevents a package transaction" "pacman -U --noconfirm" \
  "$(<"$T/log")"
dev_env "$DEV" overlay strike daemon > "$T/strike1.out" 2>&1
dev_env "$DEV" overlay strike daemon > "$T/strike2.out" 2>&1
t_contains "first strike counts durably" "1/3" "$(<"$T/strike1.out")"
t_contains "second strike counts durably" "2/3" "$(<"$T/strike2.out")"
dev_env "$DEV" overlay strike daemon > "$T/strike3.out" 2>&1
t_contains "third strike removes the crash-looping overlay" "removed crash-looping overlay" \
  "$(<"$T/strike3.out")"
t_no_file "third strike deletes the managed drop-in" \
  "$T/devconfig/systemd/user/vibranium.service.d/10-vibranium-dev-overlay.conf"
dev_env "$DEV" overlay status > "$T/overlay-status2.out" 2>&1
t_contains "status reports no active overlay" "active: none" "$(<"$T/overlay-status2.out")"
t_contains "strike count survives in durable state" '"daemon": 3' \
  "$(<"$T/overlay-status2.out")"
# Re-enable, then verify explicit off is reversible.
dev_env "$DEV" overlay on daemon --checkout "$CHECKOUT" >/dev/null 2>&1
dev_env "$DEV" overlay off > "$T/overlay-off.out" 2>&1
t_eq "overlay off succeeds" "0" "$?"
t_contains "overlay off reports removed drop-in" "removed 1 drop-in(s)" \
  "$(<"$T/overlay-off.out")"
t_no_file "overlay off deletes the managed drop-in" \
  "$T/devconfig/systemd/user/vibranium.service.d/10-vibranium-dev-overlay.conf"
dev_env "$DEV" overlay off > "$T/overlay-off2.out" 2>&1
t_eq "overlay off is idempotent" "0" "$?"

t_section "vb-dev install uses release PKGBUILDs without saving a channel"
rm -f "$T/state/package-channel"
: > "$T/log"
base_env VIBRANIUM_STATE="$T/state" "$DEV" install --checkout "$T/src" \
  > "$T/dev-install.out" 2>&1
t_eq "vb-dev install succeeds" "0" "$?"
t_eq "local build performs one transaction" "1" "$(grep -c 'pacman -U --noconfirm' "$T/log")"
t_no_file "a developer local build never saves a package channel" \
  "$T/state/package-channel"

t_summary
