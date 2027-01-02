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
  local name=$1 dir="$T/PKG_INFO_$$" dep
  mkdir -p "$dir"
  {
    printf 'pkgname = %s\npkgver = 0.2.0-1\n' "$name"
    if [[ "$name" == vibranium ]]; then
      for dep in vibranium-core \
        vibranium-audio-settings vibranium-canvas vibranium-document-viewer \
        vibranium-file-manager vibranium-media-player vibranium-mpd-player \
        vibranium-paint vibranium-text-editor vibranium-yt-music \
        vibranium-themes; do
        printf 'depend = %s=0.2.0-1\n' "$dep"
      done
    fi
  } > "$dir/.PKGINFO"
  bsdtar -c --zstd -f "$T/pkgs/${name}-0.2.0-1-any.pkg.tar.zst" -C "$dir" .PKGINFO
  rm -rf "$dir"
}
for name in vibranium-core \
  vibranium-audio-settings vibranium-canvas vibranium-document-viewer \
  vibranium-file-manager vibranium-media-player vibranium-mpd-player \
  vibranium-paint vibranium-text-editor vibranium-yt-music \
  vibranium-themes vibranium; do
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
    case "$2" in
      vibranium-core) echo "vibranium-core ${FAKE_INSTALLED_VERSION:-0.1.0-1}" ;;
      vibranium-daemon|vibranium-shell)
        if [[ "${FAKE_LEGACY_PACKAGES:-0}" == 1 ]]; then
          echo "$2 0.1.0-1"
        else
          exit 1
        fi
        ;;
    esac
    ;;
  -Qi)
    if [[ -n "${FAKE_FOREIGN_CONFLICT:-}" ]]; then
      if [[ -n "${COLUMNS:-}" ]]; then
        printf 'Name            : foreign-tool\nConflicts With  : filler-one filler-two\n                  filler-three %s\n' "$FAKE_FOREIGN_CONFLICT"
      else
        printf 'Name            : foreign-tool\nConflicts With  : %s\n' "$FAKE_FOREIGN_CONFLICT"
      fi
    fi
    ;;
  -Qq)
    if [[ "$2" == "vibranium-core" && "${FAKE_NO_VIBRANIUM_CORE:-0}" != 1 ]]; then exit 0; else exit 1; fi
    ;;
  -Qu) printf 'foo 1.0-1 -> 1.1-1\n' ;;
  -Syu) exit 0 ;;
esac
EOF
cat > "$T/fakebin/yay" <<'EOF'
#!/bin/bash
printf 'yay %s\n' "$*" >> "$FAKE_LOG"
case "$*" in
  -Qum|-Qu) printf 'foo 1.0-1 -> 1.1-1\n' ;;
esac
exit 0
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
cat > "$T/fakebin/vb-shell" <<'EOF'
#!/bin/bash
printf 'vb-shell %s\n' "$*" >> "$FAKE_LOG"
exit 0
EOF
cat > "$T/fakebin/busctl" <<'EOF'
#!/bin/bash
bus=""
prev=""
for a in "$@"; do
  if [[ "$prev" == "call" ]]; then bus="$a"; break; fi
  prev="$a"
done
printf 'Call failed: Name "%s" does not exist\n' "$bus" >&2
exit 1
EOF
cat > "$T/fakebin/ping" <<'EOF'
#!/bin/bash
printf 'ping %s\n' "$*" >> "$FAKE_PING_LOG"
exit 0
EOF
chmod +x "$T/fakebin/sudo" "$T/fakebin/pacman" "$T/fakebin/yay" "$T/fakebin/notify-send"   "$T/fakebin/vb-cmd-reload" "$T/fakebin/vb-shell" "$T/fakebin/busctl" "$T/fakebin/ping"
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

cache_env() {
  env -i PATH="$T/fakebin:$T/cachebin:$ROOT/src/commands:$bsdtar_dir:/usr/bin:/bin" \
    HOME="$T/home" XDG_CACHE_HOME="$T/cache-clone" \
    XDG_STATE_HOME="$T/home/.local/state" XDG_RUNTIME_DIR="$T/run" \
    FAKE_LOG="$T/log" FAKE_NOTIFY_LOG="$T/notify.log" FAKE_PING_LOG="$T/ping.log" \
    FAKE_PKGS="$T/pkgs" \
    VB_TEST_VERSION_QT6_BASE=6.13.0 VB_TEST_VERSION_QUICKSHELL=0.4.0 \
    VB_TEST_VERSION_HYPRLAND=0.60.0 "$@"
}

