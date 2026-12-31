#!/bin/bash
_HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [[ -z ${VB_REPO_ROOT:-} ]]; then
  VB_REPO_ROOT="$(cd "$_HERE"/../../../../.. && pwd)"
  export VB_REPO_ROOT
fi
# Suite: qml/file-picker-window - port of qml/file-picker to the
# standalone portal window ( section 4;
# section 4). The staged bundle
# FilePickerWindow.qml from the file-picker-portal artifact is driven
# against the real native vb-app-file-manager backend through the real staged
# PickerService: listing, folder/save modes, portal queueing and filter
# arrival/preselection, the QVariantList sequence seam, validated accept,
# overwrite arming, deleted-selection rejection, menus/devices, rapid
# cycling, view parity geometry, and PickerService preference persistence
# across processes (file-picker.json, seeded/corrupt normalization).
#
# Harness shape, and why not PickerHost: PickerHost.qml needs the C++
# vbPicker context property (PickerBridge facts, present/dismiss wiring,
# clipboard) and a VbAppWindow toplevel. No plain QML runner can inject a
# C++ context property - qs, qml6 and the host test driver all load QML
# without one, and the hooks binary only speaks D-Bus/test-driver select
# calls (that lane is cli/portal-impl). FilePickerWindow.qml itself never
# reads vbPicker: every service access goes through the injected `_svc`
# (its comment names direct probe instantiation as a supported shape).
# So the probe loads the staged window by file URL and drives its own
# service instance (win._svc == the staged PickerService, bridge null):
# present/queue/finish/dismiss/prefs are the production code paths a
# hand-written stub would have to reimplement - and a stub would mask the
# exact defect class this suite exists to pin (QVariantList sequences
# crossing the portal seam, fixed by PickerService._asArray; the probe
# passes array-like sequences through present to prove it). The backend
# stays real: FilePickerBackend spawns vb-app-file-manager resolved from the
# declared file-manager artifact env. Vibranium.Host (VbFileView) and the
# Common tiers resolve through the standard qp_run import path, exactly as
# every other qs qml suite; the window/service files under test come from
# the staged artifact copy, never the source tree.

source "$VB_REPO_ROOT/tests/shell/lib/lib.sh"
source "$VB_REPO_ROOT/tests/shell/lib/harness.sh"
source "$VB_REPO_ROOT/tests/shell/lib/qmlprobe.sh"

t_init "file-picker-window" "standalone portal picker window against the native backend, portal queue and PickerService prefs"

require_qs
require_tools python3

# --- artifact resolution -------------------------------------------------
# Runner: staged QML root only via the declared file-picker-portal
# artifact (fail-closed if unset); the backend only via the declared
# file-manager artifact env. Direct runs keep the legacy dev-build
# fallbacks next to each component.
if [[ -z ${VB_TEST_RUN_ID:-} ]]; then
  PORTAL_ROOT="${VB_TEST_ARTIFACT_FILE_PICKER_PORTAL:-$VIBRANIUM_DIR/src/tools/file-picker-portal/build}"
  export VIBRANIUM_FILE_MANAGER_BACKEND="${VIBRANIUM_FILE_MANAGER_BACKEND:-$VIBRANIUM_DIR/src/apps/file-manager/build/bin/vb-app-file-manager}"
else
  PORTAL_ROOT="${VB_TEST_ARTIFACT_FILE_PICKER_PORTAL:-}"
  if [[ -z "$PORTAL_ROOT" ]]; then
    t_block "file-picker-portal: declared artifact env VB_TEST_ARTIFACT_FILE_PICKER_PORTAL unset under runner"
  fi
  if [[ -z ${VIBRANIUM_FILE_MANAGER_BACKEND:-} ]]; then
    t_block "vb-app-file-manager: declared artifact env VIBRANIUM_FILE_MANAGER_BACKEND unset under runner"
  fi
