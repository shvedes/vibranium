#!/bin/bash
# Suite: themes-pin - one tracked vibranium-themes commit pin shared by CI,
# package builds, vb-update-packages and the checkout installer/updater.

source "$(dirname "${BASH_SOURCE[0]}")/../../../../tests/shell/lib/lib.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../../../../tests/shell/lib/harness.sh"

t_init "themes-pin" "Single pinned themes commit across builds, updates and checkout"

require_tools bash git grep mkdir mktemp python3 rm cp tar bsdtar

BASE="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)"
PIN_FILE="${BASE}/packaging/themes.commit"
PIN_HELPER="${BASE}/tools/package/themes_pin.py"
STAGE="${BASE}/tools/package/stage.py"
UPDATE_PACKAGES="${BASE}/src/commands/vb-update-packages"
LIB_THEMES="${BASE}/src/commands/vb-lib-themes"
COMPAT="${BASE}/tools/package/compat.py"
T="$(mktemp -d "${TMPDIR:-/tmp}/vb-themes-pin.XXXXXX")"
trap_add 'rm -rf "$T"'

PIN="$(grep -Ev '^(#|$)' "$PIN_FILE" | head -1)"
export VB_THEMES_REPO="file://$T/themes-remote"

# Local themes remote at the tracked pin. Uses the maintainer checkout when
# present (offline); otherwise the git materialization assertions are skipped
# while the single-pin wiring assertions still run.
mkdir -p "$T/themes-remote" "$T/work"
if [[ -d /tmp/opencode/vibranium-themes/.git ]] &&
   git -C /tmp/opencode/vibranium-themes rev-parse --verify "$PIN" >/dev/null 2>&1; then
  git clone -q --bare /tmp/opencode/vibranium-themes "$T/themes-remote"
else
  : > "$T/offline-only"
fi

t_section "the pin file is the single authoritative source"
t_eq "packaging/themes.commit holds one 40-hex SHA" "1" \
  "$(grep -Ec '^[0-9a-f]{40}$' "$PIN_FILE")"
t_eq "themes_pin.py prints that SHA" "$PIN" \
  "$(python3 "$PIN_HELPER" --print)"

t_section "staging materializes the pin when no source exists"
if [[ ! -f $T/offline-only ]]; then
  set +e
  python3 "$STAGE" --prefix "$T/stage" --package vibranium-themes \
    --themes-dir "$T/no-such-themes" >/dev/null 2>&1
  stage_rc=$?
  set -e
  t_eq "stage.py without source refuses explicitly" "1" "$stage_rc"
  python3 "$STAGE" --prefix "$T/stage2" --package vibranium-themes \
    --fetch-themes-pin > "$T/stage2.log" 2>&1
  t_eq "--fetch-themes-pin stages the pinned themes" "0" "$?"
  t_eq "all 50 themes are staged" "50" \
    "$(find "$T/stage2/usr/share/vibranium/themes" -mindepth 1 -maxdepth 1 -type d | wc -l)"
  t_eq "format version is staged" "theme_format=1" \
    "$(<"$T/stage2/usr/share/vibranium/themes/THEME_FORMAT")"
  t_no_file "install.sh from the themes repo is excluded" \
    "$T/stage2/usr/share/vibranium/themes/install.sh"
  t_eq ".git from the themes repo is excluded" "no" \
    "$([[ -e "$T/stage2/usr/share/vibranium/themes/.git" ]] && echo yes || echo no)"

  python3 "$PIN_HELPER" --dest "$T/work/themes" >/dev/null
  t_eq "themes_pin.py materializes the exact commit" "$PIN" \
    "$(<"$T/work/themes/.vibranium-themes-commit")"
  t_eq "checkout root has THEME_FORMAT" "theme_format=1" \
    "$(<"$T/work/themes/THEME_FORMAT")"
fi

t_section "checkout installer/updater helper installs into the official root"
if [[ ! -f $T/offline-only ]]; then
  mkdir -p "$T/checkout/packaging" "$T/checkout/src/commands"
  cp "$PIN_FILE" "$T/checkout/packaging/themes.commit"
  cp "$LIB_THEMES" "$T/checkout/src/commands/vb-lib-themes"
  VIBRANIUM="$T/checkout" XDG_CACHE_HOME="$T/cache" TMPDIR="$T" \
    bash -c 'source "$1/src/commands/vb-lib-themes"; vb::themes_fetch "$1"' \
    _ "$T/checkout"
  t_eq "vb::themes_fetch installs at \$VIBRANIUM/themes" "0" "$?"
  t_eq "vb::themes_fetch records the pinned commit" "$PIN" \
    "$(<"$T/checkout/themes/.vibranium-themes-commit")"
  t_eq "official root has 50 themes" "50" \
    "$(find "$T/checkout/themes" -mindepth 1 -maxdepth 1 -type d | wc -l)"
  t_eq "user themes dir is untouched" "no" \
    "$([[ -e "$T/home/.config/vibranium/themes" ]] && echo yes || echo no)"
  VIBRANIUM="$T/checkout" XDG_CACHE_HOME="$T/cache" TMPDIR="$T" \
    bash -c 'source "$1/src/commands/vb-lib-themes"; vb::themes_fetch "$1"' \
    _ "$T/checkout"
  t_eq "vb::themes_fetch is idempotent for the same pin" "0" "$?"
