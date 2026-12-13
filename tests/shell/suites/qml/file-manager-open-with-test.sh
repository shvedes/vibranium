#!/bin/bash
# Suite: File Manager "Open with" context menu and application picker.
#
# An isolated XDG tree installs a probe application that records its argv, a
# folder-only application, an unrelated application, a NoDisplay entry and
# enough filler entries to scroll the picker. The probe drives the real window:
# the recent group and its ordering, the picker title, inline categories,
# single-click selection, status bar, scrollbar, default-application icon and
# history eviction. A second process proves the history survives a restart.

source "$(dirname "${BASH_SOURCE[0]}")/../../lib/lib.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/harness.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/qmlprobe.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/nativebuild.sh"

t_init "file-manager-open-with" "File Manager Open with cascade, picker and launching"

require_qs
FM_BACKEND="$VIBRANIUM_DIR/native/apps/file-manager"
FIXTURES="$(mktemp -d "${TMPDIR:-/tmp}/vb-fm-openwith.XXXXXX")"
STATE_DIR="$FIXTURES/state"
trap_add 'rm -rf "${FIXTURES:-}"; qp_teardown'

if ! native_build "$FM_BACKEND" "$FIXTURES/build" \
    "$VIBRANIUM_DIR/native/lib/ipc" "$VIBRANIUM_DIR/native/build" \
    >"$FIXTURES/build.log" 2>&1; then
  t_no "the file manager backend builds" "$(tail -20 "$FIXTURES/build.log")"
  t_summary
  exit 1
fi
t_ok "the file manager backend builds" "make BUILD_DIR=$FIXTURES/build"
export VIBRANIUM_FILE_MANAGER_BACKEND="$FIXTURES/build/bin/vb-file-manager"

mkdir -p "$FIXTURES/data/applications" "$FIXTURES/config" "$FIXTURES/out" \
  "$FIXTURES/files/a folder" "$STATE_DIR"
printf '#!/bin/sh\nprintf "%%s\\n" "$@" > "$VB_PROBE_OUT/argv.txt"\n' > "$FIXTURES/out/probe.sh"
chmod +x "$FIXTURES/out/probe.sh"

desktop() {
  local stem="$1" name="$2" mime="$3" extra="${4:-}"
  {
    printf '[Desktop Entry]\nType=Application\n'
    printf 'Name=%s\nExec=%s %%f\nIcon=package-open\n' "$name" "$FIXTURES/out/probe.sh"
    printf 'MimeType=%s;\n' "$mime"
    [[ -n $extra ]] && printf '%s\n' "$extra"
  } > "$FIXTURES/data/applications/$stem.desktop"
}
desktop vb-openwith-probe "VB OpenWith Probe" "text/plain"
desktop vb-openwith-folder "VB OpenWith Folder" "inode/directory"
desktop vb-openwith-unrelated "VB OpenWith Unrelated" "application/x-vb-unrelated"
desktop vb-openwith-hidden "VB OpenWith Hidden" "text/plain" "NoDisplay=true"
for i in $(seq -w 1 24); do
  desktop "vb-openwith-filler-$i" "VB Filler $i" "application/x-vb-filler"
done

cat > "$FIXTURES/config/mimeapps.list" <<'EOF'
[Default Applications]
text/plain=vb-openwith-probe.desktop;

[Added Associations]
text/plain=vb-openwith-probe.desktop;
inode/directory=vb-openwith-folder.desktop;
EOF
ASSOCIATIONS_BEFORE="$(<"$FIXTURES/config/mimeapps.list")"

printf 'alpha\n' > "$FIXTURES/files/alpha.txt"
printf 'beta\n' > "$FIXTURES/files/beta.txt"
# A second file type with no default application, for the shared-icon check.
cp /bin/true "$FIXTURES/files/tool"

export XDG_DATA_HOME="$FIXTURES/data"
export XDG_CONFIG_HOME="$FIXTURES/config"
export VB_FM_OPENWITH_DIR="$FIXTURES/files"
export VB_PROBE_OUT="$FIXTURES/out"
export VIBRANIUM_STATE="$STATE_DIR"

t_section "context menu, title and categories"
if ! qp_run "$TESTS_SHELL_DIR/suites/qml/probes/file-manager-open-with.qml" 40; then
  t_no "the open-with probe reached ##DONE##" \
    "$(printf 'probe did not finish.\n%s' "$(qp_out | tail -40)")"