fi
PORTAL_QML_DIR="$PORTAL_ROOT/qml"
t_file "the staged portal window ships in the artifact" "$PORTAL_QML_DIR/FilePickerWindow.qml"
t_file "the staged portal service ships in the artifact" "$PORTAL_QML_DIR/PickerService.qml"
t_file "the native backend binary is prepared" "${VIBRANIUM_FILE_MANAGER_BACKEND:-}"
t_ok "portal artifacts are prepared" "root=$PORTAL_ROOT backend=${VIBRANIUM_FILE_MANAGER_BACKEND:-}"

FIXTURE=""
trap_add 'chmod 755 "${FIXTURE:-}/noaccess" 2>/dev/null; rm -rf "${FIXTURE:-}" "${STATE_DIR:-}" "${PREF_STATE:-}"; qp_teardown'

FIXTURE="$(mktemp -d "${TMPDIR:-/tmp}/vb-picker-window.XXXXXX")"
mkdir -p "$FIXTURE/subdir" "$FIXTURE/noaccess"
# Enough child folders in subdir for the path dropdown to overflow and scroll.
mkdir -p "$FIXTURE/subdir/d01" "$FIXTURE/subdir/d02" "$FIXTURE/subdir/d03" \
  "$FIXTURE/subdir/d04" "$FIXTURE/subdir/d05" "$FIXTURE/subdir/d06" \
  "$FIXTURE/subdir/d07" "$FIXTURE/subdir/d08" "$FIXTURE/subdir/d09" \
  "$FIXTURE/subdir/d10" "$FIXTURE/subdir/d11" "$FIXTURE/subdir/d12"
mkdir -p "$FIXTURE/delete-dir/nested"
printf 'nested\n' > "$FIXTURE/delete-dir/nested/child.txt"
printf 'hello\n' > "$FIXTURE/a.txt"
printf 'world\n' > "$FIXTURE/b.txt"
printf 'png\n' > "$FIXTURE/pic.png"
printf 'hidden\n' > "$FIXTURE/.hidden"
printf 'victim\n' > "$FIXTURE/victim.txt"
printf 'delete me\n' > "$FIXTURE/delete-me.txt"
printf 'trash me\n' > "$FIXTURE/trash-me.txt"
printf 'special\n' > "$FIXTURE/sp ace%.txt"
printf 'unicode\n' > "$FIXTURE/ümläut.txt"
ln -s a.txt "$FIXTURE/link.txt"
ln -s missing-target "$FIXTURE/broken.txt"
python3 -c "import os,sys; open(os.path.join(sys.argv[1].encode(), b'bad\xffname.txt'),'wb').write(b'x')" "$FIXTURE"
chmod 000 "$FIXTURE/noaccess"
export VB_PICKER_DIR="$FIXTURE"
export VB_PICKER_WINDOW_URL="file://$PORTAL_QML_DIR/FilePickerWindow.qml"
export VB_PICKER_PREFS_MODE=""

STATE_DIR="$(mktemp -d "${TMPDIR:-/tmp}/vb-picker-window-state.XXXXXX")"
OLD_STATE="${VIBRANIUM_STATE-}"
export VIBRANIUM_STATE="$STATE_DIR"
# Keep the backend Trash away from the real user Trash.
export XDG_DATA_HOME="$STATE_DIR/data"

PROBE="$TESTS_SHELL_DIR/fixtures/qml/probes/file-picker-window.qml"

if ! qp_run "$PROBE" 60; then
  t_no "the portal picker window probe reached ##DONE##" \
    "$(printf 'probe did not finish.\n%s' "$(qp_out | tail -40)")"
