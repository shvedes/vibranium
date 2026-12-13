#!/bin/bash
# Suite: File Manager list navigation, details, rename/undo and cut rows.
#
# Split from file-manager-ui: these probes own list-shaped fixtures, and they
# run concurrently with the tab/persistence group instead of behind it.

source "$(dirname "${BASH_SOURCE[0]}")/../../lib/lib.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/harness.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/qmlprobe.sh"

t_init "file-manager-interaction" "File Manager list, details, rename, undo and cut"

require_qs
# Runner resolves this backend only via the declared file-manager
# artifact (fail-closed below if unset); VB_TEST_RUN_ID is set only by
# the runner. Direct runs keep the legacy dev-build fallback.
if [[ -z ${VB_TEST_RUN_ID:-} ]]; then
  export VIBRANIUM_FILE_MANAGER_BACKEND="${VIBRANIUM_FILE_MANAGER_BACKEND:-$VIBRANIUM_DIR/native/apps/file-manager/build/bin/vb-file-manager}"
elif [[ -z ${VIBRANIUM_FILE_MANAGER_BACKEND:-} ]]; then
  t_block "vb-file-manager: declared artifact env VIBRANIUM_FILE_MANAGER_BACKEND unset under runner"
fi
OLD_STATE="${VIBRANIUM_STATE-}"
LIST_DIR=""
LIST_STATE=""
SCROLL_DIR=""
SCROLL_STATE=""
DETAIL_DIR=""
DETAIL_STATE=""
RENAME_STATE=""
CUT_DIR=""
CUT_STATE=""
GRID_FIXTURES=""
trap_add 'rm -rf "${LIST_DIR:-}" "${LIST_STATE:-}" "${SCROLL_DIR:-}" "${SCROLL_STATE:-}" "${DETAIL_DIR:-}" "${DETAIL_STATE:-}" "${RENAME_STATE:-}" "${CUT_DIR:-}" "${CUT_STATE:-}" "${GRID_FIXTURES:-}"; qp_teardown'

LIST_DIR="$(mktemp -d "${TMPDIR:-/tmp}/vb-fm-list.XXXXXX")"
LIST_STATE="$(mktemp -d "${TMPDIR:-/tmp}/vb-fm-list-state.XXXXXX")"
mkdir -p "$LIST_DIR/a/with space" "$LIST_DIR/b" "$LIST_STATE"
for i in $(seq -w 1 120); do printf 'x' > "$LIST_DIR/a/file-$i.txt"; done
printf 'x' > "$LIST_DIR/a/with space/inside.txt"
ln -s "$LIST_DIR/a/missing-target" "$LIST_DIR/a/with space/broken link"
for i in $(seq -w 1 120); do printf 'x' > "$LIST_DIR/b/other-$i.txt"; done
trap_add 'rm -rf "${LIST_DIR:-}" "${LIST_STATE:-}"; qp_teardown'
export VIBRANIUM_STATE="$LIST_STATE"
export VB_FM_LIST_DIR="$LIST_DIR"
if ! qp_run "$TESTS_SHELL_DIR/suites/qml/probes/file-manager-list.qml" 40; then
  t_no "the list-view probe reached ##DONE##" \
    "$(printf 'probe did not finish.\n%s' "$(qp_out | tail -40)")"
