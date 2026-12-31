#!/bin/bash
_HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [[ -z ${VB_REPO_ROOT:-} ]]; then
  VB_REPO_ROOT="$(cd "$_HERE"/../../../.. && pwd)"
  export VB_REPO_ROOT
fi
# Suite: qml-cache-cleanup - the retired per-path QML cache migration removes
# only its target directories and is idempotent; the component fingerprint
# includes the qt6-declarative package version.

source "$VB_REPO_ROOT/tests/shell/lib/lib.sh"
source "$VB_REPO_ROOT/tests/shell/lib/harness.sh"

t_init "qml-cache-cleanup" "retired per-path QML cache cleanup and Qt declarative fingerprint"

require_tools bash grep make mkdir mktemp rm touch

MIG="$VIBRANIUM_DIR/migrations/1798900000.sh"
t_file "the cache-cleanup migration exists" "$MIG"
t_true "the cache-cleanup migration is executable" test -x "$MIG"

ROOT="$(mktemp -d "${TMPDIR:-/tmp}/vb-qml-cache-cleanup.XXXXXX")"
trap_add 'rm -rf "$ROOT"'

run_mig() {
  local home="$1" cache="${2:-}"
  if [[ -n "$cache" ]]; then
    env -i HOME="$home" XDG_CACHE_HOME="$cache" \
      PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin" \
      bash "$MIG" qml-cache-cleanup > "$ROOT/out.txt" 2>&1
  else
    env -i HOME="$home" \
      PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin" \
      bash "$MIG" qml-cache-cleanup > "$ROOT/out.txt" 2>&1
  fi
}

t_section "the migration removes old per-path QML caches only"
H1="$ROOT/home-default"
C1="$H1/.cache"
mkdir -p "$C1/vb-app-file-manager/qmlcache/units" \
  "$C1/vb-app-media-player/qmlcache" \
  "$C1/vb-core-file-picker-portal/qmlcache" \
  "$C1/vb-app-text-editor/other" \
  "$C1/vb-app-text-editor/qmlcache-extra" \
  "$C1/other-app/qmlcache" \
  "$C1/quickshell/qmlcache"
: > "$C1/vb-app-file-manager/qmlcache/units/old.qmlc"
: > "$C1/vb-app-media-player/qmlcache/old.qmlc"
: > "$C1/vb-core-file-picker-portal/qmlcache/old.qmlc"
printf 'keep\n' > "$C1/vb-app-file-manager/keep.txt"
printf 'keep\n' > "$C1/vb-core-file-picker-portal/keep.txt"
printf 'keep\n' > "$C1/vb-app-text-editor/other/keep.txt"
printf 'keep\n' > "$C1/vb-app-text-editor/qmlcache-extra/keep.txt"
: > "$C1/other-app/qmlcache/keep.qmlc"
: > "$C1/quickshell/qmlcache/keep.qmlc"
printf 'outside\n' > "$ROOT/outside.txt"

run_mig "$H1"
rc=$?
if [[ $rc -eq 0 ]] \
  && [[ ! -e "$C1/vb-app-file-manager/qmlcache" ]] \
  && [[ ! -e "$C1/vb-app-media-player/qmlcache" ]] \
  && [[ ! -e "$C1/vb-core-file-picker-portal/qmlcache" ]]; then
  t_ok "old QML cache directories are removed"
else
  t_no "old QML cache directories are removed" "rc=$rc $(cat "$ROOT/out.txt")"
fi
for keep in \
  "$C1/vb-app-file-manager/keep.txt" \
  "$C1/vb-core-file-picker-portal/keep.txt" \
  "$C1/vb-app-text-editor/other/keep.txt" \
  "$C1/vb-app-text-editor/qmlcache-extra/keep.txt" \
  "$C1/other-app/qmlcache/keep.qmlc" \
  "$C1/quickshell/qmlcache/keep.qmlc" \
  "$ROOT/outside.txt"; do
  t_file "the migration preserves $keep" "$keep"