else
  t_eq "the probe itself did not error" "" "$(qp_get probe.error)"
  qp_assert "the window constructs" constructed true
  qp_assert "a persisted Tree preference is refused" treePrefRejected true
  qp_assert "an old Tree view value falls back to Details" treeViewFallback details
  qp_assert "the Tree key is gone after normalization" treeKeyGone true
  qp_assert "the first present is accepted" firstPresentReturns true
  qp_assert "the listing opens the fixture" dir "$FIXTURE"
  qp_assert "the portal title arrives" portalTitleArrives "Probe pick"
  qp_assert "the portal mode arrives" portalModeArrives open
  qp_assert "hidden files stay out of the default listing" names "delete-dir,noaccess,subdir,a.txt,b.txt,bad"$'\ufffd'"name.txt,broken.txt,delete-me.txt,link.txt,pic.png,sp ace%.txt,trash-me.txt,victim.txt,ümläut.txt"
  qp_assert "the text row is selectable" foundText true
  qp_assert "the selection is the fixture file" selected "$FIXTURE/a.txt"
  qp_assert "the footer shows only the selected file name" footerPathName "a.txt"
  qp_assert "validated accept returns the file" accepted "$FIXTURE/a.txt"
  qp_assert "the visit closes after accept" closedAfterAccept true
  qp_assert "settlement response is success" settledResponse 0
  qp_assert "settlement carries the portal id" settledPortalId 101
  qp_assert "settlement paths are the accepted file" settledPaths "$FIXTURE/a.txt"
  qp_assert "save mode is active" saveMode true
  qp_assert "the save field shows only the file name" savePathText "new.txt"
  qp_assert "an absent save target probes as absent" saveTargetAbsent true
  qp_assert "save returns the destination without creating it" saveAccepted "$FIXTURE/new.txt"
  if [[ -e "$FIXTURE/new.txt" ]]; then
    t_no "the save dialog did not create the target file" "new.txt exists"
  else
    t_ok "the save dialog did not create the target file"
  fi
  qp_assert "folder mode lists folders only" folderRowsAllDirs true
  qp_assert "folder mode is active" folderMode true
  qp_assert "folder mode returns the current folder" folderAccepted "$FIXTURE"
  qp_assert "the second portal request waits in the queue" portalQueued 1
  qp_assert "the first portal request is an open" portalMode open
  qp_assert "the portal filter arrives verbatim" portalFilterName Text
  qp_assert "the portal title arrives" portalTitle "Portal pick"
  qp_assert "the portal folder is honoured" portalDirRight true
  qp_assert "the portal filter applies to the listing" portalFilterTxtOnly true
  t_note "portal *.txt filter listing rows: $(qp_get portalFilterRows)"
  qp_assert "dismissing presents the queued save" portalNextMode save
  qp_assert "the queued save keeps its name" portalNextName portal.txt
  qp_assert "the queue drains after presentation" queueDrained true
  qp_assert "a created folder is entered" newFolderDir "$FIXTURE/made-by-probe"
  qp_assert "the non-UTF-8 name is listed" nonUtf8Listed true
  qp_assert "space/percent/unicode names are listed" specialListed true
  qp_assert "the broken symlink is listed" brokenListed true
  qp_assert "the broken symlink is selectable" brokenSelectable true
  qp_assert "the broken symlink path is accepted" brokenAccepted "$FIXTURE/broken.txt"
  qp_assert "an existing save target is detected" overwriteTargetExists true
  qp_assert "overwrite needs a second press" overwriteArmed true
  qp_assert "the confirmed overwrite returns the target" overwriteAccepted "$FIXTURE/a.txt"
  if [[ "$(qp_get victimDeleteOk)" == "true" ]]; then
    qp_assert "a deleted selection is not accepted" victimAccepted false
    if [[ "$(qp_get victimStillOpen)" == "true" && "$(qp_get victimNotice)" == "true" ]]; then
      t_ok "a deleted selection keeps the dialog open with a notice"
    else
      t_no "a deleted selection keeps the dialog open with a notice" \
        "stillOpen=$(qp_get victimStillOpen) notice=$(qp_get victimNotice)"
    fi
  else
    # Distinct behaviour: the delete request itself did not succeed,
    # so the selected file still exists and accepting it is the
    # validated existing-path outcome - not the deleted-selection
    # rejection above, and not a masked form of it.
    qp_assert "a selection whose delete failed is accepted as the existing file" \
      victimAcceptedAfterDeleteFailure true
    t_note "the backend delete of the selected victim did not succeed this run (victimDeleteOk=$(qp_get victimDeleteOk)); the deleted-selection rejection is therefore not exercised by this run"
  fi
  # A mode-000 directory is only an access restriction for a
  # non-privileged effective uid: root (CAP_DAC_OVERRIDE) lists it
  # successfully, which would make these assertions meaningless
  # rather than failed. Skip explicitly under root instead.
  if [[ "$(id -u)" == "0" ]]; then
    t_skip "an unreadable folder reports an error" "running as root: DAC override lists a mode-000 directory, so the fixture does not represent the restriction"
    t_skip "an unreadable folder keeps its path" "running as root: DAC override lists a mode-000 directory, so the fixture does not represent the restriction"
  else
    qp_assert "an unreadable folder reports an error" noaccessErrorShown true
    qp_assert "an unreadable folder keeps its path" noaccessDirKept true
  fi
  qp_assert "the empty menu creates folders" emptyMenuHasMkdir true
  qp_assert "the mkdir menu entry opens the dialog" mkdirViaMenuOpens true
  qp_assert "the footer is blank when nothing is selected" footerBlankWhenNothingSelected true
  qp_assert "the path dropdown matches the path field color" pathPopupMatchesField true
  qp_assert "the path dropdown list is scrollable" pathSuggestOverflow true
  qp_assert "the path dropdown exposes its wheel surfaces" pathWheelHandlersFound true
  qp_assert "wheel over a suggestion scrolls the dropdown" pathWheelScrollsList true
  qp_assert "the dropdown consumes the wheel event" pathWheelAccepted true
  qp_assert "wheel up clamps at the top of the dropdown" pathWheelUpClampsTop true
  qp_assert "the path scrim blocks wheel events" pathScrimBlocksWheel true
  if [[ "$(qp_get devicesListed)" =~ ^[0-9]+$ && "$(qp_get devicesListed)" -ge 1 ]]; then
    t_ok "backend devices are listed ($(qp_get devicesListed))"
  else
    t_no "backend devices are listed" "devicesListed=$(qp_get devicesListed)"
  fi
  qp_assert "Places includes Home" placesHaveHome true
  qp_assert "Places has no File System row" placesHaveFileSystem false
  qp_assert "Networks header carries the add action" networksAddAction true
  qp_assert "Networks header has a click target" networksAddTarget true
  qp_assert "fixed devices use the reorder column" deviceColumnReorderable true
  qp_assert "device rows are reorderable" deviceRowReorderable true
  qp_assert "a fixed disk menu offers Hide from sidebar" deviceHideEntry true
  qp_assert "hiding a fixed disk removes its row" deviceHideHidesRow true
  qp_assert "unhiding a fixed disk restores its row" deviceUnhideRestoresRow true
  qp_assert "the Disks header offers a hidden-disk toggle" deviceHeaderHiddenToggle true
  if [[ "$(qp_get systemUsageRatio)" != "-1" && "$(qp_get systemUsageRatio)" != "" ]]; then
    t_ok "the system disk reports a usage ratio ($(qp_get systemUsageRatio))"
  else
    t_no "the system disk reports a usage ratio" "ratio=$(qp_get systemUsageRatio) devices=$(qp_get devicesListed)"
  fi
  qp_assert_contains "the row menu offers copy and properties" rowMenuPayloads "copyPath"
  qp_assert_contains "the row menu offers properties" rowMenuPayloads "properties"
  qp_assert "copy path keeps the selection" copyPathKeepsSelection true
  qp_assert "the delete fixture is listed" deleteFixtureListed true
  qp_assert "the row menu offers Move to Trash" rowMenuHasTrash true
  qp_assert "the row menu offers Delete Permanently" rowMenuHasDelete true
  qp_assert "Delete Permanently asks for confirmation" deleteDialogOpens true
  qp_assert "the delete dialog starts its reveal animation" deleteDialogAnimatesIn true
  qp_assert "the delete dialog finishes its reveal" deleteCardRevealed true
  qp_assert "Escape cancels permanent delete" deleteDialogCancels true
  qp_assert "confirming permanent delete closes the dialog" deleteDialogCloses true
  qp_assert "permanent delete removes the file" filePermanentDeleted true
  qp_assert "permanent delete shows a notice" permanentDeleteNotice true
  qp_assert "permanent delete clears the selection" permanentDeleteClearsSelection true
  qp_assert "the folder is listed before trashing" deleteDirListed true
  qp_assert "the Delete key is handled" deleteKeyHandled true
  qp_assert "the Delete key moves the folder to the Trash" folderTrashed true
  qp_assert "moving to Trash shows a notice" trashNotice true
  if [[ ! -e "$FIXTURE/delete-me.txt" && ! -e "$FIXTURE/delete-dir" ]]; then
    t_ok "the deleted file and folder are gone from disk"
  else
    t_no "the deleted file and folder are gone from disk" \
      "delete-me.txt exists=$(test -e "$FIXTURE/delete-me.txt" && echo yes || echo no) delete-dir exists=$(test -e "$FIXTURE/delete-dir" && echo yes || echo no)"
  fi
  if [[ -f "$XDG_DATA_HOME/Trash/info/delete-dir.trashinfo" ]]; then
    t_ok "the trashed folder has a Trash record"
  else
    t_no "the trashed folder has a Trash record" "$XDG_DATA_HOME/Trash/info/delete-dir.trashinfo missing"
  fi
  qp_assert "five rapid cycles complete" rapidCyclesDone 5
  if [[ "$(qp_get afterRapidRows)" =~ ^[0-9]+$ && "$(qp_get afterRapidRows)" -ge 5 ]]; then
    t_ok "a fresh listing loads after rapid cycling ($(qp_get afterRapidRows) rows)"
  else
    t_no "a fresh listing loads after rapid cycling" "rows=$(qp_get afterRapidRows)"
  fi
  qp_assert "a portal request presents for the stale-dismiss seam" stalePresented true
  qp_assert "a stale dismissIf is inert" staleDismissInert true
  qp_assert "dismissIf for the live id settles" dismissIfCurrentSettles true
  qp_assert "sequence filters arrive as two filters" seqFilterCount 2
  qp_assert "sequence currentFilterIndex preselects the second filter" seqFilterPreselect Images
  qp_assert "the window filter index follows preselection" seqWinFilterIndex 1
  qp_assert "the active filter is the preselected one" seqActiveFilterName Images
  qp_assert "sequence choices arrive with their options" seqChoicesArrive true
  qp_assert "the preselected filter applies to the listing" seqFilterApplied true
  t_note "preselected *.png filter listing rows: $(qp_get seqFilterRows)"
  qp_assert "cancel during load clears the visit" cancelDuringLoadCleared true
  qp_assert "a fresh present after cancel settles" reaskAfterCancelSettles true
  qp_assert "Ctrl+2 is accepted" ctrl2Accepted true
  qp_assert "Ctrl+2 enters the shared pending view" ctrl2Pending list
  qp_assert "Ctrl+2 switches to List" ctrl2List true
  qp_assert "the list column width is in the shared range" listColumnWidthRange true
  qp_assert "list flow orders down the column" listFlowOrder true
  qp_assert "list rows per column is positive" listRowsPerColumnPositive true
  qp_assert "list hit-testing maps the cell centre to its index" listRowIndexAtCenter true
  qp_assert "Down steps one entry in list" listStepDown true
  qp_assert "Right steps a whole column in list" listStepRight true
  qp_assert "rubber band selects down the list column" listRubberSelects true
  qp_assert "Ctrl+3 switches to Details" ctrl3Details true
  qp_assert "Ctrl+1 switches to Icons" ctrl1Icons true
  qp_assert "the toolbar cycle uses the same pending view" toolbarCyclePending list
  qp_assert "the Size column header is shown" sizeHeaderShown true
  qp_assert "the columns menu is found" columnsMenuFound true
  qp_assert "the columns menu opens at its invocation point" columnsMenuAtPoint true
  qp_assert "the columns menu is not pinned top-left" columnsMenuNotTopLeft true
  qp_assert "the columns menu clamps inside at the far corner" columnsMenuClampedInside true
  qp_assert "the filter button is found" filterFieldFound true
  qp_assert "the filter button carries the full name" filterButtonFullName true
  qp_assert "the filter button fits its label" filterButtonFitsLabel true
  qp_assert "the filter menu is at least its button" filterMenuAtLeastButton true
  qp_assert "the filter menu fits its widest entry" filterMenuFitsWidest true
  qp_assert "the filter menu is not left-pinned" filterMenuNotLeftPinned true
  qp_assert "the filter tip is suppressed while open" filterTipSuppressed true
  t_note "filter menu open state at tip check: $(qp_get filterMenuOpenState) tipFound=$(qp_get filterTipFound) windowNull=$(qp_get filterTipWindowNull) sceneIsContent=$(qp_get filterTipSceneIsContent)"
  qp_assert "the icons art tile is found" gridArtFound true
  qp_assert "the icons tile paints the solid tile ground" gridArtTileGround true
  qp_assert "the path field is found in the footer" pathFieldFound true
  qp_assert "the path field spans to the Cancel button when the filter is hidden" pathFieldSpansToCancel true
  if [[ "$(qp_get gridArtSize)" == "58" ]]; then
    t_ok "the icons tile is the shared 58px art size at zoom 0"
  else
    t_no "the icons tile is the shared 58px art size at zoom 0" "size=$(qp_get gridArtSize)"
  fi