else
  t_eq "the list-view probe ran without throwing" "" "$(qp_get probe.error)"
  qp_assert "the conventional list is the visible view" compactVisible true
  qp_assert "the details table hides in list view" detailsHidden true
  qp_assert "list view has no column header" headerHidden true
  qp_assert "list rows fill top-to-bottom in columns" flowVertical true
  qp_assert "list rows keep the shared row rhythm" rowHeightMatches true
  qp_assert "list columns size themselves from the names" columnWidthMatches true
  qp_assert "list columns start beside the previous column" columnFlow true
  qp_assert "list clicks resolve their row" clickMapsRow true
  qp_assert "list columns overflow horizontally" horizontalOverflow true
  qp_assert "Down moves one list row" downStepsOneRow true
  qp_assert "Right moves one list column" rightStepsOneColumn true
  qp_assert "Escape clears the listing selection" escapeClearsSelection true
  qp_assert "details return with their header" detailsRestored true
  qp_assert "clicking empty space dismisses the path editor" emptySpaceDismissesPathEditor true
  qp_assert "network URIs are recognised as remote" remoteUriDetected true
  qp_assert "network locations walk up one URI segment" remoteParent true
  qp_assert "network names are decoded from the URI" remoteName true
  qp_assert "network breadcrumbs keep URI paths" remoteCrumbs true
  qp_assert "a file:// path reaches its folder" uriReached true
  qp_assert "the file URI target lists its contents" uriRows 2
  qp_assert "Alt+Enter with no selection opens folder properties" folderProperties true
  qp_assert "folder properties name the current folder" folderPropertiesName true
  qp_assert "broken symlinks keep their target path" brokenTargetPath true
  qp_assert "broken symlinks mark the target as broken" brokenTargetFlag true
  qp_assert "broken symlink targets carry a broken suffix" brokenTargetSuffix true
  qp_assert "the broken suffix is visible after the target" brokenSuffixRendered true
  qp_assert "the broken suffix is rendered italic" brokenSuffixItalic true
  qp_assert "the broken target path is rendered red" brokenPathRed true
  qp_assert "the split pane shows the conventional list" splitCompactVisible true
  qp_assert "the split details table hides in list view" splitDetailsHidden true
  qp_assert "the split list has no column header" splitHeaderHidden true
  qp_assert "split list clicks resolve their row" splitClickMapsRow true
  qp_assert "a split tab restores its cached listing" splitRestoreRows 121
  qp_assert "a restored split tab needs no spinner" splitRestoreLoading false
  qp_assert "a restored split tab lands on its folder" splitRestoreDir true
  qp_assert "a restored split tab revalidates" splitRevalidated true
fi
unset VB_FM_LIST_DIR
export VIBRANIUM_STATE="${OLD_STATE:-}"
rm -rf "$LIST_DIR" "$LIST_STATE"
LIST_DIR=""
LIST_STATE=""

# A huge List must keep both scroll axes inside their content after extreme
# offsets, a reveal at either end, and a reflow.
SCROLL_DIR="$(mktemp -d "${TMPDIR:-/tmp}/vb-fm-scroll.XXXXXX")"
SCROLL_STATE="$(mktemp -d "${TMPDIR:-/tmp}/vb-fm-scroll-state.XXXXXX")"
mkdir -p "$SCROLL_DIR/huge" "$SCROLL_STATE"
for i in $(seq -w 1 2400); do printf 'x' > "$SCROLL_DIR/huge/entry-$i.txt"; done
trap_add 'rm -rf "${SCROLL_DIR:-}" "${SCROLL_STATE:-}"; qp_teardown'
export VIBRANIUM_STATE="$SCROLL_STATE"
export VB_FM_SCROLL_DIR="$SCROLL_DIR"
if ! qp_run "$TESTS_SHELL_DIR/suites/qml/probes/file-manager-list-scroll.qml" 35; then
  t_no "the huge-list scroll probe reached ##DONE##" \
    "$(printf 'probe did not finish.\n%s' "$(qp_out | tail -40)")"
else
  t_eq "the huge-list probe ran without throwing" "" "$(qp_get probe.error)"
  qp_assert "a huge list loads" rowCount 2400
  qp_assert "the column layout fits the viewport height" listFitsHeight true
  qp_assert "both axes start inside the content" initialBounds true
  qp_assert "an offset before the first column is clamped" startClamped true
  qp_assert "an offset past the last column is clamped" endClamped true
  qp_assert "revealing the last row stays inside the content" lastRevealBounds true
  qp_assert "the last row lands on the end edge" lastRevealAtEnd true
  qp_assert "revealing the first row stays inside the content" firstRevealBounds true
  qp_assert "the first row lands on the start edge" firstRevealAtStart true
  qp_assert "a shorter viewport keeps the offset inside" resizeBounds true
  qp_assert "the reflow lands inside the new end" resizeRecovered true
  qp_assert "growing the viewport keeps the offset inside" growBounds true
  qp_assert "the icon grid leaves a blank gutter to test" gridGutter true
  qp_assert "a blank gutter click selects nothing" blankGutterRejected true
  qp_assert "a click on a real cell still selects it" occupiedCellAccepted true
  qp_assert "Page Up is accepted" pageUpAccepted true
  qp_assert "Page Up does not jump in the same tick" pageUpDeferred true
  qp_assert "Page Up animates the focused view" pageUpScrolls true
  qp_assert "Page Down is accepted" pageDownAccepted true
  qp_assert "Page Down animates the focused view" pageDownScrolls true
  qp_assert "Home is accepted" homeAccepted true
  qp_assert "Home animates the focused view to the top" homeScrollsTop true
  qp_assert "End is accepted" endAccepted true
  qp_assert "End animates the focused view to the bottom" endScrollsBottom true
