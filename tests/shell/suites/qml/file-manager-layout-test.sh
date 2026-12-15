#!/bin/bash
# Suite: File Manager compact layout, search and thumbnails

# Split from file-manager-surfaces so each probe group gets its own cold start
# in parallel with the others instead of queueing behind them.

source "$(dirname "${BASH_SOURCE[0]}")/../../lib/lib.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/harness.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/qmlprobe.sh"

t_init "file-manager-layout" "File Manager compact layout, search and thumbnails"

require_qs
# Runner resolves this backend only via the declared file-manager
# artifact (fail-closed below if unset); VB_TEST_RUN_ID is set only by
# the runner. Direct runs keep the legacy dev-build fallback.
if [[ -z ${VB_TEST_RUN_ID:-} ]]; then
  export VIBRANIUM_FILE_MANAGER_BACKEND="${VIBRANIUM_FILE_MANAGER_BACKEND:-$VIBRANIUM_DIR/native/apps/file-manager/build/bin/vb-file-manager}"
elif [[ -z ${VIBRANIUM_FILE_MANAGER_BACKEND:-} ]]; then
  t_block "vb-file-manager: declared artifact env VIBRANIUM_FILE_MANAGER_BACKEND unset under runner"
fi
PREVIEW_BACKEND="$VIBRANIUM_FILE_MANAGER_BACKEND"
START_DIR="$(mktemp -d "${TMPDIR:-/tmp}/vb-fm-surfaces.XXXXXX")"
STATE_DIR=""
mkdir -p "$START_DIR/files" "$START_DIR/state"
touch "$START_DIR/files/example.txt"
printf '{"screens":[{"name":"File Manager test","width":1920,"height":1080}]}\n' > "$START_DIR/screen.json"
export VB_FM_START_DIR="$START_DIR/files"
export VIBRANIUM_STATE="$START_DIR/state"
trap_add 'rm -rf "${START_DIR:-}" "${STATE_DIR:-}"; qp_teardown'

