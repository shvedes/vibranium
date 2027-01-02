#!/bin/bash
# Suite: themes-pin - one tracked vibranium-themes commit pin shared by CI,
# package builds, vb-update-packages and the checkout installer/updater.
# All fetch/stage/installer checks run offline against a throwaway repo.

source "$(dirname "${BASH_SOURCE[0]}")/../../../../tests/shell/lib/lib.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../../../../tests/shell/lib/harness.sh"

t_init "themes-pin" "Single pinned themes commit across builds, updates and checkout"

require_tools bash bsdtar find git grep mkdir mktemp python3 rm cp tar

BASE="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)"
PIN_FILE="${BASE}/packaging/themes.commit"
PIN_HELPER="${BASE}/tools/package/themes_pin.py"
COMPAT="${BASE}/tools/package/compat.py"
T="$(mktemp -d "${TMPDIR:-/tmp}/vb-themes-pin.XXXXXX")"
trap_add 'rm -rf "$T"'

PIN="$(grep -Ev '^(#|$)' "$PIN_FILE" | head -1)"
THEMES_REMOTE="file://$T/themes-src"

# Throwaway two-theme repository with two commits: every offline fetch,
# staging, installer and package-update path uses this instead of the
# network or a maintainer checkout.
mkdir -p "$T/themes-src/alpha" "$T/themes-src/beta"
printf 'theme_format=1\n' > "$T/themes-src/THEME_FORMAT"
printf '#!/bin/bash\nexit 0\n' > "$T/themes-src/install.sh"
printf 'name = Alpha\n' > "$T/themes-src/alpha/theme.info"
printf 'one\n' > "$T/themes-src/alpha/colors.txt"
printf 'name = Beta\n' > "$T/themes-src/beta/theme.info"
printf 'two\n' > "$T/themes-src/beta/colors.txt"
git init -q "$T/themes-src"
git -C "$T/themes-src" config user.email themes@example.com
git -C "$T/themes-src" config user.name Themes
git -C "$T/themes-src" add -A
git -C "$T/themes-src" commit -qm one
C1="$(git -C "$T/themes-src" rev-parse HEAD)"
printf 'name = Alpha two\n' > "$T/themes-src/alpha/theme.info"
git -C "$T/themes-src" commit -qam two
C2="$(git -C "$T/themes-src" rev-parse HEAD)"

t_section "the pin file is the single authoritative source"
t_eq "packaging/themes.commit holds one 40-hex SHA" "1" \
  "$(grep -Ec '^[0-9a-f]{40}$' "$PIN_FILE")"
t_eq "themes_pin.py prints that SHA" "$PIN" \
  "$(python3 "$PIN_HELPER" --print)"

# Temp source-tree copy: tools/package/themes_pin.py and stage.py resolve ROOT
# from their own location, so this copy follows the throwaway pin.
mkdir -p "$T/tree/tools/package" "$T/tree/tools" \
  "$T/tree/packaging/vibranium-themes"
cp "$PIN_HELPER" "$BASE/tools/package/stage.py" "$T/tree/tools/package/"
cp "$BASE/tools/path_constants.py" "$T/tree/tools/"
cp "$BASE/tools/path-constants.conf" "$T/tree/tools/"
cp "$BASE/packaging/vibranium-themes/NOTICE" \
  "$T/tree/packaging/vibranium-themes/NOTICE"
printf '# throwaway pin\n%s\n' "$C2" > "$T/tree/packaging/themes.commit"

t_section "staging materializes the pin when no source exists"
set +e
VB_THEMES_REPO="$THEMES_REMOTE" python3 "$T/tree/tools/package/stage.py" \
  --prefix "$T/stage" --package vibranium-themes \
  --themes-dir "$T/no-such-themes" >/dev/null 2>&1
stage_rc=$?
set -e
t_eq "stage.py without source refuses explicitly" "1" "$stage_rc"
VB_THEMES_REPO="$THEMES_REMOTE" python3 "$T/tree/tools/package/stage.py" \
  --prefix "$T/stage2" --package vibranium-themes \
  --fetch-themes-pin > "$T/stage2.log" 2>&1