fi
export VB_FM_BIG_DIR="$SCROLL_DIR/huge"
export VIBRANIUM_STATE="$SCROLL_STATE"
if ! qp_run "$TESTS_SHELL_DIR/suites/qml/probes/file-manager-details-large.qml" 25; then
  t_no "the large Details probe reached ##DONE##" "$(qp_out | tail -40)"
else
  qp_assert "a large Details listing loads" initialRowCount 2400
  qp_assert "the initial Details range matches the row pitch" initialPitchAligned true
  qp_assert "a row-pitch change keeps the Details range aligned" zoomedPitchAligned true
  qp_assert "the Details end reaches its scroll edge" endAtEdge true
  qp_assert "the Details end paints every visible row" endGaps none
  qp_assert "the Details end creates the last delegate" endLastItem true
  qp_assert "Home is accepted in Details" homeAccepted true
  qp_assert "Home returns the large Details list to the top" homeAtTop true
  qp_assert "End is accepted in Details" endAccepted true
  qp_assert "End lands on the large Details scroll edge" endKeyAtEdge true
  qp_assert "End leaves no blank band in Details" endKeyGaps none
fi
unset VB_FM_BIG_DIR
unset VB_FM_SCROLL_DIR
export VIBRANIUM_STATE="${OLD_STATE:-}"
rm -rf "$SCROLL_DIR" "$SCROLL_STATE"
SCROLL_DIR=""
SCROLL_STATE=""

# Icon view: a removal above the viewport moves GridView's originY, so the
# scroll window and every hit test must use the origin-relative band. This
# removes all but the last 200 entries while scrolled to the end, exactly what
# a watcher reload does after a trash operation, then checks the grid still
# paints and that clicks resolve.
t_section "icon view keeps painting and accepting input"
GRID_FIXTURES="$(mktemp -d "${TMPDIR:-/tmp}/vb-fm-grid.XXXXXX")"
mkdir -p "$GRID_FIXTURES/large" "$GRID_FIXTURES/input" "$GRID_FIXTURES/state"
for i in $(seq -w 1 1600); do : > "$GRID_FIXTURES/large/entry-$i.txt"; done
for i in $(seq -w 1 12); do : > "$GRID_FIXTURES/input/entry-$i.txt"; done
export VIBRANIUM_STATE="$GRID_FIXTURES/state"
export VB_FM_GRID_DIR="$GRID_FIXTURES/large"
if ! qp_run "$TESTS_SHELL_DIR/suites/qml/probes/file-manager-grid-origin.qml" 40; then
  t_no "the icon-grid origin probe reached ##DONE##" \
    "$(printf 'probe did not finish.\n%s' "$(qp_out | tail -40)")"
else
  qp_assert "the grid starts with every visible cell painted" beforePaintedPositive true
  qp_assert "a removal above the viewport leaves cells painted" afterStaysVisible true
  qp_assert "the scroll position stays inside the new content band" afterClampedInsideContent true
  qp_assert "the origin moves with the surviving rows" afterOriginTracksItems true
  qp_assert "scrolling to the top still paints cells" topStaysVisible true
  qp_assert "the top scroll position lands on the first item" topClampedToFirstItem true
fi
export VB_FM_GRID_INPUT_DIR="$GRID_FIXTURES/input"
if ! qp_run "$TESTS_SHELL_DIR/suites/qml/probes/file-manager-grid-input.qml" 25; then
  t_no "the icon-grid input probe reached ##DONE##" \
    "$(printf 'probe did not finish.\n%s' "$(qp_out | tail -40)")"
else
  t_eq "the icon-grid input probe ran without throwing" "" "$(qp_get probe.error)"
  qp_assert "a click point resolves to its cell" hitTestFirstCell 0
  qp_assert "the hit test runs without throwing" hitTestNoThrow true
  qp_assert "the resolved cell selects through the same path" selectionRoundTrip true
  qp_assert "the tile gap is not a cell" hitTestGap -1
  qp_assert "the icon grid is on screen" gridVisible true
fi
unset VB_FM_GRID_DIR VB_FM_GRID_INPUT_DIR
export VIBRANIUM_STATE="${OLD_STATE:-}"
rm -rf "$GRID_FIXTURES"
GRID_FIXTURES=""

