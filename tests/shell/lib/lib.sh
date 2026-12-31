#!/bin/bash
# Shared paths and the platform gate for the shell test suite.
#
# Sourced by every suite. Defines where the shell tree is, where the suite
# root is, and the two functions used to decide whether a suite can run at
# all on the current machine.

# --- exit cleanup -----------------------------------------------------------
#
# A suite owns several temp directories (fixtures, a probe mirror, a private
# results file), and bash keeps exactly one EXIT trap: a second `trap... EXIT`
# silently replaces the first, which is how a standalone suite leaked its
# results file and its probe mirror. trap_add appends instead, so every owner
# registers its cleanup and all of them run.
_VB_EXIT_TRAP=""

trap_add() {
  if [[ -n ${_VB_EXIT_TRAP:-} ]]; then
    _VB_EXIT_TRAP="$_VB_EXIT_TRAP"$'\n'"$1"
  else
    _VB_EXIT_TRAP="$1"
  fi
  trap 'eval "$_VB_EXIT_TRAP"' EXIT
}

# Root of the Vibranium checkout. The runner injects VB_REPO_ROOT/VB_TEST_LIB
# so tests remain independent of their directory depth after migration; the
# relative derivation is only the standalone/unmigrated fallback.
if [[ -n ${VB_TEST_LIB:-} ]]; then
  SHELL_TEST_LIB_DIR="$VB_TEST_LIB"
elif [[ -n ${VB_REPO_ROOT:-} ]]; then
  SHELL_TEST_LIB_DIR="$VB_REPO_ROOT/tests/shell/lib"
else
  SHELL_TEST_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
fi
if [[ -n ${VB_REPO_ROOT:-} ]]; then
  VIBRANIUM_DIR="$VB_REPO_ROOT"
  TESTS_DIR="$VIBRANIUM_DIR/tests"
  TESTS_SHELL_DIR="$TESTS_DIR/shell"
else
  TESTS_SHELL_DIR="$(dirname "$SHELL_TEST_LIB_DIR")"
  TESTS_DIR="$(dirname "$TESTS_SHELL_DIR")"
  VIBRANIUM_DIR="$(dirname "$TESTS_DIR")"
fi
SHELL_DIR="$VIBRANIUM_DIR/shell"

# Standalone/direct suite runs must never see the caller's live desktop
# session or user config. The runner sets VB_TEST_RUN_ID and supplies its own
# private HOME/XDG/D-Bus; when a suite is invoked directly, create the same
# private wall here so no test (including new seam/diagnostic probes) can
# read or mutate ~/.config/vibranium or the live Quickshell/daemon.
if [[ -z ${VB_TEST_RUN_ID:-} && -z ${VB_TEST_ISOLATED:-} ]]; then
  export VB_TEST_ISOLATED=1
  _VB_AUTO_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/vb-standalone.XXXXXX")"
  mkdir -p "$_VB_AUTO_ROOT"/{home,config,cache,state,data,run,run/vibranium,tmp}
  export HOME="$_VB_AUTO_ROOT/home"
  export XDG_CONFIG_HOME="$_VB_AUTO_ROOT/config"
  export XDG_CACHE_HOME="$_VB_AUTO_ROOT/cache"
  export XDG_STATE_HOME="$_VB_AUTO_ROOT/state"
  export XDG_DATA_HOME="$_VB_AUTO_ROOT/data"
  export XDG_RUNTIME_DIR="$_VB_AUTO_ROOT/run"
  export TMPDIR="$_VB_AUTO_ROOT/tmp"
  export VIBRANIUM="$VIBRANIUM_DIR"
  export VIBRANIUM_STATE="$_VB_AUTO_ROOT/state/vibranium"
  export VIBRANIUM_CACHE="$_VB_AUTO_ROOT/cache/vibranium"
  export VIBRANIUM_RUNTIME="$_VB_AUTO_ROOT/run/vibranium"
  export QT_QPA_PLATFORM=offscreen
  export PATH="$VIBRANIUM_DIR/src/commands:$PATH"
  unset DBUS_SESSION_BUS_ADDRESS DBUS_SYSTEM_BUS_ADDRESS WAYLAND_DISPLAY DISPLAY HYPRLAND_INSTANCE_SIGNATURE
  trap_add 'rm -rf "$_VB_AUTO_ROOT"'
fi

# The pinned platform. Qt 6.12.1 is the host toolchain the suites' exact
# baselines were measured against (see suites/static/qmllint-test.sh): patch
# releases are not interchangeable here, since 6.12.1 emits different qmllint
# diagnostics from 6.12.0. A different pair is a platform gate failure, not a
# silent "probably fine": the suites below assert on behavior that was written
# against this exact Quickshell and Qt.
REQUIRED_QUICKSHELL_VERSION="0.3.2"
REQUIRED_QT_VERSION="6.12.1"

QMLLINT_BIN="${QMLLINT_BIN:-/usr/lib/qt6/bin/qmllint}"

# quickshell_version prints the version string of the qs on PATH, or nothing.
quickshell_version() {
  qs --version 2>/dev/null | awk 'NR==1 { print $2 }'
}

# qt_version prints the Qt version qmllint reports, or nothing.
qt_version() {
  "$QMLLINT_BIN" --version 2>/dev/null | awk '{ print $2 }'
}