fi

t_section "package-update path resolves the pin from the selected source tree"
mkdir -p "$T/pkgsrc/packaging" "$T/pkgsrc/tools/package" "$T/pkgsrc/src/commands" \
  "$T/fakebin" "$T/pkgs" "$T/home" "$T/cache" "$T/run" "$T/state" "$T/PKGBINFO"
cp "$PIN_FILE" "$T/pkgsrc/packaging/themes.commit"
cp "${BASE}/packaging/compatibility.toml" "$T/pkgsrc/packaging/compatibility.toml"
cp "$COMPAT" "$T/pkgsrc/tools/package/compat.py"
cp "$PIN_HELPER" "$T/pkgsrc/tools/package/themes_pin.py"
: > "$T/pkgsrc/tools/package/build.py"
: > "$T/pkgsrc/src/commands/vb-lib-core"
cat > "$T/fakebin/sudo" <<'EOF'
#!/bin/bash
printf 'sudo %s\n' "$*" >> "$FAKE_LOG"
[[ "$1" == "-v" ]] && exit 0
if [[ "$1" == "-n" ]]; then shift; fi
exec "$@"
EOF
cat > "$T/fakebin/pacman" <<'EOF'
#!/bin/bash
printf 'pacman %s\n' "$*" >> "$FAKE_LOG"
case "$1" in
  -Up)
    for p in "$FAKE_PKGS"/*.pkg.tar.zst; do
      bsdtar -xOf "$p" .PKGINFO | sed -n 's/^pkgname = //p'
    done
    ;;
  -Q|-Qq) [[ "${2:-}" == "vibranium-core" ]] ;;
  -Syu) ;;
esac
EOF
cat > "$T/fakebin/vb-cmd-reload" <<'EOF'
#!/bin/bash
printf 'vb-cmd-reload %s\n' "$*" >> "$FAKE_LOG"
EOF
for name in vibranium-core vibranium-daemon vibranium-shell vibranium-apps vibranium-themes vibranium; do
  printf 'pkgname = %s\npkgver = 0.2.0-1\n' "$name" > "$T/PKGBINFO/.PKGINFO"
  bsdtar -c --zstd -f "$T/pkgs/${name}-0.2.0-1-any.pkg.tar.zst" -C "$T/PKGBINFO" .PKGINFO
done
chmod +x "$T/fakebin/sudo" "$T/fakebin/pacman" "$T/fakebin/vb-cmd-reload"
bsdtar_dir="$(dirname "$(command -v bsdtar)")"
if [[ ! -f $T/offline-only ]]; then
  set +e
  env -i PATH="$T/fakebin:${BASE}/src/commands:$bsdtar_dir:/usr/bin:/bin" HOME="$T/home" \
    XDG_CACHE_HOME="$T/cache" XDG_STATE_HOME="$T/home/.local/state" \
    XDG_RUNTIME_DIR="$T/run" FAKE_LOG="$T/pkg-update.log" FAKE_PKGS="$T/pkgs" \
    VB_PACKAGE_SOURCE="$T/pkgsrc" VB_PACKAGE_PREBUILT_DIR="$T/pkgs" \
    VB_THEMES_REPO="file://$T/themes-remote" \
    VB_TEST_VERSION_QT6_BASE=6.13.0 VB_TEST_VERSION_QUICKSHELL=0.4.0 \
    VB_TEST_VERSION_HYPRLAND=0.60.0 \
    "$UPDATE_PACKAGES" > "$T/pkg-update.out" 2>&1
  pkg_update_rc=$?
  set -e
  t_eq "vb-update-packages completes with the pinned themes" "0" "$pkg_update_rc"
  t_eq "the pinned themes are materialized in the update cache" "$PIN" \
    "$(<"$T/cache/vibranium/themes/.vibranium-themes-commit")"
  t_contains "the transaction installs vibranium-themes" "vibranium-themes-0.2.0-1" \
    "$(<"$T/pkg-update.log")"
fi

t_summary