# Return commits the inline editor. If that key bubbles to the window it
# opens the path the rename replaces and reports it missing.
t_section "committing a rename with Return"
RENAME_DIR="$(mktemp -d "${TMPDIR:-/tmp}/vb-fm-rename.XXXXXX")"
RENAME_STATE="$(mktemp -d "${TMPDIR:-/tmp}/vb-fm-rename-state.XXXXXX")"
printf 'hello\n' > "$RENAME_DIR/before.txt"
export VIBRANIUM_STATE="$RENAME_STATE"
export VB_FM_RENAME_DIR="$RENAME_DIR"
if ! qp_run "$TESTS_SHELL_DIR/suites/qml/probes/file-manager-rename-save.qml" 25; then
  t_no "the rename commit probe reached ##DONE##" \
    "$(printf 'probe did not finish.\n%s' "$(qp_out | tail -40)")"
else
  t_eq "the rename commit probe ran without throwing" "" "$(qp_get probe.error)"
  qp_assert "committing a rename does not open the old path" renameQuiet true
  qp_assert "the renamed file is on screen" renameLanded true
  qp_assert "the old path leaves the listing" renameOldGone true
  qp_assert "rename state settles after the reply" renameSettled true
fi
unset VB_FM_RENAME_DIR
export VIBRANIUM_STATE="${OLD_STATE:-}"
rm -rf "$RENAME_DIR" "$RENAME_STATE"
RENAME_DIR=""
RENAME_STATE=""

# Undo/redo is session history over clean rename, trash, copy and move
# operations. The probe uses a temporary fixture and a temporary Trash.
t_section "undo and redo"
HISTORY_DIR="$(mktemp -d "${TMPDIR:-/tmp}/vb-fm-history.XXXXXX")"
HISTORY_STATE="$(mktemp -d "${TMPDIR:-/tmp}/vb-fm-history-state.XXXXXX")"
HISTORY_DATA="$(mktemp -d "${TMPDIR:-/tmp}/vb-fm-history-data.XXXXXX")"
mkdir -p "$HISTORY_DIR/dest"
printf 'rename\n' > "$HISTORY_DIR/rename.txt"
printf 'trash\n' > "$HISTORY_DIR/trash.txt"
printf 'copy\n' > "$HISTORY_DIR/copy.txt"
printf 'move\n' > "$HISTORY_DIR/move.txt"
HISTORY_OLD_STATE="${VIBRANIUM_STATE-}"
HISTORY_OLD_DATA="${XDG_DATA_HOME-}"
export VIBRANIUM_STATE="$HISTORY_STATE"
export XDG_DATA_HOME="$HISTORY_DATA"
export VB_FM_HISTORY_DIR="$HISTORY_DIR"
if ! qp_run "$TESTS_SHELL_DIR/suites/qml/probes/file-manager-history.qml" 30; then
  t_no "the undo probe reached ##DONE##" \
    "$(printf 'probe did not finish.\n%s' "$(qp_out | tail -40)")"
else
  t_eq "the undo probe ran without throwing" "" "$(qp_get probe.error)"
  qp_assert "a rename lands" rename.landed true
  qp_assert "Ctrl+Z restores the old name" rename.undo true
  qp_assert "Ctrl+Shift+Z reapplies the rename" rename.redo true
  qp_assert "a trash move lands" trash.landed true
  qp_assert "undo restores a trashed entry" trash.undo true
  qp_assert "redo trashes it again" trash.redo true
  qp_assert "a copy lands" copy.landed true
  qp_assert "Ctrl+Z removes the copy" copy.undo true
  qp_assert "Ctrl+Shift+Z recreates the copy" copy.redo true
  qp_assert "a move lands" move.landed true
  qp_assert "undo moves the entry back" move.undo true
  qp_assert "redo moves it again" move.redo true
  qp_assert "Ctrl+Z is accepted in the listing" keyboard.undoAccepted true
  qp_assert "Ctrl+Shift+Z is accepted in the listing" keyboard.redoAccepted true
fi
unset VB_FM_HISTORY_DIR
export VIBRANIUM_STATE="$HISTORY_OLD_STATE"
if [[ -n $HISTORY_OLD_DATA ]]; then export XDG_DATA_HOME="$HISTORY_OLD_DATA"; else unset XDG_DATA_HOME; fi
rm -rf "$HISTORY_DIR" "$HISTORY_STATE" "$HISTORY_DATA"
HISTORY_DIR=""
HISTORY_STATE=""
HISTORY_DATA=""