# platform_mismatch prints a human reason when the host is not the pinned
# platform, and returns 0. Returns 1 with no output when the gate passes.
platform_mismatch() {
  local qs_ver qt_ver
  qs_ver="$(quickshell_version)"
  qt_ver="$(qt_version)"

  if [[ -z $qs_ver ]]; then
    printf 'qs is not on PATH\n'
    return 0
  fi
  if [[ $qs_ver != "$REQUIRED_QUICKSHELL_VERSION" ]]; then
    printf 'quickshell %s, suite pins %s\n' "$qs_ver" "$REQUIRED_QUICKSHELL_VERSION"
    return 0
  fi
  if [[ -z $qt_ver ]]; then
    printf 'qmllint not found at %s\n' "$QMLLINT_BIN"
    return 0
  fi
  if [[ $qt_ver != "$REQUIRED_QT_VERSION" ]]; then
    printf 'qt %s, suite pins %s\n' "$qt_ver" "$REQUIRED_QT_VERSION"
    return 0
  fi
  return 1
}

# require_platform prints the pinned versions on stdout. Suites that need a
# live Quickshell call this first and exit 77 (see harness.sh BLOCKED) when
# the gate fails, so an unrunnable suite is never reported as a pass.
require_platform() {
  local reason
  if reason="$(platform_mismatch)"; then
    printf 'BLOCKED: %s (suite pins quickshell %s / qt %s)\n' \
      "$reason" "$REQUIRED_QUICKSHELL_VERSION" "$REQUIRED_QT_VERSION"
    exit 77
  fi
}

# require_tools fails loudly when a suite needs a binary that is absent, but
# does not treat it as a behavioral failure.
require_tools() {
  local tool
  for tool in "$@"; do
    if ! command -v "$tool" >/dev/null 2>&1; then
      printf 'BLOCKED: %s is not on PATH\n' "$tool"
      exit 77
    fi
  done
}

# Every.qml under the shell tree, sorted, so two suites agree on file order.
shell_qml_files() {
  find "$SHELL_DIR" -name '*.qml' -type f | sort
}

# Every.js under the shell tree, sorted.
shell_js_files() {
  find "$SHELL_DIR" -name '*.js' -type f | sort
}

# Every qmldir under the shell tree, sorted.
shell_qmldir_files() {
  find "$SHELL_DIR" -name 'qmldir' -type f | sort
}

# --- the shared lint baseline ----------------------------------------------
#
# qmllint over the whole tree is the most expensive single thing this suite
# does, and more than one suite reads the identical diagnostic stream: the lint
# baseline, its determinism run, and the import resolver's cross-check. These
# two helpers let thems share one run instead of paying for it each.

# _qmllint_run <out-file> - one whole-tree lint, both streams into <out-file>,
# with the throwaway `qs` import root shell/README.md publishes. Returns
# qmllint's own exit status.
_qmllint_run() {
  local out="$1" cfg rc
  local -a files
  mapfile -t files < <(shell_qml_files | LC_ALL=C sort)
  cfg="$(mktemp -d "${TMPDIR:-/tmp}/vb-qmllint-i.XXXXXX")" || return 1
  ln -s "$SHELL_DIR" "$cfg/qs"
  "$QMLLINT_BIN" -I "$cfg" -I "$VIBRANIUM_DIR/src/ui-kit" "${files[@]}" >"$out" 2>&1
  rc=$?
  rm -rf "$cfg"
  return $rc
}

# qmllint_baseline <out-file> - the tree's diagnostic stream, from a cache
# shared by every suite that wants it.
#
# The entry is keyed on the tool's version plus every linted path's mtime and
# size, so it is never served for a tree or a binary that has changed. Only a
# run that exited 0 is cached: a red baseline has to stay visible rather than
# being replayed as green by a later suite. Publishing goes through a private
# file and rename, so a concurrent reader sees one whole stream, never a
# half-written one.
qmllint_baseline() {
  local out="$1" root entry tmp key rc=0
  local -a files
  mapfile -t files < <(shell_qml_files | LC_ALL=C sort)

  root="${SHELL_TEST_CACHE_DIR:-${TMPDIR:-/tmp}/vb-shell-lint-cache}"
  if ! mkdir -p "$root" 2>/dev/null; then
    _qmllint_run "$out"
    return
  fi

  key="$( {
    "$QMLLINT_BIN" --version 2>/dev/null || true
    printf '%s\n' "${files[@]}"
    find "$SHELL_DIR" -name '*.qml' -type f -printf '%T@ %s %p\n' | LC_ALL=C sort
  } | cksum | awk '{ print $1 "-" $2 }')"
  entry="$root/lint-$key.txt"

  if [[ -s $entry ]]; then
    cp "$entry" "$out"
    return 0
  fi

  # The key changes whenever any linted file changes, so entries accumulate on
  # every edit of the tree. Retain the newest few and drop the rest: they can
  # never be served again, and an unbounded cache in /tmp is a leak with extra
  # steps.
  if (( $(find "$root" -maxdepth 1 -name 'lint-*.txt' -type f 2>/dev/null | wc -l) >= 8 )); then
    find "$root" -maxdepth 1 -name 'lint-*.txt' -type f -printf '%T@ %p\n' 2>/dev/null |
      LC_ALL=C sort -n | head -n -4 | cut -d' ' -f2- | while IFS= read -r stale; do
        rm -f "$stale"
      done
  fi

  tmp="$(mktemp "$root/.entry.XXXXXX")" || {
    _qmllint_run "$out"
    return
  }
  _qmllint_run "$tmp" || rc=$?
  if ((rc == 0)) && mv -f "$tmp" "$entry" 2>/dev/null; then
    cp "$entry" "$out"
  else
    cp "$tmp" "$out"
    rm -f "$tmp"
  fi
  return $rc
}

# rel_to_shell turns an absolute path into a shell-relative one for readable
# diagnostics. Paths outside the tree are printed absolute.
rel_to_shell() {
  local p="$1"
  if [[ $p == "$SHELL_DIR"/* ]]; then
    printf '%s' "${p#"$SHELL_DIR"/}"
  else
    printf '%s' "$p"
  fi
}