# Interactive commands relaunch themselves without a terminal; run them on a pty.
base_pty() {
  local cmd
  cmd="$(printf '%q ' "$@")"
  env -i TERM=dumb PATH="$T/fakebin:$ROOT/src/commands:$bsdtar_dir:/usr/bin:/bin" HOME="$T/home" \
    XDG_CACHE_HOME="$T/cache" XDG_STATE_HOME="$T/home/.local/state" \
    XDG_RUNTIME_DIR="$T/run" \
    FAKE_LOG="$T/log" FAKE_NOTIFY_LOG="$T/notify.log" FAKE_PING_LOG="$T/ping.log" \
    FAKE_PKGS="$T/pkgs" \
    VB_PACKAGE_SOURCE="$T/src" VB_PACKAGE_PREBUILT_DIR="$T/pkgs" \
    VB_TEST_VERSION_QT6_BASE=6.13.0 VB_TEST_VERSION_QUICKSHELL=0.4.0 \
    VB_TEST_VERSION_HYPRLAND=0.60.0 \
    script -qec "$cmd" /dev/null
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
t_not_contains "a normal update keeps pacman's own conflict stop" "--ask=4" "$(<"$T/log")"
t_contains "the transaction contains the packages" "vibranium-core-0.2.0-1-any.pkg.tar.zst" "$(<"$T/log")"
for name in vibranium-core \
  vibranium-audio-settings vibranium-canvas vibranium-document-viewer \
  vibranium-file-manager vibranium-media-player vibranium-mpd-player \
  vibranium-paint vibranium-text-editor vibranium-yt-music \
  vibranium-themes vibranium; do
  t_contains "the transaction contains $name" "${name}-0.2.0-1-any.pkg.tar.zst" "$(<"$T/log")"
done
t_not_contains "no repo refresh is performed" "-Sy" "$(<"$T/log")"
t_not_contains "no partial install is performed" "pacman -S " "$(<"$T/log")"
t_no_file "the update marker is cleared" "$T/state/update.available"

t_section "the legacy daemon/shell replacement auto-answers conflicts"
: > "$T/log"
base_env VIBRANIUM_STATE="$T/state" FAKE_LEGACY_PACKAGES=1 \
  "$UPDATE_PACKAGES" > "$T/update-legacy.out" 2>&1
t_eq "the legacy upgrade succeeds" "0" "$?"
t_contains "the legacy upgrade passes --ask=4" "--ask=4" "$(<"$T/log")"
t_eq "the legacy upgrade still uses one transaction" "1" \
  "$(grep -c 'pacman -U --noconfirm' "$T/log")"

t_section "a missing app package refuses the transaction"
mv "$T/pkgs/vibranium-text-editor-0.2.0-1-any.pkg.tar.zst" "$T/pkgs/vibranium-text-editor.hidden"
: > "$T/log"
set +e
base_env VIBRANIUM_STATE="$T/state" "$UPDATE_PACKAGES" > "$T/missing.out" 2>&1
rc=$?
set -e
t_eq "an incomplete package set fails" "1" "$rc"
t_contains "the refusal names the missing app" "vibranium-text-editor" "$(<"$T/missing.out")"
t_not_contains "no sudo prompt is requested" "sudo -v" "$(<"$T/log")"
mv "$T/pkgs/vibranium-text-editor.hidden" "$T/pkgs/vibranium-text-editor-0.2.0-1-any.pkg.tar.zst"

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

t_section "a foreign package conflict declaration refuses the update"
: > "$T/log"
set +e
base_env VIBRANIUM_STATE="$T/state" FAKE_FOREIGN_CONFLICT=vibranium-core COLUMNS=80 \
  "$UPDATE_PACKAGES" > "$T/foreign-conflict.out" 2>&1
rc=$?
set -e
t_eq "a foreign conflicting package refuses the update" "1" "$rc"
t_contains "the refusal names the conflicting foreign package" "foreign-tool" \
  "$(<"$T/foreign-conflict.out")"
t_contains "the refusal names the Vibranium package" "vibranium-core" \
  "$(<"$T/foreign-conflict.out")"
t_not_contains "a conflicting foreign package never requests sudo" "sudo -v" "$(<"$T/log")"
t_not_contains "a conflicting foreign package never runs pacman -U" "pacman -U --noconfirm" "$(<"$T/log")"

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

t_section "all_busy skips the clipboard service"
: > "$T/busy-names"
cat > "$T/busy-probe.sh" <<EOF
set -euo pipefail
source "$ROOT/src/commands/vb-lib-busy"
vb::file_manager_busy() { return 1; }
vb::text_editor_busy() { return 1; }
vb::file_picker_busy() { return 1; }
vb::media_player_busy() { return 1; }
_vb::app_control_busy() { printf '%s\n' "\$1" >> "$T/busy-names"; return 1; }
busctl() { printf 'Destination does not exist\n'; return 1; }
vb::all_busy || true
EOF
bash "$T/busy-probe.sh"
t_not_contains "all_busy never queries the clipboard service" \
  "org.vibranium.Clipboard" "$(<"$T/busy-names")"
t_contains "all_busy still checks running apps" \
  "org.vibranium.Paint" "$(<"$T/busy-names")"

t_section "vb-update delegates package mode and rejects --nuke"
base_env VIBRANIUM_STATE="$T/state" VB_TEST_VERSION_QT6_BASE=6.10.0 \
  "$UPDATE" --nuke > "$T/nuke.out" 2>&1 && nuke_rc=0 || nuke_rc=$?
t_eq "vb-update --nuke is refused in package mode" "1" "$nuke_rc"
: > "$T/log"
base_env VIBRANIUM_STATE="$T/state" "$UPDATE" release > "$T/update-delegate.out" 2>&1
t_eq "vb-update in package mode delegates to the package updater" "0" "$?"
t_eq "delegated update runs one transaction" "1" "$(grep -c 'pacman -U --noconfirm' "$T/log")"

t_section "package tools use full -Syu in package mode"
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
base_env VB_PACKAGE_MODE=1 "$PKG_INSTALL" --embedded --no-ask --no-logo \
  --no-dummy --no-systemd --skip-overview -- foo > "$T/inst-syu.out" 2>&1
t_eq "vb-pkg-install embedded package mode succeeds" "0" "$?"
t_contains "package mode install uses a full -Syu transaction" \
  "pacman --noconfirm --needed -Syu foo" "$(<"$T/log")"
t_not_contains "package mode install never runs standalone -Sy" "pacman -Sy" "$(<"$T/log")"
t_contains "package mode install tells the user the whole system is upgraded" \
  "full system upgrade" "$(<"$T/inst-syu.out")"
: > "$T/log"
base_env VIBRANIUM_STATE="$T/state" FAKE_NO_VIBRANIUM_CORE=1 "$PKG_INSTALL" \
  --embedded --no-ask --no-logo --no-dummy --no-systemd --skip-overview -- foo \
  > "$T/inst-checkout.out" 2>&1
t_eq "vb-pkg-install embedded checkout mode succeeds" "0" "$?"
t_contains "checkout mode install keeps a plain -S transaction" \
  "pacman --noconfirm --needed -S foo" "$(<"$T/log")"
t_not_contains "checkout mode install does not upgrade the whole system" \
  "-Syu" "$(<"$T/log")"
: > "$T/log"
base_pty VB_PACKAGE_MODE=1 "$PKG_UPDATE" --no-logo --no-dummy foo > "$T/pkgu-syu.out" 2>&1
t_eq "vb-pkg-update package mode succeeds with an explicit target" "0" "$?"
t_contains "package mode update uses a full -Syu transaction" \
  "pacman -Syu --needed --noconfirm foo" "$(<"$T/log")"
t_eq "package mode update never runs standalone -Sy" "0" \
  "$(grep -c '^pacman -Sy$' "$T/log" || true)"
t_not_contains "package mode update never runs a partial -S" "pacman -S " "$(<"$T/log")"
: > "$T/log"
base_pty FAKE_NO_VIBRANIUM_CORE=1 "$PKG_UPDATE" --no-logo --no-dummy foo \
  > "$T/pkgu-checkout.out" 2>&1
t_eq "vb-pkg-update checkout mode succeeds with an explicit official target" "0" "$?"
t_contains "checkout mode updates one official package with plain -S" \
  "pacman -S --needed --noconfirm foo" "$(<"$T/log")"
t_not_contains "checkout mode selected official update does not upgrade the system" \
  "-Syu" "$(<"$T/log")"
: > "$T/log"
base_pty FAKE_NO_VIBRANIUM_CORE=1 "$PKG_UPDATE" --aur --no-logo --no-dummy foo \
  > "$T/pkgu-checkout-aur.out" 2>&1
t_eq "vb-pkg-update checkout mode succeeds with an explicit AUR target" "0" "$?"
t_contains "checkout mode updates one AUR package with plain -S" \
  "yay -S --needed --noconfirm --sudoloop foo" "$(<"$T/log")"
t_not_contains "checkout mode selected AUR update does not upgrade the system" \
  "-Syu" "$(<"$T/log")"
: > "$T/log"
base_pty VB_PACKAGE_MODE=1 "$PKG_UPDATE" --aur --no-logo --no-dummy \
  > "$T/pkgu-aur.out" 2>&1
t_eq "vb-pkg-update package mode AUR update succeeds" "0" "$?"
t_eq "package mode AUR update never runs standalone -Sy" "0" \
  "$(grep -c '^pacman -Sy$' "$T/log" || true)"
t_contains "package mode AUR update uses a full yay -Syu transaction" \
  "yay -Syu --needed --noconfirm --sudoloop" "$(<"$T/log")"
t_not_contains "package mode AUR update never runs a partial yay -Sua" \
  "yay -Sua" "$(<"$T/log")"
set +e
out=$(base_env FAKE_NO_VIBRANIUM_CORE=1 VB_PKG_RELAUNCHED=1 "$PKG_INSTALL" --no-logo 2>&1)
rc=$?
set -e
t_eq "vb-pkg-install still requires an interactive terminal in checkout mode" "1" "$rc"
t_contains "checkout mode keeps the terminal requirement" "interactive terminal" "$out"
out=$(base_env VB_PACKAGE_MODE=1 "$VERSION" -q)
t_eq "vb-version reads the package version" "0.1.0" "$out"
out=$(base_env FAKE_INSTALLED_VERSION=0.9.0.r12.gabc1234-1 VB_PACKAGE_MODE=1 "$VERSION" -q)
t_eq "vb-version reads a commit-suffixed package version" "0.9.0.r12.gabc1234" "$out"

t_section "Update system keeps the vb-pkg-update flow with a full -Syu"
: > "$T/log"
base_pty VB_PACKAGE_MODE=1 "$ROOT/src/commands/vb-update-system" --no-logo --no-dummy \
  > "$T/sysupdate.out" 2>&1
t_eq "vb-update-system succeeds" "0" "$?"
t_contains "Update system performs a full -Syu" "pacman -Syu" "$(<"$T/log")"
t_not_contains "Update system never performs a partial -Sy" "pacman -Sy " "$(<"$T/log")"
t_not_contains "Update system never performs a Vibranium-only -U" "pacman -U" "$(<"$T/log")"
t_contains "Update system keeps the bar refresh hook" "vb-shell systemUpdates refresh" \
  "$(<"$T/log")"
t_contains "Update system keeps its completion message" "System update complete" \
  "$(<"$T/sysupdate.out")"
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
t_contains "the refusal names local build" "developer local build" "$out"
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
t_contains "the saved-channel refusal names developer state" "developer state" "$out"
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

# Old stashes are developer state, not a block; only a dirty tree blocks.
STASH_REPO="$T/stash-checkout"
git init -q -b master "$STASH_REPO"
git -C "$STASH_REPO" config user.email test@example.com
git -C "$STASH_REPO" config user.name Test
printf 'base\n' > "$STASH_REPO/file"
git -C "$STASH_REPO" add file
git -C "$STASH_REPO" commit -qm base
mkdir -p "$STASH_REPO/src/commands"
printf '#!/bin/bash\nexit 0\n' > "$STASH_REPO/src/commands/vb-native"
chmod +x "$STASH_REPO/src/commands/vb-native"
git -C "$STASH_REPO" add src/commands/vb-native
git -C "$STASH_REPO" commit -qm "stub native"
printf 'stashed\n' > "$STASH_REPO/file"
git -C "$STASH_REPO" stash push -q -m dev-work
set +e
out=$(base_env FAKE_NO_VIBRANIUM_CORE=1 VIBRANIUM_STATE="$T/state" VIBRANIUM="$STASH_REPO" \
  "$SWITCH" upstream 2>&1)
rc=$?
set -e
t_eq "an old stash does not block a checkout channel switch" "0" "$rc"
t_contains "checkout switch with an old stash still switches" "Switched to upstream" "$out"
printf 'dirty\n' >> "$STASH_REPO/file"
set +e
out=$(base_env FAKE_NO_VIBRANIUM_CORE=1 VIBRANIUM_STATE="$T/state" VIBRANIUM="$STASH_REPO" \
  "$SWITCH" release 2>&1)
rc=$?
set -e
t_eq "uncommitted edits block a checkout channel switch" "1" "$rc"
t_contains "the dirty-tree refusal tells the user to commit or stash" "unsaved changes" "$out"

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
mkdir -p "$CHECKOUT/tools/ci" "$CHECKOUT/src/commands"
cp "$ROOT/tools/ci/run" "$ROOT/tools/ci/dev_overlay.py" "$CHECKOUT/tools/ci/"
cp "$ROOT/src/commands/vb-lib-channel" "$CHECKOUT/src/commands/"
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
t_contains "overlay on tells the user a restart is needed" "restart required" \
  "$(<"$T/overlay-on.out")"
t_file_contains "drop-in resets ExecStart" "ExecStart=" \
  "$T/devconfig/systemd/user/vibranium.service.d/10-vibranium-dev-overlay.conf"
t_file_contains "start limits live under [Unit]" 'StartLimitBurst=3' \
  "$T/devconfig/systemd/user/vibranium.service.d/10-vibranium-dev-overlay.conf"
t_file_contains "crash-loop strikes are wired automatically" "overlay strike" \
  "$T/devconfig/systemd/user/vibranium.service.d/10-vibranium-dev-overlay.conf"
t_file "copied settings carry the live overlay pointer" \
  "$T/state/dev-overlay/settings/.vb-dev-overlay-state"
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
dropin="$T/devconfig/systemd/user/vibranium.service.d/10-vibranium-dev-overlay.conf"
stop_cmd="$(sed -n 's/^ExecStopPost=//p' "$dropin")"
dropin_env=()
while IFS= read -r line; do
  case "$line" in
    Environment=*) dropin_env+=("${line#Environment=}") ;;
  esac