# F2 then Enter with no edits must close the editor without opening the
# selected folder behind it.
t_section "renaming without changes"
ENTER_DIR="$(mktemp -d "${TMPDIR:-/tmp}/vb-fm-rename-enter.XXXXXX")"
ENTER_STATE="$(mktemp -d "${TMPDIR:-/tmp}/vb-fm-rename-enter-state.XXXXXX")"
mkdir -p "$ENTER_DIR/keepdir"
export VIBRANIUM_STATE="$ENTER_STATE"
export VB_FM_RENAME_ENTER_DIR="$ENTER_DIR"
if ! qp_run "$TESTS_SHELL_DIR/suites/qml/probes/file-manager-rename-enter.qml" 25; then
  t_no "the unchanged-rename probe reached ##DONE##" \
    "$(printf 'probe did not finish.\n%s' "$(qp_out | tail -40)")"
else
  t_eq "the unchanged-rename probe ran without throwing" "" "$(qp_get probe.error)"
  qp_assert "Enter with no changes closes the editor" rename.editorClosed true
  qp_assert "Enter with no changes adds no undo step" rename.noHistory true
  qp_assert "Enter with no changes does not open the entry" rename.didNotOpen true
fi
unset VB_FM_RENAME_ENTER_DIR
export VIBRANIUM_STATE="${OLD_STATE:-}"
rm -rf "$ENTER_DIR" "$ENTER_STATE"
ENTER_DIR=""
ENTER_STATE=""

# Cutting dims the chosen rows instead of raising a notice, and the change
# follows the motion policy.
t_section "cut entries fade instead of announcing"
CUT_DIR="$(mktemp -d "${TMPDIR:-/tmp}/vb-fm-cut.XXXXXX")"
CUT_STATE="$(mktemp -d "${TMPDIR:-/tmp}/vb-fm-cut-state.XXXXXX")"
printf 'a\n' > "$CUT_DIR/a.txt"
printf 'b\n' > "$CUT_DIR/b.txt"
true_bin="$(type -P true || true)"
[[ -n $true_bin ]] && cp "$true_bin" "$CUT_DIR/tool"
printf '#!/bin/sh\nexit 0\n' > "$CUT_DIR/run.sh"
chmod +x "$CUT_DIR/run.sh"
printf 'read only\n' > "$CUT_DIR/readonly.txt"
chmod 0444 "$CUT_DIR/readonly.txt"
printf '#!/usr/bin/env python3\nprint("hi")\n' > "$CUT_DIR/py_script"
chmod +x "$CUT_DIR/py_script"
[[ -n $true_bin ]] && ln -s tool "$CUT_DIR/tool-link"
export VIBRANIUM_STATE="$CUT_STATE"
export VB_FM_CUT_DIR="$CUT_DIR"
if ! qp_run "$TESTS_SHELL_DIR/suites/qml/probes/file-manager-cut.qml" 25; then
  t_no "the cut probe reached ##DONE##" \
    "$(printf 'probe did not finish.\n%s' "$(qp_out | tail -40)")"
else
  t_eq "the cut probe ran without throwing" "" "$(qp_get probe.error)"
  qp_assert "cutting shows no notice" cutQuiet true
  qp_assert "cut entries dim to fifty percent" cutOpacity true
  qp_assert "only the cut entries dim" cutOnlyTarget true
  qp_assert "the cut state fades rather than jumping" cutFaded true
  qp_assert "a new copy clears the cut state" cutCleared true
  qp_assert "clearing the cut stays quiet" cutStillQuiet true
  qp_assert "ELF executables use the binary glyph" binaryKind true
  qp_assert "executable programs and scripts get green icons" executableGreen true
  qp_assert "shebang scripts use the code glyph" scriptKind true
  qp_assert "symlink icons keep the neutral colour" symlinkNeutral true
  qp_assert "a read-only entry in a writable folder keeps parent-gated actions" readOnlyMenu true
  qp_assert "a finished copy selects its target" transferSelected true
  qp_assert "a finished copy deselects the old selection" transferDeselects true
  qp_assert "device nodes are classified by the backend" deviceKind true
  qp_assert "device icons are yellow" deviceYellow true
  qp_assert "device menus disable all file actions including Open" deviceMenu true
fi
unset VB_FM_CUT_DIR
export VIBRANIUM_STATE="${OLD_STATE:-}"
rm -rf "$CUT_DIR" "$CUT_STATE"
CUT_DIR=""
CUT_STATE=""

t_summary
