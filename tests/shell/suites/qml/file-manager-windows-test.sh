#!/bin/bash
# Suite: multiple independent File Manager windows on the one shared
# backend, mounted-drive Open-in menus, read-only capability wiring and
# Ctrl+N, driven through the real QML graph under offscreen Quickshell.

source "$(dirname "${BASH_SOURCE[0]}")/../../lib/lib.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/harness.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/qmlprobe.sh"

t_init "file-manager-windows" "File Manager multi-window, mounted menus and capabilities"

require_qs
# Runner resolves this backend only via the declared file-manager
# artifact (fail-closed below if unset); VB_TEST_RUN_ID is set only by
# the runner. Direct runs keep the legacy dev-build fallback.
if [[ -z ${VB_TEST_RUN_ID:-} ]]; then
  export VIBRANIUM_FILE_MANAGER_BACKEND="${VIBRANIUM_FILE_MANAGER_BACKEND:-$VIBRANIUM_DIR/native/apps/file-manager/build/bin/vb-file-manager}"
elif [[ -z ${VIBRANIUM_FILE_MANAGER_BACKEND:-} ]]; then
  t_block "vb-file-manager: declared artifact env VIBRANIUM_FILE_MANAGER_BACKEND unset under runner"
fi

WIN_DIR="$(mktemp -d "${TMPDIR:-/tmp}/vb-fm-windows.XXXXXX")"
WIN_STATE="$(mktemp -d "${TMPDIR:-/tmp}/vb-fm-windows-state.XXXXXX")"
trap_add 'rm -rf "${WIN_DIR:-}" "${WIN_STATE:-}"; qp_teardown'

mkdir -p "$WIN_DIR/a/sub" "$WIN_DIR/b" "$WIN_DIR/ro"
printf 'a' > "$WIN_DIR/a/a.txt"
printf 's' > "$WIN_DIR/a/sub/s.txt"
printf 'b' > "$WIN_DIR/b/b.txt"
printf 'ro' > "$WIN_DIR/ro/file.txt"
chmod 0555 "$WIN_DIR/ro"

export VIBRANIUM_STATE="$WIN_STATE"
export VB_FM_WIN_A="$WIN_DIR/a"
export VB_FM_WIN_A_SUB="$WIN_DIR/a/sub"
export VB_FM_WIN_B="$WIN_DIR/b"
export VB_FM_WIN_RO="$WIN_DIR/ro"
export VB_FM_WIN_RO_FILE="$WIN_DIR/ro/file.txt"
printf '{"screens":[{"name":"File Manager test","width":1920,"height":1080}]}\n' > "$WIN_STATE/screen.json"

if ! qp_run "$TESTS_SHELL_DIR/suites/qml/probes/file-manager-windows.qml" 30 "$WIN_STATE/screen.json"; then
  t_no "the multi-window probe reached ##DONE##" \
    "$(printf 'probe did not finish.\n%s' "$(qp_out | tail -40)")"
else
  t_eq "the multi-window probe ran without throwing" "" "$(qp_get probe.error)"
  qp_assert "the shared backend answers" backendReady true
  qp_assert "two windows exist at once" twoWindows true
  qp_assert "each window keeps its own directory" independentDirs true
  qp_assert "the backend stays ready with two windows" backendShared true
  qp_assert "the first window navigates on its own" firstWindowNavigated true
  qp_assert "navigation leaves the second window untouched" secondWindowUnaffected true
  qp_assert "Ctrl+N opens another window" ctrlNNewWindow true
  qp_assert "the read-only folder lists" readOnlyDirListed true
  qp_assert "creation is refused in a read-only folder" readOnlyCannotCreate true
  qp_assert "Create New Folder is disabled there" readOnlyCreateDisabled true
  qp_assert "the disabled create entry explains itself" readOnlyCreateTip true
  qp_assert "entry capabilities block remove in a read-only parent" capabilitiesBlockEntryRemove true
  qp_assert "directory capabilities block create with a reason" capabilitiesBlockCreate true
  qp_assert "a mounted disk offers the regular Open in group" deviceOpenIn "Open in New Tab|Open in Split View|Open in Terminal"
  qp_assert "a mounted network offers New Tab and Split View" networkOpenIn "Open in New Tab|Open in Split View"
  qp_assert "media info probes without debounce into the cache" mediaCacheWarmed true
  qp_assert "re-selection paints media rows synchronously from cache" mediaCacheHitInstant true
  qp_assert "tabs-instead preference spawns no window" prefTabNoWindow true
  qp_assert "tabs-instead preference opens a tab" prefTabAdded true
  qp_assert "the drag preview obeys its owner token" previewTokenDiscipline true
  qp_assert "the drag preview hover gate balances" previewHoverGate true
  qp_assert "a native drop onto a window is accepted" externalDropAccepted true
  qp_assert "the dropped file lands through the transfer path" externalDropLanded true
  qp_assert "one window closes on request" closeOneWindow true
  qp_assert "the other windows remain" oneWindowClosed true
  qp_assert "the backend survives one window closing" backendSurvivesClose true
  qp_assert "the survivor keeps its listing" survivorStillListed true
  qp_assert "the backend stops after the last window" backendStopsAfterLast true
  qp_assert "the facade hides with no windows" facadeHidden true
fi

chmod -R u+w "$WIN_DIR/ro" 2> /dev/null || true
unset VB_FM_WIN_A VB_FM_WIN_A_SUB VB_FM_WIN_B VB_FM_WIN_RO VB_FM_WIN_RO_FILE VIBRANIUM_STATE
rm -rf "$WIN_DIR" "$WIN_STATE"

t_summary
