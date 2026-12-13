#!/bin/bash
# Suite: Bulk Rename popup, native execution/undo and Ctrl+Scroll zoom.
#
# The probe edits the dialog's own rule model, waits for the native preview,
# submits the rename, reads the resulting names back from the fixture folder,
# and undoes the batch through the window's history. It also drives the wheel
# entry point to prove the visual zoom is immediate while the preference write
# is deferred and coalesced.
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/lib.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/harness.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/qmlprobe.sh"

t_init "file-manager-bulkrename" "Bulk Rename and zoom behavior"

require_qs
# Runner resolves this backend only via the declared file-manager
# artifact (fail-closed below if unset); VB_TEST_RUN_ID is set only by
# the runner. Direct runs keep the legacy dev-build fallback.
if [[ -z ${VB_TEST_RUN_ID:-} ]]; then
  export VIBRANIUM_FILE_MANAGER_BACKEND="${VIBRANIUM_FILE_MANAGER_BACKEND:-$VIBRANIUM_DIR/native/apps/file-manager/build/bin/vb-file-manager}"
elif [[ -z ${VIBRANIUM_FILE_MANAGER_BACKEND:-} ]]; then
  t_block "vb-file-manager: declared artifact env VIBRANIUM_FILE_MANAGER_BACKEND unset under runner"
fi
DIR="$(mktemp -d "${TMPDIR:-/tmp}/vb-fm-bulk.XXXXXX")"
STATE="$(mktemp -d "${TMPDIR:-/tmp}/vb-fm-bulk-state.XXXXXX")"
printf 'a\n' > "$DIR/file-01.txt"
printf 'b\n' > "$DIR/file-02.txt"
printf 'c\n' > "$DIR/file-03.txt"
printf 'hidden\n' > "$DIR/.hidden.txt"
export VB_FM_BULK_DIR="$DIR"
export VIBRANIUM_STATE="$STATE"
trap_add 'rm -rf "${DIR:-}" "${STATE:-}"; qp_teardown'

if ! qp_run "$TESTS_SHELL_DIR/suites/qml/probes/file-manager-bulkrename.qml" 45; then
  t_no "the bulk rename probe reached ##DONE##" \
    "$(printf 'probe did not finish.\n%s' "$(qp_out | tail -40)")"
else
  t_eq "the bulk rename probe ran without throwing" "" "$(qp_get error)"
  qp_assert "a wheel burst changes the displayed zoom immediately" zoomImmediate true
  qp_assert "the preference is not written on the first wheel frame" zoomPrefDeferred true
  qp_assert "the zoom keeps the selection identities" zoomSelectionKept true
  qp_assert "the deferred preference settles after the burst" zoomPrefSettled true
  qp_assert "zooming does not reload the listing" zoomNoReload true
  qp_assert "Ctrl+0 resets the displayed zoom" zoomReset true
  qp_assert "Icons view fits thumbnails without cropping" iconsProportional true
  qp_assert "a multiple selection is eligible for bulk rename" bulkEligible true
  qp_assert "the toolbar entry opens the dialog" bulkOpened true
  qp_assert_contains "the dialog title names the folder and count" bulkTitle "Bulk Rename ("
  qp_assert_contains "the dialog title includes the item count" bulkTitle "3 items</font>)"
  qp_assert_contains "the dialog title uses the accent token" bulkTitle "color=\"#"
  qp_assert "the dialog has no close button" bulkHasClose false
  qp_assert "the dialog has no subtitle" bulkHasSubtitle false
  qp_assert "the native preview returns one row per selected entry" bulkPreviewCount 3
  qp_assert "preview rows carry a raw identity" bulkKeyed true
  qp_assert "a prefix rule reaches the proposed names" bulkPrefixApplied true
  qp_assert "the changed count follows the rule" bulkChanged true
  qp_assert "duplicate destinations are shown as conflicts" bulkConflicts true
  qp_assert "a conflicting plan cannot be submitted" bulkSubmitBlocked true
  qp_assert "excluding an entry recomputes the plan" bulkExclusionApplied true
  qp_assert "the exclusion is counted in the summary" bulkExcludedCounted true
  qp_assert "toggling an excluded row includes it again" bulkReincluded true
  qp_assert "excluding it a second time restores a clean plan" bulkExcludedAgain true
  qp_assert "a clean plan can be submitted" bulkSubmitReady true
  qp_assert "the rename executed on the filesystem" bulkExecuted true
  qp_assert "unselected entries were not touched" bulkUnselectedUntouched true
  qp_assert "the rename is recorded in the window history" bulkHistoryRecorded true
  qp_assert "undo restored every original name" bulkUndoRestored true
  qp_assert "the probe completed" bulkDone true
fi

t_summary
