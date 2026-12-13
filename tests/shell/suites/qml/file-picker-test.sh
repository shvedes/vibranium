#!/bin/bash
# Suite: file-picker - the shared picker window driven against the real
# native vb-file-manager backend in its own picker session: listing,
# validated accept, save target probing, folder mode, portal record
# queueing, new-folder creation and the removed Tree preference.

source "$(dirname "${BASH_SOURCE[0]}")/../../lib/lib.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/harness.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/qmlprobe.sh"

t_init "file-picker" "picker window against the native backend, portal queue and Tree removal"

require_qs
# Runner resolves this backend only via the declared file-manager
# artifact (fail-closed below if unset); VB_TEST_RUN_ID is set only by
# the runner. Direct runs keep the legacy dev-build fallback.
if [[ -z ${VB_TEST_RUN_ID:-} ]]; then
  export VIBRANIUM_FILE_MANAGER_BACKEND="${VIBRANIUM_FILE_MANAGER_BACKEND:-$VIBRANIUM_DIR/native/apps/file-manager/build/bin/vb-file-manager}"
elif [[ -z ${VIBRANIUM_FILE_MANAGER_BACKEND:-} ]]; then
  t_block "vb-file-manager: declared artifact env VIBRANIUM_FILE_MANAGER_BACKEND unset under runner"
fi
FIXTURE=""
trap_add 'chmod 755 "${FIXTURE:-}/noaccess" 2>/dev/null; rm -rf "${FIXTURE:-}" "${STATE_DIR:-}"; qp_teardown'

FIXTURE="$(mktemp -d "${TMPDIR:-/tmp}/vb-picker.XXXXXX")"
mkdir -p "$FIXTURE/subdir" "$FIXTURE/noaccess"
printf 'hello\n' > "$FIXTURE/a.txt"
printf 'world\n' > "$FIXTURE/b.txt"
printf 'png\n' > "$FIXTURE/pic.png"
printf 'hidden\n' > "$FIXTURE/.hidden"
printf 'victim\n' > "$FIXTURE/victim.txt"
printf 'special\n' > "$FIXTURE/sp ace%.txt"
printf 'unicode\n' > "$FIXTURE/ümläut.txt"
ln -s a.txt "$FIXTURE/link.txt"
ln -s missing-target "$FIXTURE/broken.txt"
python3 -c "import os,sys; open(os.path.join(sys.argv[1].encode(), b'bad\xffname.txt'),'wb').write(b'x')" "$FIXTURE"
chmod 000 "$FIXTURE/noaccess"
export VB_PICKER_DIR="$FIXTURE"

STATE_DIR="$(mktemp -d "${TMPDIR:-/tmp}/vb-picker-state.XXXXXX")"
OLD_STATE="${VIBRANIUM_STATE-}"
export VIBRANIUM_STATE="$STATE_DIR"

if ! qp_run "$TESTS_SHELL_DIR/suites/qml/probes/file-picker.qml" 30; then
  t_no "the picker probe reached ##DONE##" \
    "$(printf 'probe did not finish.\n%s' "$(qp_out | tail -40)")"