fi

# --- PickerService preference persistence: set in one process, read back
# in a fresh process against the same state dir, then a corrupt-state run.
# The portal service owns $VIBRANIUM_STATE/file-picker.json outright;
# shell.jsonc's fileManager section is read for saved networks only and
# must never move picker prefs (seeded below in the check/corrupt runs).
PREF_STATE="$(mktemp -d "${TMPDIR:-/tmp}/vb-picker-window-prefs-state.XXXXXX")"
PREFS_DIR="$FIXTURE/prefs"
OTHER_DIR="$FIXTURE/other"
mkdir -p "$PREFS_DIR/sub" "$OTHER_DIR"
python3 - "$PREFS_DIR" <<'EOF'
import os, sys
d = sys.argv[1]
for name, size in [("a.txt", 3000), ("b.txt", 100), (".hidden", 50)]:
    with open(os.path.join(d, name), "wb") as fh:
        fh.write(b"x" * size)
EOF
printf 'x\n' > "$OTHER_DIR/x.txt"
export VB_PREFS_DIR="$PREFS_DIR"
export VB_PREFS_OTHER="$OTHER_DIR"
export VIBRANIUM_STATE="$PREF_STATE"

pref_run() {
  local mode="$1"
  export VB_PICKER_PREFS_MODE="$mode"
  if ! qp_run "$PROBE" 30; then
    t_no "the prefs probe ($mode) reached ##DONE##" \
      "$(printf 'probe did not finish.\n%s' "$(qp_out | tail -30)")"
    return 1
  fi
  return 0
}