else
  t_eq "the open-with probe ran without throwing" "" "$(qp_get probe.error)"
  qp_assert "the context menu offers Open with" menuHasOpenWith true
  qp_assert "the cascade always keeps the picker entry" cascadeKeepsPicker true
  qp_assert "recently used applications come first" cascadeRecentsFirst true
  qp_assert "unavailable history is left out" cascadeRecentsExcludeUnavailable true
  qp_assert "a recent compatible application is not duplicated" cascadeRecentDeduped true
  qp_assert "the recent group keeps its own layout" cascadeRecentLayout true
  t_note "open-with cascade payloads: $(qp_get cascadePayloads) (apps: $(qp_get cascadeAppIds))"
  qp_assert "Open shows the shared default application icon" openIconShown true
  qp_assert "the picker instance exists" pickerExists true
  qp_assert "the title starts with Open" titleLead "Open"
  qp_assert "the title names the target" titleTarget "alpha.txt"
  qp_assert "the title ends with with…" titleSuffix " with…"
  qp_assert "the target is drawn in the accent colour" titleAccent true
  qp_assert "the picker keeps the target captured at open" pickerTargetPreserved true
  qp_assert "the picker lists the fixture applications and hides NoDisplay" \
    pickerShowsFixtures true
  qp_assert "compatible applications are sectioned first" recommendedFirst true
  qp_assert "the Recommended section holds every compatible application" \
    recommendedCount true
  qp_assert "the two groups are ordered and hold every row once" groupsOrdered true
  qp_assert "the scrollbar appears when the list overflows" scrollVisible true
  qp_assert "the scrollbar is bound to the list" scrollBound true
  qp_assert "the scrollbar spans the list viewport" scrollGeometry true
  qp_assert "the status bar uses the compact height" statusHeight 26
  qp_assert "the status bar reads the selected application" statusInfo \
    "vb-openwith-probe.desktop"
  qp_assert "the status bar counts the rows" statusCountMatches true
  qp_assert "the search field does not take focus on open" searchUnfocusedOnOpen true
  qp_assert "Tab moves to the next application" tabCyclesNext true
  qp_assert "Tab skips section headings" tabSkipsHeadings true
  qp_assert "Tab respects the filtered model" tabRespectsFilter true
  qp_assert "Tab wraps from the last application to the first" tabWrapsForward true
  qp_assert "Shift+Tab wraps back to the last application" tabWrapsBackward true
  qp_assert "typing transfers focus and keeps the first character" typeToSearchFocus true
  qp_assert "modifier shortcuts are not search input" typeToSearchIgnoresShortcuts true
  qp_assert "the categories are ordinary rows" headingRows true
  qp_assert "every picker row has one height" uniformRowHeights true
  qp_assert "the scrollbar has its own reserved column" scrollGutterReserved true
  qp_assert "the categories reuse the settings heading" headingShared true
  qp_assert "the search field keeps dialog spacing" searchGap true
  qp_assert "the search field spans exactly the application rows" searchMatchesList true
  qp_assert "the focus cursor glides between applications" focusGlide true
  qp_assert "content height is exact" scrollHeightExact true
  qp_assert "scrolling does not move the content height" scrollGeometryStable true
  qp_assert "scrolling does not move the origin" scrollOriginStable true
  qp_assert "a search keeps the All applications group" filteredAllGroup true
  qp_assert "the empty category header is the only one shown" sectionAll "All applications"
  qp_assert "a matching compatible application stays recommended" filteredRecommendedGroup true
  qp_assert "the Recommended header is shown alone when it matches" sectionRecommended "Recommended"
  qp_assert "an unmatched query reaches the empty state" emptyStateAfterQuery true
  qp_assert "clearing the query restores the rows" filterRestores true
  qp_assert "keyboard movement clamps at the list ends" keyboardClamps true
  qp_assert "the filler row is in the model" clickRowFound true
  qp_assert "one click selects without launching" singleClickSelects true
  qp_assert "a second click confirms" singleClickConfirms true
  qp_assert "a picker launch enters the history" historyAfterPickerLaunch true
  qp_assert "a fourth application evicts the oldest" historyEvictsOldest true
  qp_assert "reusing an application moves it to the top" historyMovesReusedToTop true
  qp_assert "the menu paints the persisted order" menuRecentOrder true
  qp_assert "the recent group is separated from the rest" menuRecentSeparators true
  qp_assert "folders keep their generic icon" folderIconAbsent true
  qp_assert "empty history hides its group and separator" emptyRecentsHidden true
  qp_assert "mixed selections keep their generic icon" mixedIconAbsent true
  qp_assert "two files with one default show it" multiFileIconShown true
  qp_assert "two files with different defaults keep the generic icon" \
    differentFilesIconAbsent true
  qp_assert "a multi-selection counts its entries" multiTitle true
  qp_assert "a long target elides in the title" longTitleElides true
  qp_assert "a long target never widens the popup" longTitleFits true
  qp_assert "a search can match both categories at once" searchBothGroups true
  qp_assert "a successful launch adds no notice" successfulLaunchQuiet true
  qp_assert "a failed launch reports a notice" launchFailureNoticed true
  qp_assert "the Open row paints exactly one icon" openIconSingle true
  qp_assert "a folder keeps its generic Open icon" folderIconSingle true
  qp_assert "an empty association set becomes a direct picker action" \
    directPickerFallback true
  qp_assert "unresolved metadata still counts as an application" \
    unresolvedMetadataIsNotEmpty true
  qp_assert "the direct action opens the picker without a submenu" directPickerOpened true
fi

t_section "launch target, association integrity and persistence"
if [[ -f $FIXTURES/out/argv.txt ]]; then
  t_eq "the launch used the target captured at open" "$FIXTURES/files/alpha.txt" \
    "$(<"$FIXTURES/out/argv.txt")"
  t_eq "the target is one argument, not a shell command" "1" \
    "$(wc -l < "$FIXTURES/out/argv.txt" | tr -d ' ')"
else
  t_no "the launch used the target captured at open" "no argv was recorded"
fi
t_eq "opening through the picker leaves the associations untouched" \
  "$ASSOCIATIONS_BEFORE" "$(<"$FIXTURES/config/mimeapps.list")"

if ! qp_run "$TESTS_SHELL_DIR/suites/qml/probes/file-manager-open-with-history.qml" 20; then
  t_no "the history reads back after a restart" \
    "$(printf 'history probe did not finish.\n%s' "$(qp_out | tail -20)")"
else
  qp_assert "the history survives a restart" history \
    "vb-openwith-filler-01.desktop,vb-openwith-filler-03.desktop,vb-openwith-filler-02.desktop"
  qp_assert "the history is keyed by MIME type" mimeKeys "text/plain"
fi

t_summary
