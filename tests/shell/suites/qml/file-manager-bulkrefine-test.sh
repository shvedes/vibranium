#!/bin/bash
# Suite: path query button, refined Bulk Rename surface and eligibility.
#
# The probe drives the real window with QtTest pointer/key events: it opens
# Search from the path field, switches to Filter with the shortcut, reorders
# rules with the shared handle, uses the shared dropdowns, filters the preview
# and exercises F2. The fixture contains protected conventional names and
# read-only entries, so protected/no-access rows and entry-point gating come
# from the native backend rather than a stubbed plan.
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/lib.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/harness.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/qmlprobe.sh"

t_init "file-manager-bulkrefine" "Bulk Rename refinement and path query buttons"

require_qs
# Runner resolves this backend only via the declared file-manager
# artifact (fail-closed below if unset); VB_TEST_RUN_ID is set only by
# the runner. Direct runs keep the legacy dev-build fallback.
if [[ -z ${VB_TEST_RUN_ID:-} ]]; then
  export VIBRANIUM_FILE_MANAGER_BACKEND="${VIBRANIUM_FILE_MANAGER_BACKEND:-$VIBRANIUM_DIR/native/apps/file-manager/build/bin/vb-file-manager}"
elif [[ -z ${VIBRANIUM_FILE_MANAGER_BACKEND:-} ]]; then
  t_block "vb-file-manager: declared artifact env VIBRANIUM_FILE_MANAGER_BACKEND unset under runner"
fi
DIR="$(mktemp -d "${TMPDIR:-/tmp}/vb-fm-refine.XXXXXX")"
DENIED="$DIR/denied"
STATE="$(mktemp -d "${TMPDIR:-/tmp}/vb-fm-refine-state.XXXXXX")"
printf 'a\n' > "$DIR/alpha.txt"
printf 'b\n' > "$DIR/beta.txt"
printf 'c\n' > "$DIR/gamma.txt"
printf 'ignored\n' > "$DIR/.gitignore"
printf '[Desktop Entry]\nName=Folder\n' > "$DIR/.directory"
printf '{}\n' > "$DIR/package.json"
printf 'locked\n' > "$DIR/locked.txt"
printf 'locked2\n' > "$DIR/locked2.txt"
mkdir -p "$DIR/folder-a" "$DIR/folder-b" "$DENIED"
printf 'inside\n' > "$DENIED/inside.txt"
chmod 0444 "$DIR/locked.txt" "$DIR/locked2.txt"
chmod 0555 "$DENIED"
export VB_FM_REFINE_DIR="$DIR"
export VB_FM_REFINE_DENIED="$DENIED"
export VIBRANIUM_STATE="$STATE"
trap_add 'chmod 0755 "${DENIED:-}" 2>/dev/null; rm -rf "${DIR:-}" "${STATE:-}"; qp_teardown'

if ! qp_run "$TESTS_SHELL_DIR/suites/qml/probes/file-manager-bulkrefine.qml" 60; then
  t_no "the refinement probe reached ##DONE##" \
    "$(printf 'probe did not finish.\n%s' "$(qp_out | tail -60)")"