t_eq "--fetch-themes-pin stages the pinned themes" "0" "$?"
t_eq "both themes are staged" "2" \
  "$(find "$T/stage2/usr/share/vibranium/themes" -mindepth 1 -maxdepth 1 -type d | wc -l)"
t_eq "format version is staged" "theme_format=1" \
  "$(<"$T/stage2/usr/share/vibranium/themes/THEME_FORMAT")"
t_eq "themes package license notice is staged" "1" \
  "$([[ -f "$T/stage2/usr/share/licenses/vibranium-themes/NOTICE" ]] && echo 1 || echo 0)"
t_no_file "install.sh from the themes repo is excluded" \
  "$T/stage2/usr/share/vibranium/themes/install.sh"
t_eq ".git from the themes repo is excluded" "no" \
  "$([[ -e "$T/stage2/usr/share/vibranium/themes/.git" ]] && echo yes || echo no)"
git clone -q --no-checkout "$T/themes-src" "$T/themes-clone"
git -C "$T/themes-clone" checkout -q --detach "$C2"
python3 "$BASE/tools/package/stage.py" --prefix "$T/stage3" \
  --package vibranium-themes --themes-dir "$T/themes-clone" >/dev/null
t_eq "staging an explicit git clone excludes its .git" "no" \
  "$([[ -e "$T/stage3/usr/share/vibranium/themes/.git" ]] && echo yes || echo no)"

t_section "themes_pin.py materializes safely and replaces only when ready"
VB_THEMES_REPO="$THEMES_REMOTE" python3 "$T/tree/tools/package/themes_pin.py" \
  --dest "$T/work/themes" >/dev/null
t_eq "themes_pin.py materializes the exact commit" "$C2" \
  "$(<"$T/work/themes/.vibranium-themes-commit")"
t_eq "checkout root has THEME_FORMAT" "theme_format=1" \
  "$(<"$T/work/themes/THEME_FORMAT")"
t_no_file "materialized checkout has no git history" "$T/work/themes/.git"
printf 'name = Alpha one\n' > "$T/work/themes/alpha/theme.info"
printf '# old\n%s\n' "$C1" > "$T/tree/packaging/themes.commit"
VB_THEMES_REPO="$THEMES_REMOTE" python3 "$T/tree/tools/package/themes_pin.py" \
  --dest "$T/work/themes" >/dev/null
t_eq "an existing managed checkout is replaced when the pin moves" "$C1" \
  "$(<"$T/work/themes/.vibranium-themes-commit")"
printf '# new\n%s\n' "$C2" > "$T/tree/packaging/themes.commit"
set +e
VB_THEMES_REPO="file://$T/missing-repo" python3 \
  "$T/tree/tools/package/themes_pin.py" --dest "$T/work/themes" >/dev/null 2>&1
bad_rc=$?
set -e
t_eq "an unreachable repo fails materialization" "1" "$bad_rc"
t_eq "a failed fetch keeps the old checkout" "$C1" \
  "$(<"$T/work/themes/.vibranium-themes-commit")"
t_eq "a failed fetch keeps the old theme files" "name = Alpha" \
  "$(<"$T/work/themes/alpha/theme.info")"
VB_THEMES_REPO="$THEMES_REMOTE" python3 "$T/tree/tools/package/themes_pin.py" \
  --dest "$T/work/themes" >/dev/null
t_eq "a later successful fetch replaces the old checkout" "$C2" \
  "$(<"$T/work/themes/.vibranium-themes-commit")"
t_eq "the new checkout carries the new content" "name = Alpha two" \
  "$(<"$T/work/themes/alpha/theme.info")"
git clone -q "$T/themes-src" "$T/work/clone"
printf 'local edit\n' > "$T/work/clone/keep.txt"
VB_THEMES_REPO="$THEMES_REMOTE" python3 "$T/tree/tools/package/themes_pin.py" \
  --dest "$T/work/clone" >"$T/work/clone.out" 2>"$T/work/clone.err"