if pref_run set; then
  t_eq "set: probe ran without throwing" "" "$(qp_get probe.error)"
  qp_assert "set: view accepted" setView true
  qp_assert "set: sidebar width accepted" setSidebarWidth true
  qp_assert "set: zoom null rejected" rejectZoomNull true
  qp_assert "set: bool sidebar width rejected" rejectWidthBool true
  qp_assert "set: bad view rejected" rejectBadView true
  t_note "prefs flush state file head: $(qp_get flushStateText)"
  qp_assert "set: prefs flushed to the state file before DONE" flushPersisted true
fi

# Seed the File Manager-owned section before the check run: the portal
# picker reads it for saved networks only, so sidebarWidth 111 there must
# not move the restored picker value, and picker writes must not touch it.
printf '%s' '{"fileManager":{"sidebarWidth":111}}' > "$PREF_STATE/shell.jsonc"

if pref_run check; then
  t_eq "check: probe ran without throwing" "" "$(qp_get probe.error)"
  qp_assert "restored view" restoredView icons
  qp_assert "restored sort key" restoredSortKey size
  qp_assert "restored sort descending" restoredSortDescending true
  qp_assert "restored show hidden" restoredShowHidden true
  qp_assert "restored hidden last" restoredHiddenLast true
  qp_assert "restored folders first" restoredFoldersFirst false
  qp_assert "restored preview" restoredPreview false
  qp_assert "restored bookmarks open" restoredBookmarksOpen false
  qp_assert "restored sidebar width" restoredSidebarWidth 333
  qp_assert "restored zoom" restoredZoom 3
  qp_assert "restored size column width" restoredColSize 200
  qp_assert "restored type column width" restoredColType 180
  qp_assert "restored type visibility" restoredColVisibleType false
  qp_assert "restored modified visibility" restoredColVisibleModified false
  qp_assert "restored lastDirs probe" restoredLastDirsProbe "$PREFS_DIR/sub"
  qp_assert "picker prefs unaffected by the FM section" pickerUnaffectedByFmWrite true
  qp_assert "applied sidebar width at presentation" appliedSidebarWidth 333
  qp_assert "applied column width at presentation" appliedColSize 200
  qp_assert "applied zoom at presentation" appliedZoom 3
  qp_assert "applied view at presentation" appliedView icons
  qp_assert "showHidden applied to first listing" appliedShowHiddenListsHidden true
  qp_assert "sort applied to first listing (largest first)" appliedSortLargestFirst true
  qp_assert "hidden entries sort last" appliedHiddenLast true
  qp_assert "consecutive visit re-applies changed width" reappliedSidebarWidth 222
  qp_assert "bare portal request falls back to lastDirs" lastDirsDefaultDir "$PREFS_DIR/sub"
  qp_assert "portal currentFolder wins" portalFolderWins "$OTHER_DIR"
  qp_assert "requests do not mutate persisted prefs" prefsUnchangedByRequests true
  qp_assert "portal visit records its app lastDir" portalLastDirRecorded "$OTHER_DIR"
  qp_assert "internal lastDir kept" internalLastDirKept "$PREFS_DIR"