done < "$dropin"
run_stop_post() {
  env -i PATH="$T/fakebin:$ROOT/src/commands:/usr/bin:/bin" \
    HOME="$T/ephome" VB_DEV_NO_SYSTEMCTL=1 "${dropin_env[@]}" \
    bash -c "$stop_cmd"
}
mkdir -p "$T/ephome"
t_contains "drop-in strike command restores the live state dir" \
  "VIBRANIUM_STATE=\"$T/state\"" "$stop_cmd"
run_stop_post > "$T/strike1.out" 2>&1
run_stop_post > "$T/strike2.out" 2>&1
t_contains "first strike counts durably" "1/3" "$(<"$T/strike1.out")"
t_contains "second strike counts durably" "2/3" "$(<"$T/strike2.out")"
run_stop_post > "$T/strike3.out" 2>&1
t_contains "third strike removes the crash-looping overlay" "removed crash-looping overlay" \
  "$(<"$T/strike3.out")"
t_no_file "third strike deletes the managed drop-in" \
  "$T/devconfig/systemd/user/vibranium.service.d/10-vibranium-dev-overlay.conf"
dev_env "$DEV" overlay status > "$T/overlay-status2.out" 2>&1
t_contains "status reports no active overlay" "active: none" "$(<"$T/overlay-status2.out")"
t_contains "strike count survives in durable state" '"daemon": 3' \
  "$(<"$T/overlay-status2.out")"