clone_rc=$?
VB_THEMES_REPO="$THEMES_REMOTE" python3 "$T/tree/tools/package/themes_pin.py" \
  --dest "$T/work/clone" --force >/dev/null 2>"$T/work/clone-force.err"
force_clone_rc=$?
t_eq "themes_pin.py uses a git clone as-is" "0" "$clone_rc"
t_eq "even --force uses the git clone as-is" "0" "$force_clone_rc"
t_contains "using a clone prints a warning" "not enforced" "$(<"$T/work/clone.err")"
t_contains "using a clone with --force prints a warning" "not enforced" "$(<"$T/work/clone-force.err")"
t_true "the git clone keeps its .git directory" test -d "$T/work/clone/.git"
t_eq "the git clone keeps uncommitted edits" "local edit" \
  "$(<"$T/work/clone/keep.txt")"

t_section "checkout installer/updater helper installs into the official root"
mkdir -p "$T/checkout/packaging" "$T/checkout/src/commands"
printf '%s\n' "$C2" > "$T/checkout/packaging/themes.commit"
cp "$BASE/src/commands/vb-lib-themes" "$T/checkout/src/commands/vb-lib-themes"
fetch_checkout() {
  local root=$1 cache=$2 repo=${3:-$THEMES_REMOTE}
  VIBRANIUM="$root" XDG_CACHE_HOME="$cache" VIBRANIUM_CACHE="$cache/vibranium" \
    TMPDIR="$T" VB_THEMES_REPO="$repo" \
    bash -c 'source "$1/src/commands/vb-lib-themes"; vb::themes_fetch "$1"' \
    _ "$root"
}
fetch_checkout "$T/checkout" "$T/cache"
t_eq "vb::themes_fetch installs at \$VIBRANIUM/themes" "0" "$?"
t_eq "vb::themes_fetch records the pinned commit" "$C2" \
  "$(<"$T/checkout/themes/.vibranium-themes-commit")"
t_eq "official root has both themes" "2" \
  "$(find "$T/checkout/themes" -mindepth 1 -maxdepth 1 -type d | wc -l)"
t_eq "user themes dir is untouched" "no" \
  "$([[ -e "$T/home/.config/vibranium/themes" ]] && echo yes || echo no)"
t_eq "the fetch cache keeps only the pinned commit" "1" \
  "$(git -C "$T/cache/vibranium/themes-src" rev-list --count "$C2")"
printf 'sentinel\n' > "$T/checkout/themes/keep.txt"
fetch_checkout "$T/checkout" "$T/cache"
t_eq "vb::themes_fetch is idempotent for the same pin" "0" "$?"
t_eq "an idempotent fetch leaves the checkout in place" "sentinel" \
  "$(<"$T/checkout/themes/keep.txt")"
printf '%s\n' "$C1" > "$T/checkout/packaging/themes.commit"
fetch_checkout "$T/checkout" "$T/cache"
t_eq "vb::themes_fetch moves to a new pin" "$C1" \
  "$(<"$T/checkout/themes/.vibranium-themes-commit")"
t_eq "the moved checkout has the older content" "name = Alpha" \
  "$(<"$T/checkout/themes/alpha/theme.info")"
printf '%s\n' "$C2" > "$T/checkout/packaging/themes.commit"
set +e
fetch_checkout "$T/checkout" "$T/cache" "file://$T/missing-repo" 2>/dev/null
bad_fetch_rc=$?
set -e
t_eq "vb::themes_fetch fails with an unreachable repo" "1" "$bad_fetch_rc"
t_eq "a failed vb::themes_fetch keeps the old checkout" "$C1" \
  "$(<"$T/checkout/themes/.vibranium-themes-commit")"