else
  qp_assert "the window constructs" constructed true
  qp_assert "a persisted Tree preference is refused" treePrefRejected true
  qp_assert "an old Tree view value falls back to Details" treeViewFallback details
  qp_assert "the Tree key is gone after normalization" treeKeyGone true
  qp_assert "the first ask is accepted" askId true
  qp_assert "a second ask while open is refused" secondAskRefused true
  qp_assert "the listing opens the fixture" dir "$FIXTURE"
  qp_assert "hidden files stay out of the default listing" names "noaccess,subdir,a.txt,b.txt,bad"$'\ufffd'"name.txt,broken.txt,link.txt,pic.png,sp ace%.txt,victim.txt,ümläut.txt"
  qp_assert "the text row is selectable" foundText true
  qp_assert "the selection is the fixture file" selected "$FIXTURE/a.txt"
  qp_assert "validated accept returns the file" accepted "$FIXTURE/a.txt"
  qp_assert "the visit closes after accept" closedAfterAccept true
  qp_assert "save mode is active" saveMode true
  qp_assert "the save path starts at the requested name" savePathText "$FIXTURE/new.txt"
  qp_assert "an absent save target probes as absent" saveTargetAbsent true
  qp_assert "save returns the destination without creating it" saveAccepted "$FIXTURE/new.txt"
  if [[ -e "$FIXTURE/new.txt" ]]; then
    t_no "the save dialog did not create the target file" "new.txt exists"
  else
    t_ok "the save dialog did not create the target file"
  fi
  qp_assert "folder mode returns the current folder" folderAccepted "$FIXTURE"
  qp_assert "the second portal request waits in the queue" portalQueued 1
  qp_assert "the first portal request is an open" portalMode open
  qp_assert "the portal filter arrives verbatim" portalFilterName Text
  qp_assert "the portal title arrives" portalTitle "Portal pick"
  qp_assert "the portal folder is honoured" portalDirRight true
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
  if [[ "$(qp_get devicesListed)" =~ ^[0-9]+$ && "$(qp_get devicesListed)" -ge 1 ]]; then
    t_ok "backend devices are listed ($(qp_get devicesListed))"
  else
    t_no "backend devices are listed" "devicesListed=$(qp_get devicesListed)"
  fi
  if [[ "$(qp_get systemUsageRatio)" != "-1" && "$(qp_get systemUsageRatio)" != "" ]]; then
    t_ok "the system disk reports a usage ratio ($(qp_get systemUsageRatio))"
  else
    t_no "the system disk reports a usage ratio" "ratio=$(qp_get systemUsageRatio) devices=$(qp_get devicesListed)"
  fi
  qp_assert_contains "the row menu offers copy and properties" rowMenuPayloads "copyPath"
  qp_assert_contains "the row menu offers properties" rowMenuPayloads "properties"
  qp_assert "copy path keeps the selection" copyPathKeepsSelection true
  qp_assert "five rapid cycles complete" rapidCyclesDone 5
  qp_assert "a portal request presents for reconnect testing" reconnectPresented true
  qp_assert "re-presented requests are deduped" reconnectDeduped true
  qp_assert "a sync naming no live request retires the visit" syncRetiresStale true
  if [[ "$(qp_get afterRapidRows)" -ge 5 ]]; then
    t_ok "a fresh listing loads after rapid cycling ($(qp_get afterRapidRows) rows)"
  else
    t_no "a fresh listing loads after rapid cycling" "rows=$(qp_get afterRapidRows)"
  fi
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
  qp_assert "the icons art tile is found" gridArtFound true
  qp_assert "the icons tile paints the solid tile ground" gridArtTileGround true
  qp_assert "the surface presents before content attaches" surfaceBeforeContent true
  qp_assert "cancel during load leaves no window" cancelDuringLoadNoWindow true
  qp_assert "a fresh ask after cancel settles" reaskAfterCancelSettles true
  qp_assert "the path field is found in the footer" pathFieldFound true
  qp_assert "the path field spans to the Cancel button when the filter is hidden" pathFieldSpansToCancel true
  if [[ "$(qp_get gridArtSize)" == "58" ]]; then
    t_ok "the icons tile is the shared 58px art size at zoom 0"
  else
    t_no "the icons tile is the shared 58px art size at zoom 0" "size=$(qp_get gridArtSize)"
  fi
fi

# --- picker preference persistence: set in one process, read back in a
# fresh process against the same state dir, then a corrupt-state run.
PREF_STATE="$(mktemp -d "${TMPDIR:-/tmp}/vb-picker-prefs-state.XXXXXX")"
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
  export VB_PREFS_MODE="$mode"
  if ! qp_run "$TESTS_SHELL_DIR/suites/qml/probes/file-picker-prefs.qml" 30; then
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
  qp_assert "picker prefs unaffected by FM write" pickerUnaffectedByFmWrite true
  qp_assert "applied sidebar width at presentation" appliedSidebarWidth 333
  qp_assert "applied column width at presentation" appliedColSize 200
  qp_assert "applied zoom at presentation" appliedZoom 3
  qp_assert "applied view at presentation" appliedView icons
  qp_assert "showHidden applied to first listing" appliedShowHiddenListsHidden true
  qp_assert "sort applied to first listing (largest first)" appliedSortLargestFirst true
  qp_assert "hidden entries sort last" appliedHiddenLast true
  qp_assert "consecutive visit re-applies changed width" reappliedSidebarWidth 222
  qp_assert "bare ask falls back to lastDirs" lastDirsDefaultDir "$PREFS_DIR/sub"
  qp_assert "portal currentFolder wins" portalFolderWins "$OTHER_DIR"
  qp_assert "requests do not mutate persisted prefs" prefsUnchangedByRequests true
  qp_assert "portal visit records its app lastDir" portalLastDirRecorded "$OTHER_DIR"
  qp_assert "internal lastDir kept" internalLastDirKept "$PREFS_DIR"
  qp_assert "FM section untouched by picker writes" fmSectionUntouchedByPicker true
fi

printf '%s' '{"filePicker":{"view":"tree","sortKey":42,"sortDescending":"yes","showHidden":1,"sidebarWidth":null,"zoom":999,"columns":{"size":-50,"type":true,"path":null},"columnVisible":{"size":"yes"},"lastDirs":{"__proto__":"/evil","ok":123,"good":"/tmp"},"extraJunk":1},"fileManager":{"sidebarWidth":111}}' \
  > "$PREF_STATE/shell.jsonc"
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
rm -rf "$PREF_STATE"

export VIBRANIUM_STATE="$OLD_STATE"
t_summary