else
  t_eq "the refinement probe ran without throwing" "" "$(qp_get error)"
  if [[ ${VB_FM_REFINE_DEBUG:-0} == 1 ]]; then qp_out; fi

  # Path field integration.
  qp_assert "the path field shows a Search action by default" pathIconPresent true
  qp_assert "the resting icon is Search" pathIconDefaultSearch true
  qp_assert "the resting tooltip explains Search" pathIconDefaultTip true
  qp_assert "clicking the icon opens Search" pathIconSearchOpened true
  qp_assert "Search keeps the Search glyph" pathIconSearchStaysSearch true
  qp_assert "the icon slot does not move" pathIconGeometryStable true
  qp_assert "Escape closes Search" pathIconSearchClosed true
  qp_assert "Ctrl+Shift+F opens Filter" pathIconFilterShortcut true
  qp_assert "Filter replaces the glyph while filtering" pathIconFilterShown true
  qp_assert "the Filter tooltip names the mode" pathIconFilterTip true
  qp_assert "the field geometry is stable in Filter mode" pathIconFilterGeometryStable true
  qp_assert "clicking the Filter glyph closes Filter" pathIconFilterClickCloses true
  qp_assert "leaving Filter restores Search" pathIconRestored true
  qp_assert "Ctrl+F still opens Search" pathIconKeyboardSearch true

  # Preview, protection and permissions.
  qp_assert "a partial writable selection can open Bulk Rename" bulkEligiblePartial true
  qp_assert "a row resolves to its raw path key and display path" keyedIdentityKeepsPath true
  qp_assert "an entry identity keeps its MIME type" entryIdentityKeepsMime true
  qp_assert "the dialog has no top-right close button" bulkNoClose true
  qp_assert "the dialog has no subtitle" bulkNoSubtitle true
  qp_assert "the title counts every selected candidate" bulkTitleCount 8
  qp_assert "the title names the selection count" bulkTitleContext "8 items"
  qp_assert "the title accents the context value" bulkTitleAccent true
  qp_assert_contains "the title uses the required format" bulkTitleText "Bulk Rename ("
  qp_assert "the preview includes protected rows" bulkProtectedGit protected
  qp_assert "standard project metadata is protected" bulkProtectedPackage protected
  qp_assert "KDE folder metadata is protected" bulkProtectedDirectory protected
  qp_assert "a non-writable entry is visible but excluded" bulkInaccessible inaccessible
  qp_assert "protected and inaccessible rows are counted as excluded" bulkSummaryExcluded 5
  qp_assert "protected rows are dimmed" bulkGitRowDimmed true
  qp_assert "no-access rows are dimmed" bulkLockRowDimmed true
  qp_assert "protected inclusion controls are disabled" bulkGitCheckboxLocked true
  qp_assert "no-access inclusion controls are disabled" bulkLockCheckboxLocked true
  qp_assert_contains "a protected row explains itself" bulkGitTooltip "Protected"
  qp_assert_contains "a no-access row explains itself" bulkLockTooltip "Not writable"
  qp_assert "protected rows get no sequence number" bulkProtectedNoSequence true

  # Presentation-only search and select-all scope.
  qp_assert "search shows only matching visible rows" searchVisibleCount 1
  qp_assert "search keeps the total candidate count visible" searchTotalCount 8
  qp_assert "search does not disturb inclusion" searchKeepsPlan true
  qp_assert "an exclusion survives filtering" searchExclusionKept true
  qp_assert "select-all reflects only the filtered rows" searchAllVisibleFalse true
  qp_assert "select-all can include the filtered row" searchSelectAllVisibleOnly true
  qp_assert "select-all excludes only what is shown" searchSelectAllScope true
  qp_assert "search also matches proposed names" searchProposedMatchOriginal true
  qp_assert "a proposed-name match narrows the preview" searchMatchesProposed true

  # Shared choices and drag reorder.
  qp_assert "the rule type slot exists" ruleTypeButtonPresent true
  qp_assert "the rule type trigger fits a full preset name" ruleTypeTriggerWidth 200
  qp_assert "the preset list matches its trigger width" ruleMenuMatchesTrigger true
  qp_assert "the rule type list is the shared Dropdown" dropdownSharedOpen true
  qp_assert "the rule type list exposes all rule types" dropdownEntryCount 10
  qp_assert "choosing a rule type applies it" dropdownSelectionApplied true
  qp_assert "the sort list is the shared Dropdown" sortDropdownShared true
  qp_assert "choosing a sort order applies it" sortApplied true
  qp_assert "the sort list is complete" sortEntries 6
  qp_assert "three rules were added" ruleRowsCount 3
  qp_assert "each rule carries the shared drag handle" dragHandlePresent true
  qp_assert "pressing the handle starts a drag" dragEngineActive true
  qp_assert "reduced motion disables neighbour tweens" dragMotionPolicy true
  qp_assert "cancelling restores the original order" dragCancelRestores true
  qp_assert "a pointer drag reorders the rules" dragPointerReordered true
  qp_assert "dragging from an input does not reorder" dragFromInputRefused true

  # Persistence.
  qp_assert "the rule stack is written to preferences" rulesPersisted true
  qp_assert "disabled rules are remembered" rulesPersistDisabled true
  qp_assert "Cancel is the universal close action" cancelButtonPresent true
  qp_assert "Cancel closes the dialog" cancelCloses true
  qp_assert "reopening restores every rule" rulesRestoredCount 3
  qp_assert "reopening restores rule order" rulesRestoredOrder "prefix,suffix,suffix"
  qp_assert "reopening restores enabled state" rulesRestoredEnabled true
  qp_assert "reopening restores rule parameters" rulesRestoredText "A_"

  # F2 and eligibility.
  qp_assert "F2 opens Bulk Rename for multiple files" f2MultipleFilesBulk true
  qp_assert "F2 refuses a mixed file/folder selection" f2MixedNoBulk true
  qp_assert "F2 keeps the inline rename for one file" f2SingleInline true
  qp_assert "F2 renames a read-only file in a writable folder" f2ReadOnlyIgnored true
  qp_assert "an all-ineligible selection keeps the toolbar action visible" ineligibleToolbarPresent true
  qp_assert "an all-ineligible selection disables the toolbar action" ineligibleToolbarDisabled true
  qp_assert "an all-ineligible selection has no bulk surface" ineligibleSurface true
  qp_assert "the entry point refuses an all-ineligible batch" ineligibleOpenRefused true
  qp_assert "F2 opens Bulk Rename for multiple folders" f2MultipleFoldersBulk true
  qp_assert "an unmodifiable directory is reported non-writable" deniedDirWritableFalse true
  qp_assert "Root Mode stays disabled" deniedRootModeOff true
  qp_assert "an unmodifiable directory disables the toolbar action" deniedToolbarDisabled true
  qp_assert "an unmodifiable directory is ineligible" deniedIneligible true
  qp_assert "an unmodifiable directory refuses to open the dialog" deniedOpenRefused true

  # Resize and visual capture.
  qp_assert "the rule type trigger paints its value text" ruleTypeLabelShown true
  qp_assert "the dialog fits a 1000x700 window" resizeCardFits true
  qp_assert "rules, preview and footer do not overlap" layoutNoOverlap true
  qp_assert "Add rule keeps the shared plus glyph" addRuleIcon true
  qp_assert "Add rule keeps its label" addRuleLabel "Add rule"
  qp_assert "the long rule stack scrolls in place" rulesScrollShown true
  qp_assert "the rule viewport stays at four rows" rulesViewportCapped true
  qp_assert "the preview exposes the shared scrollbar" previewScrollShared true
  qp_assert "the preview keeps a usable height with many rules" previewMinHeight true
  qp_assert "many rules never overlap the preview" manyRulesNoOverlap true
  qp_assert "the footer stays inside the card with many rules" footerInsideCard true
  qp_assert "the dialog fits a 900x650 window" resizeSmallCardFits true

  # Rendered delegate content and geometry, not merely a model count: a row
  # that carries the right number of entries but paints nothing is exactly the
  # regression these assertions exist for.
  qp_assert "the preview row resolves its original name" previewRowNameText alpha.txt
  qp_assert "the preview name text has real geometry" previewRowNameGeometry true
  qp_assert "the preview row resolves a proposed name and width" previewRowProposed true
  qp_assert "the preview row paints its inclusion box" previewRowInclude true
  qp_assert "no preview row delegate owns a tooltip" previewRowNoToolTip true
  qp_assert "the original-name heading keeps its label" previewHeadingText "Original name"
  qp_assert "the original-name heading has real geometry" previewHeadingGeometry true
  qp_assert "the preview bar drives the preview list" previewBarOwnsList true
  qp_assert "a preview hint anchors on the pointer" tipCursorAnchor fileManagerBulkRenameTipAnchor
  qp_assert "a preview hint opens above the pointer" tipSideAbove top
  qp_assert "the preview hint anchor sits at the pointer" tipCursorPosition true
  qp_assert "the rules bar drives the rules list" rulesBarOwnsList true
  qp_assert "the sort popup unfolds upward" sortPanelOpensUp true
  qp_assert "the preview list reserves its own scrollbar gutter" previewGutter true
  qp_assert "the rules list reserves its own scrollbar gutter" rulesGutter true
  qp_assert "the rule type control is a live child of the rule row" ruleTypeInRow true
  qp_assert "the rule type control carries its label" ruleTypeValueText "Add prefix"
  qp_assert "the rule row is tall enough to breathe" ruleRowHeight 46
  qp_assert "the rule row centers its control strip" ruleRowCentered true
  qp_assert "no rule row owns a tooltip" ruleRowNoToolTip true
  qp_assert "every rule chip explains itself" ruleToggleHints \
    "Use Regex in Find field|Case sensitive|Replace every occurrence"
  qp_assert "locked preview rows use the block cursor" lockedRowCursor true
  qp_assert "writable preview rows keep the arrow" openRowCursor true
  qp_assert "the sort trigger fits a full label" sortTriggerWidth 240
  qp_assert "the sort panel stays anchored across a resize" sortPanelFollowsResize true
  qp_assert "the preview keeps its floor in a short window" previewKeepsFloor true
  qp_assert "the sort chevron points up, the way its list opens" sortChevronClosed true
  qp_assert "the sort chevron points down while expanded" sortChevronOpen true
  qp_assert "the sort popup matches its trigger width" sortPanelMatchesTrigger true
  qp_assert "the busy glyph sits before the preview filter" previewSpinnerPresent true
  qp_assert "the old preview status text is gone" previewStatusTextGone true
  qp_assert "clicking empty space clears field focus" emptyClickDefocuses true

  # Folder-mode title: opening without a selection names the current folder.
  qp_assert "the no-selection workflow uses folder mode" bulkFolderMode true
  qp_assert "the folder title names the current directory" bulkFolderTitleContext "$(basename "$DIR")"
  qp_assert "the folder context is accented too" bulkFolderTitleAccent true
  qp_assert_contains "the folder title uses the required format" bulkFolderTitleText "Bulk Rename ("
  qp_assert "the folder workflow exposes the scope selector" bulkFolderScopeShown true
  qp_assert "the scope choice lives opposite the title" bulkScopeInHeading true
  qp_assert "the scope buttons are labelled without a caption" bulkScopeLabels "Files,Folders,Both"
  qp_assert "the scope caption row is gone" bulkScopeNoCaption true
  qp_assert "the preview is inert while no rule exists" previewIdleWithoutRules true
  qp_assert "the preview returns when a rule exists" previewLiveWithRules true
  qp_assert "F2 with no selection opens the folder batch" f2FolderBulk true
  qp_assert "the refinement probe completed" bulkDone true
fi

t_summary