mkdir -p "$T/checkout-git/src/commands" "$T/checkout-git/packaging"
printf '%s\n' "$C2" > "$T/checkout-git/packaging/themes.commit"
cp "$BASE/src/commands/vb-lib-themes" "$T/checkout-git/src/commands/vb-lib-themes"
git clone -q "$T/themes-src" "$T/checkout-git/themes"
printf 'local edit\n' > "$T/checkout-git/themes/keep.txt"
fetch_checkout "$T/checkout-git" "$T/cache" >"$T/checkout-git/fetch.out" 2>&1
git_fetch_rc=$?
t_eq "vb::themes_fetch uses a git clone as-is" "0" "$git_fetch_rc"
t_contains "vb::themes_fetch warns when using a clone" "not enforced" "$(<"$T/checkout-git/fetch.out")"
t_true "the checkout git clone keeps its .git directory" test -d "$T/checkout-git/themes/.git"
t_eq "the checkout git clone keeps uncommitted edits" "local edit" \
  "$(<"$T/checkout-git/themes/keep.txt")"

t_section "package-update path resolves the pin from the selected source tree"
mkdir -p "$T/pkgsrc/packaging" "$T/pkgsrc/tools/package" "$T/pkgsrc/src/commands" \
  "$T/fakebin" "$T/pkgs" "$T/home" "$T/pc" "$T/run" "$T/state" "$T/PKGBINFO"
printf '%s\n' "$C2" > "$T/pkgsrc/packaging/themes.commit"
cp "$BASE/packaging/compatibility.toml" "$T/pkgsrc/packaging/compatibility.toml"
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
for name in vibranium-core \
  vibranium-audio-settings vibranium-canvas vibranium-document-viewer \
  vibranium-file-manager vibranium-media-player vibranium-mpd-player \
  vibranium-paint vibranium-text-editor vibranium-yt-music \
  vibranium-themes vibranium; do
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
  } > "$T/PKGBINFO/.PKGINFO"
  bsdtar -c --zstd -f "$T/pkgs/${name}-0.2.0-1-any.pkg.tar.zst" -C "$T/PKGBINFO" .PKGINFO
done
chmod +x "$T/fakebin/sudo" "$T/fakebin/pacman" "$T/fakebin/vb-cmd-reload"
bsdtar_dir="$(dirname "$(command -v bsdtar)")"
run_package_update() {
  env -i PATH="$T/fakebin:${BASE}/src/commands:$bsdtar_dir:/usr/bin:/bin" HOME="$T/home" \
    XDG_CACHE_HOME="$T/pc" XDG_STATE_HOME="$T/home/.local/state" \
    XDG_RUNTIME_DIR="$T/run" FAKE_LOG="$T/pkg-update.log" FAKE_PKGS="$T/pkgs" \
    VB_PACKAGE_SOURCE="$T/pkgsrc" VB_PACKAGE_PREBUILT_DIR="$T/pkgs" \
    VB_THEMES_REPO="$THEMES_REMOTE" \
    VB_TEST_VERSION_QT6_BASE=6.13.0 VB_TEST_VERSION_QUICKSHELL=0.4.0 \
    VB_TEST_VERSION_HYPRLAND=0.60.0 \
    "$BASE/src/commands/vb-update-packages" > "$T/pkg-update.out" 2>&1
}
run_package_update
t_eq "vb-update-packages completes with the pinned themes" "0" "$?"
t_eq "the pinned themes are materialized in the update cache" "$C2" \
  "$(<"$T/pc/vibranium/themes/.vibranium-themes-commit")"
t_eq "the update cache has both themes" "2" \
  "$(find "$T/pc/vibranium/themes" -mindepth 1 -maxdepth 1 -type d | wc -l)"
t_contains "the transaction installs vibranium-themes" "vibranium-themes-0.2.0-1" \
  "$(<"$T/pkg-update.log")"
printf 'sentinel\n' > "$T/pc/vibranium/themes/keep.txt"
run_package_update
t_eq "a second package update succeeds with the same pin" "0" "$?"
t_eq "an unchanged pin is not force-recloned" "sentinel" \
  "$(<"$T/pc/vibranium/themes/keep.txt")"

t_summary