done

run_mig "$H1"
rc=$?
if [[ $rc -eq 0 ]]; then
  t_ok "re-running the migration succeeds"
else
  t_no "re-running the migration succeeds" "rc=$rc $(cat "$ROOT/out.txt")"
fi
t_file "re-run keeps the untouched sibling files" "$C1/vb-app-file-manager/keep.txt"

t_section "the migration follows XDG_CACHE_HOME and skips symlinks"
H2="$ROOT/home-xdg"
X2="$ROOT/xdg-cache"
mkdir -p "$X2/vb-app-canvas/qmlcache" "$X2/vb-core-file-picker-portal/qmlcache" \
  "$H2/.cache/vb-app-keep/qmlcache" "$ROOT/outside"
: > "$X2/vb-app-canvas/qmlcache/old.qmlc"
: > "$X2/vb-core-file-picker-portal/qmlcache/old.qmlc"
: > "$H2/.cache/vb-app-keep/qmlcache/keep.qmlc"
printf 'outside\n' > "$ROOT/outside/keep.txt"
mkdir -p "$X2/vb-app-link"
ln -s "$ROOT/outside" "$X2/vb-app-link/qmlcache"

run_mig "$H2" "$X2"
rc=$?
if [[ $rc -eq 0 ]] \
  && [[ ! -e "$X2/vb-app-canvas/qmlcache" ]] \
  && [[ ! -e "$X2/vb-core-file-picker-portal/qmlcache" ]]; then
  t_ok "XDG_CACHE_HOME targets are removed"
else
  t_no "XDG_CACHE_HOME targets are removed" "rc=$rc $(cat "$ROOT/out.txt")"
fi
t_file "the default cache under HOME is untouched when XDG_CACHE_HOME is set" \
  "$H2/.cache/vb-app-keep/qmlcache/keep.qmlc"
t_file "a symlinked qmlcache never removes its target" "$ROOT/outside/keep.txt"

t_section "the component fingerprint includes the Qt declarative version"
REPO="$ROOT/repo"
STUB="$ROOT/pkg-config"
mkdir -p "$REPO/src/build" "$REPO/src/apps/fake"
cp "$VIBRANIUM_DIR/src/build/component.mk" "$REPO/src/build/component.mk"
cat > "$REPO/src/apps/fake/Makefile" <<'EOF'
COMPONENT_DIR := $(abspath $(dir $(lastword $(MAKEFILE_LIST))))
COMPONENT_ID := apps/fake
COMPONENT_EXECUTABLES := fake
COMPONENT_SOURCE_PATHS := .
PKG_DEPS := fake
include ../../build/component.mk
EOF
cat > "$STUB" <<'EOF'
#!/bin/sh
case "$1" in
  --exists) exit 0 ;;
  --modversion)
    if [ "$2" = "Qt6Qml" ]; then
      printf '%s\n' "${FAKE_QT_VERSION:-6.12.1}"
    else
      printf '1.0\n'
    fi
    ;;
  *) exit 0 ;;
esac
EOF
chmod +x "$STUB"
fp1="$(FAKE_QT_VERSION=6.12.1 make -s -C "$REPO/src/apps/fake" fingerprint PKG_CONFIG="$STUB")"
fp2="$(FAKE_QT_VERSION=6.12.2 make -s -C "$REPO/src/apps/fake" fingerprint PKG_CONFIG="$STUB")"
if [[ "$fp1" == *"qt6-declarative=6.12.1"* && "$fp2" == *"qt6-declarative=6.12.2"* ]]; then
  t_ok "the fingerprint records the Qt6Qml package version"
else
  t_no "the fingerprint records the Qt6Qml package version" "$fp1"
fi
if [[ "$fp1" != "$fp2" ]]; then
  t_ok "a Qt declarative package version change changes the fingerprint"
else
  t_no "a Qt declarative package version change changes the fingerprint" "$fp1"
fi

t_summary