t_section "narrow windows keep the panels as hover overlays"
if [[ -n "$START_DIR" ]]; then
  COMPACT_STATE="$(mktemp -d "${TMPDIR:-/tmp}/vb-fm-compact-state.XXXXXX")"
  export VIBRANIUM_STATE="$COMPACT_STATE"
  if ! qp_run "$TESTS_SHELL_DIR/suites/qml/probes/file-manager-compact.qml" 30 "$START_DIR/screen.json"; then
    t_no "the compact layout probe reached ##DONE##" "$(qp_out | tail -40)"
  else
    qp_assert "the minimum window is too narrow for docked panels" compactAtMinimum true
    qp_assert "the minimum width fits seven Icons View columns" minimumFitsSevenColumns true
    qp_assert "entering compact mode animates the panel space" compactEntryAnimated true
    qp_assert "the preview is completely hidden in compact mode" previewHiddenInCompact true
    qp_assert "the sidebar edge glows while its reveal is pending" edgeGlowOnHover true
    qp_assert "the left edge reveals the sidebar" leftEdgeRevealsSidebar true
    qp_assert "leaving the edge dismisses the overlay" leavingEdgeDismissesOverlay true
    qp_assert "a context menu cancels a pending overlay" menuCancelsReveal true
    qp_assert "the overlay needs a fresh hover after the menu" menuNeedsFreshHover true
    qp_assert "a fresh hover reveals the overlay again" freshHoverReopensOverlay true
    qp_assert "a wider window docks both panels again" dockRestoredAboveThreshold true
    qp_assert "leaving compact mode animates the panel space" compactExitAnimated true
    qp_assert "rapid resizing returns to compact layout" rapidResizeReturnsToCompact true
    qp_assert "Ctrl+E toggles the configured sidebar" ctrlETogglesSidebar true
    qp_assert "Ctrl+E restores the configured sidebar" ctrlERestoresSidebar true
  fi
  unset VIBRANIUM_STATE
  rm -rf "$COMPACT_STATE"
  COMPACT_STATE=""

  SIDEBAR_STATE="$(mktemp -d "${TMPDIR:-/tmp}/vb-fm-sidebar-state.XXXXXX")"
  export VIBRANIUM_STATE="$SIDEBAR_STATE"
  if ! qp_run "$TESTS_SHELL_DIR/suites/qml/probes/file-manager-sidebar.qml" 40 "$START_DIR/screen.json"; then
    t_no "the sidebar visibility probe reached ##DONE##" "$(qp_out | tail -40)"
  else
    qp_assert "a narrow launch starts in compact layout" startupCompact true
    qp_assert "the initial compact layout is not animated" startupNoCompactMotion true
    qp_assert "the requested sidebar is hidden on the first frame" startupSidebarHidden true
    qp_assert "the first frame gives the whole view to the listing" startupFileViewFull true
    qp_assert "hiding the sidebar does not notify" hideHasNoNotice true
    qp_assert "showing the sidebar in compact explains why it stays hidden" compactShowNotifies true
    qp_assert "showing the sidebar in compact never paints a strip" compactShowNoPeek true
    qp_assert "the compact show keeps the requested preference" compactShowStaysRequested true
    qp_assert "a wider window restores the requested sidebar" resizeRestoresSidebar true
    qp_assert "a wide hide does not notify" wideHideHasNoNotice true
    qp_assert "a wide show is silent" wideShowRestores true
    qp_assert "the sidebar and resize handle track the listing during the slide" sidebarSlideAlignsWithListing true
  fi
  unset VIBRANIUM_STATE
  rm -rf "$SIDEBAR_STATE"
  SIDEBAR_STATE=""

  QOL_STATE="$(mktemp -d "${TMPDIR:-/tmp}/vb-fm-qol-state.XXXXXX")"
  export VIBRANIUM_STATE="$QOL_STATE"
  if ! qp_run "$TESTS_SHELL_DIR/suites/qml/probes/file-manager-qol.qml" 25 "$START_DIR/screen.json"; then
    t_no "the quality-of-life probe reached ##DONE##" "$(qp_out | tail -40)"
  else
    t_eq "the quality-of-life probe ran without throwing" "" "$(qp_get error)"
    qp_assert "MTP and PTP do not appear in NETWORKS" portableNotInNetworks true
    qp_assert "MTP and PTP appear under REMOVABLE DISKS" portableInRemovableDisks true
    qp_assert "portable rows keep their protocol glyph in the path field" portableKeepsProtocolGlyph true
    qp_assert "portable tips name their transport" portableTipsNameTransport true
    qp_assert "Filter keeps the current directory's rows" filterKeepsRows true
    qp_assert "Filter paints no parent path below its rows" filterShowsNoPathSubtext true
    qp_assert "the remote size field has no clear affordance and reserves its suffix" remoteFieldGeometry true
    qp_assert "the remote notice uses the shared warning card" remoteNoticeUsesSharedCard true
    qp_assert "settings section titles carry vertical air" settingsSectionAir true
    qp_assert "Diagnostics and Clear thumbnail cache are separated" settingsDiagnosticsSpacing true
  fi
  unset VIBRANIUM_STATE
  rm -rf "$QOL_STATE"
  QOL_STATE=""
fi

# The path strip collapses only when the live strip width cannot hold the
# whole path. A seven-segment path with short names fits a normal window, so
# it must stay whole; six long segments must still collapse to the established
# root/ellipsis/last-four shape.
t_section "the path bar elides only when the path does not fit"
CRUMB_FIXTURES="$(mktemp -d "${TMPDIR:-/tmp}/vb-fm-crumbs.XXXXXX")"
CRUMB_SHORT="$CRUMB_FIXTURES/a/b/c/d/e"
mkdir -p "$CRUMB_SHORT"
CRUMB_LONG="$(python3 - "$CRUMB_FIXTURES" <<'PY'
import pathlib
import sys

path = pathlib.Path(sys.argv[1])
for name in ("root", "b" * 60, "c" * 60, "d" * 60, "e" * 60, "f" * 60):
    path = path / name