t_no_file "strikes are not written under the copied settings dir" \
  "$T/state/dev-overlay/settings/dev-overlay/strikes.json"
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

t_section "vb-dev isolation, live-data and display guards"
mkdir -p "$CHECKOUT/src/ui-kit/Vibranium/Common" "$CHECKOUT/src/ui-kit/Vibranium/Host"
dev_env "$DEV" run text-editor --checkout "$CHECKOUT" --print-env > "$T/dev-run2.out" 2>&1
t_eq "vb-dev run --print-env with a checkout succeeds" "0" "$?"
t_contains "run QML_IMPORT_PATH is the ui-kit root" "QML_IMPORT_PATH=$CHECKOUT/src/ui-kit" \
  "$(<"$T/dev-run2.out")"
t_not_contains "run QML_IMPORT_PATH is not one level too deep" "QML_IMPORT_PATH=$CHECKOUT/src/ui-kit/Vibranium/Common" \
  "$(<"$T/dev-run2.out")"
set +e
out=$(dev_env "$DEV" run text-editor --checkout "$CHECKOUT" --live-data --print-env 2>&1)
rc=$?
set -e
t_eq "run --live-data refuses unreleased migrations" "1" "$rc"
t_contains "run live-data refusal names the migration" "1999999999.sh" "$out"
set +e
out=$(dev_env "$DEV" session --checkout "$CHECKOUT" --live-data --print-env 2>&1)
rc=$?
set -e
t_eq "session --live-data refuses unreleased migrations" "1" "$rc"
t_contains "session live-data refusal names the migration" "1999999999.sh" "$out"
run_dir="$(sed -n 's/^XDG_RUNTIME_DIR=//p' "$T/dev-run2.out" | tail -1)"
t_eq "run private runtime dir is 0700" "700" "$(stat -c '%a' "$run_dir" 2>/dev/null)"
out=$(base_env XDG_RUNTIME_DIR=/run/user/1000 WAYLAND_DISPLAY=wayland-1 \
  VB_DEV_CHECKOUT="$CHECKOUT" "$DEV" run text-editor --print-env 2>&1)