fi

# The picker owns file-picker.json; the FM-owned shell.jsonc must be
# byte-untouched by every picker write above (still exactly the seed),
# while the final picker width (222) landed only in file-picker.json.
t_file_contains "picker writes land in file-picker.json only" '"sidebarWidth":222' "$PREF_STATE/file-picker.json"
if [[ "$(cat "$PREF_STATE/shell.jsonc")" == '{"fileManager":{"sidebarWidth":111}}' ]]; then
  t_ok "the FM section file is untouched by picker writes"
else
  t_no "the FM section file is untouched by picker writes" "shell.jsonc now: $(cat "$PREF_STATE/shell.jsonc" 2>/dev/null)"
fi

printf '%s' '{"view":"tree","sortKey":42,"sortDescending":"yes","showHidden":1,"sidebarWidth":null,"zoom":999,"columns":{"size":-50,"type":true,"path":null},"columnVisible":{"size":"yes"},"lastDirs":{"__proto__":"/evil","ok":123,"good":"/tmp"},"extraJunk":1}' \
  > "$PREF_STATE/file-picker.json"
if pref_run corrupt; then
  t_eq "corrupt: probe ran without throwing" "" "$(qp_get probe.error)"
  qp_assert "corrupt view falls back" corruptView details
  qp_assert "corrupt sort key falls back" corruptSortKey name
  qp_assert "corrupt sort direction falls back" corruptSortDescending false
  qp_assert "corrupt showHidden falls back" corruptShowHidden false
  qp_assert "null sidebar width falls back to default" corruptSidebarWidth 202
  qp_assert "out-of-range zoom clamps" corruptZoom 6
  qp_assert "negative column width clamps" corruptColSize 64
  qp_assert "bool column width falls back" corruptColType 140
  qp_assert "null column width falls back" corruptColPath 220
  qp_assert "non-bool visibility reads false" corruptColVisibleSize false
  qp_assert "missing visibility uses default" corruptColVisibleType true
  qp_assert "lastDirs keeps valid entries" corruptLastDirsGood /tmp
  qp_assert "lastDirs drops __proto__" corruptLastDirsProto absent
  qp_assert "lastDirs drops non-strings" corruptLastDirsNumeric absent
  qp_assert "picker ignores FM section values" independentOfFmSection true
  qp_assert "picker usable on corrupt state" corruptUsable true
fi

export VIBRANIUM_STATE="$OLD_STATE"
t_summary