path.mkdir(parents=True)
print(path)
PY
)"
CRUMB_STATE="$(mktemp -d "${TMPDIR:-/tmp}/vb-fm-crumb-state.XXXXXX")"
export VIBRANIUM_STATE="$CRUMB_STATE"
export VB_FM_CRUMB_SHORT="$CRUMB_SHORT"
export VB_FM_CRUMB_LONG="$CRUMB_LONG"
printf '{"screens":[{"name":"File Manager test","width":1920,"height":1080}]}\n' > "$CRUMB_FIXTURES/screen.json"
if ! qp_run "$TESTS_SHELL_DIR/suites/qml/probes/file-manager-path-elision.qml" 25 "$CRUMB_FIXTURES/screen.json"; then
  t_no "the path-elision probe reached ##DONE##" "$(qp_out | tail -40)"
else
  t_note "path-elision measurements: stripWidths=$(qp_get stripWidths) labels=$(qp_get shortPathLabels)"
  qp_assert "a path that fits is shown whole" shortPathKeptWhole true
  qp_assert "the measured full-path width fits the live strip" fullPathFits true
  qp_assert "the strip content width follows the measured row" contentWidthIsLive true
  qp_assert "a path that cannot fit collapses in the middle" longPathCollapsed true
  qp_assert "the collapsed path keeps its four nearest ancestors" longPathTailKept true
fi
unset VB_FM_CRUMB_SHORT VB_FM_CRUMB_LONG
export VIBRANIUM_STATE="$START_DIR/state"
rm -rf "$CRUMB_FIXTURES" "$CRUMB_STATE"


t_section "search matches paths and keeps hidden filtering live"
if [[ -n "$START_DIR" ]]; then
  SEARCH_DIR="$START_DIR/search-pipeline"
  mkdir -p "$SEARCH_DIR/alpha" "$SEARCH_DIR/needle-dir" "$SEARCH_DIR/.hidden" \
    "$SEARCH_DIR/gamma" "$START_DIR/search-state"
  : >"$SEARCH_DIR/alpha/needle-a.txt"
  : >"$SEARCH_DIR/needle-dir/needle-b.txt"
  : >"$SEARCH_DIR/needle-dir/plain.txt"
  : >"$SEARCH_DIR/.hidden/needle-c.txt"
  : >"$SEARCH_DIR/gamma/other.txt"
  export VB_FM_SEARCH_DIR="$SEARCH_DIR"
  export VIBRANIUM_STATE="$START_DIR/search-state"
  if ! qp_run "$TESTS_SHELL_DIR/suites/qml/probes/file-manager-search-pipeline.qml" 25 "$START_DIR/screen.json"; then
    t_no "the search pipeline probe reached ##DONE##" "$(qp_out | tail -40)"
  else
    qp_assert "the hidden filter starts off" hiddenOffInitially true
    qp_assert "watch updates honor byte keys and URI arguments stay unkeyed" keyedUpdates true
    qp_assert "accept and edit retire the timer and the pending walk" debounceRetired true
    qp_assert "a path-only hit is a search result" pathMatchedSubtext true
    qp_assert "hidden entries stay out of the first result set" hiddenExcluded true
    qp_assert "the first result set has every visible path hit" visibleResultCount true
    qp_assert "a path-only hit highlights the matching subtext" pathOnlyHighlight true
    qp_assert "toggling hidden rebuilds the open search in place" hiddenReactiveInSearch true
    qp_assert "rapid typing settles on the last query only" rapidTypingFinalQuery true
    qp_assert "rapid typing never duplicates a result" rapidTypingNoDuplicates true
    qp_assert "entering search animates the path bar" searchRevealAnimatedIn true
    qp_assert "leaving search animates the path bar" searchRevealAnimatedOut true
    qp_assert "filter opens in the current view, not a details result list" filterModeOpened true
    qp_assert "filter applies to loaded rows without a search walk" filterLocalAndImmediate true
    qp_assert "an empty filter restores the directory" emptyFilterRestoresDirectory true
    qp_assert "filter switches to search in place" filterToSearchSwitchesMode true
    qp_assert "search still runs after leaving filter mode" searchAfterFilterReturnsResults true
    qp_assert "leaving search restores the chosen view" searchToFilterRestoresView true
  fi
fi

t_section "cached thumbnails stay visible across zoom changes"
if command -v python3 >/dev/null &&
    "$PREVIEW_BACKEND" --thumbnail-worker image --probe 2>/dev/null; then
  mkdir -p "$START_DIR/zoom-files" "$START_DIR/zoom-state" "$START_DIR/zoom-cache"
  python3 - "$START_DIR/zoom-files/thumbnail.png" <<'PY'