t_contains "run resolves WAYLAND_DISPLAY to an absolute host socket" \
  "WAYLAND_DISPLAY=/run/user/1000/wayland-1" "$out"
# An overlaid shell inherits the copied state dir; updates must still see it.
: > "$T/log"
dev_env "$DEV" overlay on daemon --checkout "$CHECKOUT" >/dev/null 2>&1
set +e
out=$(base_env VIBRANIUM_STATE="$T/state/dev-overlay/settings" \
  "$UPDATE_PACKAGES" 2>&1)
rc=$?
set -e
t_eq "an overlay is still detected from the copied settings state" "1" "$rc"
t_contains "copied-state overlay detection names overlay off" "vb-dev overlay off" "$out"
dev_env "$DEV" overlay off >/dev/null 2>&1

t_section "vb-dev install uses release PKGBUILDs without saving a channel"
rm -f "$T/state/package-channel"
: > "$T/log"
base_env VIBRANIUM_STATE="$T/state" "$DEV" install --checkout "$T/src" \
  > "$T/dev-install.out" 2>&1
t_eq "vb-dev install succeeds" "0" "$?"
t_eq "local build performs one transaction" "1" "$(grep -c 'pacman -U --noconfirm' "$T/log")"
t_no_file "a developer local build never saves a package channel" \
  "$T/state/package-channel"

t_section "package source cache clones and updates use a blobless filter"
CLONE_SRC="$T/clone-src"
mkdir -p "$CLONE_SRC/packaging" "$CLONE_SRC/tools/package" "$T/cachebin"
cp "$ROOT/packaging/compatibility.toml" "$CLONE_SRC/packaging/compatibility.toml"
cp "$COMPAT" "$CLONE_SRC/tools/package/compat.py"
: > "$CLONE_SRC/tools/package/build.py"
git init -q -b master "$CLONE_SRC"
git -C "$CLONE_SRC" config user.email test@example.com
git -C "$CLONE_SRC" config user.name Test
git -C "$CLONE_SRC" add .
git -C "$CLONE_SRC" commit -qm source
git -C "$CLONE_SRC" tag v0.2.0
git -C "$CLONE_SRC" config uploadpack.allowFilter true
: > "$T/cachebin/vb-lib-core"
chmod +x "$T/cachebin/vb-lib-core"
rm -rf "$T/cache-clone" "$T/clone-state"
: > "$T/log"
cache_env VIBRANIUM_STATE="$T/clone-state" VB_PACKAGE_PREBUILT_DIR="$T/pkgs" \
  VB_PACKAGE_REPO_URL="file://$CLONE_SRC" "$UPDATE_PACKAGES" release \
  > "$T/clone.out" 2>&1