from pathlib import Path
import struct
import sys
import zlib

def chunk(kind, data):
    return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data))

Path(sys.argv[1]).write_bytes(
    b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", 180, 90, 8, 2, 0, 0, 0))
    + chunk(b"IDAT", zlib.compress((b"\x00" + b"\x20\x80\xff" * 180) * 90)) + chunk(b"IEND", b"")
)
PY
  OLD_CACHE="${VIBRANIUM_CACHE-}"
  export VIBRANIUM_CACHE="$START_DIR/zoom-cache"
  export VIBRANIUM_STATE="$START_DIR/zoom-state"
  export VB_THUMB_FIXTURE="$START_DIR/zoom-files"
  if ! qp_run "$TESTS_SHELL_DIR/suites/qml/probes/file-manager-thumbnail-zoom.qml" 25 "$START_DIR/screen.json"; then
    t_no "the thumbnail zoom probe reached ##DONE##" "$(qp_out | tail -40)"
  else
    qp_assert "the target zoom variant is already on disk" cachedVariant true
    qp_assert "zoom keeps the previous thumbnail while waiting" previousRetained true
    qp_assert "a recreated delegate recovers the cached thumbnail" restoredFromCache true
    qp_assert "zoom and asynchronous image loading keep the generic icon hidden" noPlaceholderFlash true
    qp_assert "detail thumbnails disappear when their view is off" detailsGateHidden true
    qp_assert "detail thumbnails return when their view is on" detailsGateRestored true
  fi
  unset VB_THUMB_FIXTURE
  if [[ -n ${OLD_CACHE:-} ]]; then export VIBRANIUM_CACHE="$OLD_CACHE"; else unset VIBRANIUM_CACHE; fi
else
  t_note "The thumbnail zoom probe requires Python and the libvips thumbnail decoder"
fi

t_section "renaming a media row regenerates its thumbnail"
if command -v python3 >/dev/null &&
    "$PREVIEW_BACKEND" --thumbnail-worker image --probe 2>/dev/null; then
  mkdir -p "$START_DIR/rename-thumb-files" "$START_DIR/rename-thumb-state" "$START_DIR/rename-thumb-cache"
  python3 - "$START_DIR/rename-thumb-files/before.png" "$START_DIR/rename-thumb-files/middle.png" <<'PY'
from pathlib import Path
import struct
import sys
import zlib

def chunk(kind, data):
    return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data))

for target in sys.argv[1:]:
    Path(target).write_bytes(
        b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", 180, 90, 8, 2, 0, 0, 0))
        + chunk(b"IDAT", zlib.compress((b"\x00" + b"\x20\x80\xff" * 180) * 90)) + chunk(b"IEND", b"")
    )
PY
  OLD_CACHE="${VIBRANIUM_CACHE-}"
  export VIBRANIUM_CACHE="$START_DIR/rename-thumb-cache"
  export VIBRANIUM_STATE="$START_DIR/rename-thumb-state"
  export VB_FM_RENAME_DIR="$START_DIR/rename-thumb-files"
  export VB_FM_RENAME_OLD="before.png"
  export VB_FM_RENAME_NEW="zzzz.png"
  export VB_FM_RENAME_TARGET="fileManagerRowThumbnail"
  export VB_FM_RENAME_VIEW="list"
  if ! qp_run "$TESTS_SHELL_DIR/suites/qml/probes/file-manager-thumbnail-rename.qml" 25 "$START_DIR/screen.json"; then
    t_no "the thumbnail rename probe reached ##DONE##" "$(qp_out | tail -40)"
  else
    qp_assert "renaming a row with a thumbnail regenerates it" regenerated true
  fi
  unset VB_FM_RENAME_DIR VB_FM_RENAME_OLD VB_FM_RENAME_NEW VB_FM_RENAME_TARGET VB_FM_RENAME_VIEW
  if [[ -n ${OLD_CACHE:-} ]]; then export VIBRANIUM_CACHE="$OLD_CACHE"; else unset VIBRANIUM_CACHE; fi
else
  t_note "The thumbnail rename probe requires Python and the libvips thumbnail decoder"
fi

t_summary