t_eq "the package update clones the source cache" "0" "$?"
SOURCE_CACHE="$T/cache-clone/vibranium/source"
t_eq "the source cache clone marks origin promisor" "true" \
  "$(git -C "$SOURCE_CACHE" config remote.origin.promisor)"
t_eq "the source cache clone is blobless" "blob:none" \
  "$(git -C "$SOURCE_CACHE" config remote.origin.partialclonefilter)"
git -C "$SOURCE_CACHE" config --unset remote.origin.promisor
git -C "$SOURCE_CACHE" config --unset remote.origin.partialclonefilter
cache_env VIBRANIUM_STATE="$T/clone-state" VB_PACKAGE_PREBUILT_DIR="$T/pkgs" \
  VB_PACKAGE_REPO_URL="file://$CLONE_SRC" "$UPDATE_PACKAGES" release \
  > "$T/clone2.out" 2>&1
t_eq "the package update reuses an existing source cache" "0" "$?"
t_eq "an existing cache is configured as promisor" "true" \
  "$(git -C "$SOURCE_CACHE" config remote.origin.promisor)"
t_eq "an existing cache is configured blobless" "blob:none" \
  "$(git -C "$SOURCE_CACHE" config remote.origin.partialclonefilter)"

t_section "failed fetches remove temporary git pack files"
FAIL_SRC="$T/fail-src"
git init -q "$FAIL_SRC"
git -C "$FAIL_SRC" remote add origin "$T/missing-remote"
mkdir -p "$FAIL_SRC/.git/objects/pack"
: > "$FAIL_SRC/.git/objects/pack/tmp_pack_stale"
: > "$FAIL_SRC/.git/objects/pack/tmp_idx_stale"
base_env VB_PACKAGE_MODE=1 VIBRANIUM_STATE="$T/state" \
  VB_PACKAGE_SOURCE="$FAIL_SRC" "$FETCH" > /dev/null 2>&1
t_eq "a failed update check exits cleanly" "0" "$?"
t_no_file "the failed check removes its temporary pack" \
  "$FAIL_SRC/.git/objects/pack/tmp_pack_stale"
t_no_file "the failed check removes its temporary index" \
  "$FAIL_SRC/.git/objects/pack/tmp_idx_stale"
git -C "$SOURCE_CACHE" remote set-url origin "$T/missing-remote"
: > "$SOURCE_CACHE/.git/objects/pack/tmp_pack_stale"
: > "$SOURCE_CACHE/.git/objects/pack/tmp_idx_stale"
set +e
cache_env VIBRANIUM_STATE="$T/clone-state" VB_PACKAGE_PREBUILT_DIR="$T/pkgs" \
  "$UPDATE_PACKAGES" release > "$T/fail-fetch.out" 2>&1
rc=$?
set -e
t_eq "a failed source fetch stops the package update" "1" "$rc"
t_contains "the failed fetch names the source update" "could not fetch Vibranium updates" \
  "$(<"$T/fail-fetch.out")"
t_no_file "the failed package fetch removes its temporary pack" \
  "$SOURCE_CACHE/.git/objects/pack/tmp_pack_stale"
t_no_file "the failed package fetch removes its temporary index" \
  "$SOURCE_CACHE/.git/objects/pack/tmp_idx_stale"

t_summary
