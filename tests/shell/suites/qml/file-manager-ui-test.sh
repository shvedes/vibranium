#!/bin/bash
# Suite: the File Manager window's tab state, persistence, split pane, tab
# motion, list navigation and Settings card, driven through the real QML graph
# under an offscreen Quickshell.
#
# Split from file-manager-ui-surfaces: the state/persistence probe and the main
# window probe are the expensive part of this layer, and the media, compact,
# network and lifecycle surfaces now run as a group of their own instead of
# behind twelve earlier probe launches.

source "$(dirname "${BASH_SOURCE[0]}")/../../lib/lib.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/harness.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/qmlprobe.sh"

t_init "file-manager-ui" "File Manager tabs, persistence, split pane and close guard"

require_qs
# Runner resolves this backend only via the declared file-manager
# artifact (fail-closed below if unset); VB_TEST_RUN_ID is set only by
# the runner. Direct runs keep the legacy dev-build fallback.
if [[ -z ${VB_TEST_RUN_ID:-} ]]; then
  export VIBRANIUM_FILE_MANAGER_BACKEND="${VIBRANIUM_FILE_MANAGER_BACKEND:-$VIBRANIUM_DIR/native/apps/file-manager/build/bin/vb-file-manager}"
elif [[ -z ${VIBRANIUM_FILE_MANAGER_BACKEND:-} ]]; then
  t_block "vb-file-manager: declared artifact env VIBRANIUM_FILE_MANAGER_BACKEND unset under runner"
fi
STATE_DIR=""
MAIN_STATE=""
trap_add 'rm -rf "${STATE_DIR:-}" "${MAIN_STATE:-}"; qp_teardown'

# Persisted arrays are list-like wrappers, not JavaScript arrays. Run a cold
# load against a temporary shell.jsonc so the regression that silently dropped
# hiddenDevices cannot return while the rest of the suite stays isolated from
# the user's own state.
STATE_DIR="$(mktemp -d "${TMPDIR:-/tmp}/vb-fm-state.XXXXXX")"
mkdir -p "$STATE_DIR"
cat > "$STATE_DIR/shell.jsonc" <<'EOF'
{"data":{"fileManager":{"hiddenDevices":["stable-device-id","/dev/legacy"],"deviceOrder":["order-stable"],"columns":{"path":240},"showHiddenDevices":true,"splitOpen":true,"splitWidth":480,"splitView":"list","splitSortKey":"modified","splitSortDescending":true,"splitShowHidden":true,"splitZoom":4,"previewWidth":330,"columnOrder":["created","size"],"networks":[{"id":"work-sftp","label":"Work","uri":"sftp://alice@example.test/work","username":"alice"},{"id":"duplicate","uri":"sftp://alice@example.test/work/"},{"id":"invalid","uri":"not-a-network-uri"}]}}}
EOF
OLD_STATE="${VIBRANIUM_STATE-}"
export VIBRANIUM_STATE="$STATE_DIR"
if ! qp_run "$TESTS_SHELL_DIR/suites/qml/probes/file-manager-state.qml" 25; then
  t_no "the hidden-device state probe reached ##DONE##" \
    "$(printf 'probe did not finish.\n%s' "$(qp_out | tail -30)")"
else
  t_eq "hidden devices survive a cold state load" \
    '["stable-device-id","/dev/legacy"]' "$(qp_get loadedHidden)"
  t_eq "device order survives a cold state load" \
    '["order-stable"]' "$(qp_get loadedOrder)"
  t_eq "the Path column width survives a cold state load" 240 "$(qp_get loadedPathWidth)"
  t_eq "show hidden drives survives a cold state load" true "$(qp_get loadedShowHidden)"
  t_eq "split open survives a cold state load" true "$(qp_get loadedSplit)"
  t_eq "split width survives a cold state load" 480 "$(qp_get loadedSplitWidth)"
  t_eq "the split view mode survives a cold state load" list "$(qp_get loadedSplitView)"
  t_eq "the split sort key survives a cold state load" modified "$(qp_get loadedSplitSort)"
  t_eq "the split sort direction survives a cold state load" true "$(qp_get loadedSplitSortDescending)"
  t_eq "split hidden files survive a cold state load" true "$(qp_get loadedSplitShowHidden)"
  t_eq "the split zoom survives a cold state load" 4 "$(qp_get loadedSplitZoom)"
  t_eq "the preview width survives a cold state load" 330 "$(qp_get loadedPreviewWidth)"
  t_eq "column order survives a cold state load" \
    '["created","size","type","path","modified","permissions","octal","owner","group"]' \
    "$(qp_get loadedColumnOrder)"
  t_eq "saved network drives survive a cold state load" \
    '[{"id":"work-sftp","label":"Work","uri":"sftp://alice@example.test/work","username":"alice"}]' \
    "$(qp_get loadedNetworks)"
  t_eq "hidden devices accept a list-like write" true "$(qp_get setHidden)"
  t_eq "device order accepts a list-like write" true "$(qp_get setOrder)"
  t_eq "show hidden drives accepts a write" true "$(qp_get setShowHidden)"
  t_eq "split open accepts a write" true "$(qp_get setSplit)"
  t_eq "split width accepts a write" true "$(qp_get setSplitWidth)"
  t_eq "the split view mode accepts a write" true "$(qp_get setSplitView)"
  t_eq "the split sort key accepts a write" true "$(qp_get setSplitSort)"
  t_eq "the split sort direction accepts a write" true "$(qp_get setSplitSortDescending)"
  t_eq "split hidden files accept a write" true "$(qp_get setSplitShowHidden)"
  t_eq "the split zoom accepts a write" true "$(qp_get setSplitZoom)"
  t_eq "the preview width accepts a write" true "$(qp_get setPreviewWidth)"
  t_eq "column order accepts a write" true "$(qp_get setColumnOrder)"
  t_eq "saved network drives accept a sanitized write" true "$(qp_get setNetworks)"
  t_eq "hidden devices remain in memory after writing" \
    '["state-written","legacy-alias"]' "$(qp_get writtenHidden)"
  t_eq "saved network drives remain in memory after writing" \
    '[{"id":"files","label":"sftp://files.example.test","uri":"sftp://files.example.test/","username":"bob"}]' \
    "$(qp_get writtenNetworks)"
  t_eq "the state section sees the written hidden devices" \
    '["state-written","legacy-alias"]' "$(qp_get sectionHidden)"
  t_eq "hidden device writes reach shell.jsonc" "state-written legacy-alias" \
    "$(jq -r '.data.fileManager.hiddenDevices | join(" ")' "$STATE_DIR/shell.jsonc" 2>/dev/null)"
  t_eq "device order writes reach shell.jsonc" "order-written" \
    "$(jq -r '.data.fileManager.deviceOrder | join(" ")' "$STATE_DIR/shell.jsonc" 2>/dev/null)"
  t_eq "show hidden drives writes reach shell.jsonc" false \
    "$(jq -r '.data.fileManager.showHiddenDevices' "$STATE_DIR/shell.jsonc" 2>/dev/null)"
  t_eq "split open writes reach shell.jsonc" false \
    "$(jq -r '.data.fileManager.splitOpen' "$STATE_DIR/shell.jsonc" 2>/dev/null)"
  t_eq "split width writes reach shell.jsonc" 333 \
    "$(jq -r '.data.fileManager.splitWidth' "$STATE_DIR/shell.jsonc" 2>/dev/null)"
  t_eq "the split view mode reaches shell.jsonc" icons \
    "$(jq -r '.data.fileManager.splitView' "$STATE_DIR/shell.jsonc" 2>/dev/null)"
  t_eq "the split sort key reaches shell.jsonc" size \
    "$(jq -r '.data.fileManager.splitSortKey' "$STATE_DIR/shell.jsonc" 2>/dev/null)"
  t_eq "the split sort direction reaches shell.jsonc" true \
    "$(jq -r '.data.fileManager.splitSortDescending' "$STATE_DIR/shell.jsonc" 2>/dev/null)"
  t_eq "split hidden files reach shell.jsonc" false \
    "$(jq -r '.data.fileManager.splitShowHidden' "$STATE_DIR/shell.jsonc" 2>/dev/null)"
  t_eq "split hidden files remain in memory after writing" false "$(qp_get writtenSplitShowHidden)"
  t_eq "the split zoom reaches shell.jsonc" 5 \
    "$(jq -r '.data.fileManager.splitZoom' "$STATE_DIR/shell.jsonc" 2>/dev/null)"
  t_eq "the preview width reaches shell.jsonc" 310 \
    "$(jq -r '.data.fileManager.previewWidth' "$STATE_DIR/shell.jsonc" 2>/dev/null)"
  t_eq "column order writes reach shell.jsonc" "path type" \
    "$(jq -r '.data.fileManager.columnOrder | join(" ")' "$STATE_DIR/shell.jsonc" 2>/dev/null)"
  t_eq "saved network drives reach shell.jsonc" \
    "sftp://files.example.test/" \
    "$(jq -r '.data.fileManager.networks[0].uri' "$STATE_DIR/shell.jsonc" 2>/dev/null)"
  t_eq "network passwords never reach shell.jsonc" "null" \
    "$(jq -r '.data.fileManager.networks[0].password // "null"' "$STATE_DIR/shell.jsonc" 2>/dev/null)"
fi
rm -rf "$STATE_DIR"
STATE_DIR=""

# The main probe asserts boot geometry, tab placement and panel motion. Run it
# against a known layout instead of whatever panels the user's own session left
# docked; the compact layout intentionally removes those panels from the body.
MAIN_STATE="$(mktemp -d "${TMPDIR:-/tmp}/vb-fm-main-state.XXXXXX")"
cat > "$MAIN_STATE/shell.jsonc" <<'EOF'
{"data":{"fileManager":{"sidebarWidth":202,"previewWidth":330,"sidebarOpen":true,"preview":true,"splitOpen":false}}}
EOF
export VIBRANIUM_STATE="$MAIN_STATE"

if ! qp_run "$TESTS_SHELL_DIR/suites/qml/probes/file-manager-ui.qml" 30; then
  t_no "the file manager probe reached ##DONE##" \
    "$(printf 'probe did not finish.\n%s' "$(qp_out | tail -40)")"
  t_summary
  exit $?
fi

t_eq "the probe ran without throwing" "" "$(qp_get probe.error)"
qp_assert "the window graph constructs" constructed true
qp_assert "the native window is present" window true
qp_assert "the tab strip is present" tabStripFound true
qp_assert "the strip starts closed" stripHeightInitial 0

t_eq "the window starts with one tab" 1 "$(qp_get initialTabs)"
qp_assert "an unfocused tab does not steal the active tab" unfocusedTabAdded true
qp_assert "a focused tab becomes active" focusedTabActive true
qp_assert "tabs carry ids" focusedTabId true
qp_assert "closing the active tab falls back to another" closedTab true
qp_assert "Alt+number selects a tab by position" tabNumberSwitch true
qp_assert_contains "tab titles follow their directory" tabTitles "Home|Home"
qp_assert "warm tabs repaint their cached rows" tabCacheRestoresRows true

# The strip is not switched on as a pop: it animates through real intermediate
# heights and lands on the 36px row. This is the same Behavior the window uses
# when it first loads.
qp_assert_match "the strip reveal emits a frame series" stripHeightFrames '^[0-9.]+(,[0-9.]+)*$'
qp_assert "the strip reveal grows" stripSlid true
qp_assert "the strip reveal has intermediate frames" stripIntermediate true
qp_assert "the strip settles at 36px" stripFinalHeight 36
qp_assert "the tab strip matches the file view width" tabStripMatchesView true
qp_assert "the tab strip begins at the sidebar edge" tabStripStartsAtSidebar true
qp_assert "both tabs are rendered" tabChipCount 2
qp_assert "tabs share the panel width equally" tabChipsEqual true
qp_assert "tabs fill the panel" tabChipsFill true
qp_assert "the close button is scaled up" tabCloseScaled true
qp_assert "tab titles are larger" tabTitleLarger true
qp_assert "the new-tab button is square" newTabSquare true
qp_assert "the new-tab button fills the tab strip height" newTabFullHeight true
qp_assert "middle-clicking a place opens a tab" placeMiddleClickTab true

qp_assert "a silent progress frame creates no card" silentOperationNoCard true
qp_assert "the operation toast is instantiated" toastFound true
qp_assert "the toast is showing during work" toastVisible true
qp_assert "the toast never shrinks below its readable minimum" toastMinWidth true
qp_assert "the toast sizes itself to its content" toastDynamicWidth true
qp_assert "the progress bar is 7px tall" toastBarHeight 7
qp_assert "the bar follows the backend fraction" toastBarValue 40
qp_assert "the spinner is present" toastSpinnerFound true
qp_assert "the spinner is visible while busy" toastSpinnerVisible true
qp_assert "the shared spinner is running" toastSpinnerRunning true
qp_assert "the spinner sits above the bar" toastSpinnerAbove true
qp_assert "the bar spans the toast" toastBarFullWidth true
qp_assert "the cancel button is offered" toastCancelVisible true
qp_assert "cancel is only an xmark" toastCancelXmark true
qp_assert_contains "the toast reports bandwidth" toastStats "MiB/s"
qp_assert_contains "the toast reports files" toastStats "3/10 files"
qp_assert_contains "the toast reports folders" toastStats "1/5 folders"
qp_assert_contains "progress counts are accented" toastStatsRich "<font color"
qp_assert "the percent is the live fraction" toastPercent 0.4
qp_assert "active progress never owns an expiry" activeNoticeNoDwell true

qp_assert "closing during work opens the guard" closePromptOpen true
qp_assert "the guard names the situation" closePromptKind closeBusy
qp_assert "a cancellable task offers stop and close" closePromptAccept "Stop and close"
qp_assert "an uncancellable task only offers keep working" closePromptUncancellable true
qp_assert_contains "completion replaces progress with a summary" toastSummary "2 items copied"
qp_assert "the completion summary is visible" toastSummaryVisible true
qp_assert "a settled card hides its progress bar" toastBarHiddenOnSettle true

# The prompt is the shared PasswordBox/InputField language: sensitive, masked,
# and reporting Caps Lock through the field itself. Its reveal is a real
# animation, not a visibility flip, and the root banner uses the same slide.
qp_assert "the prompt reveal is mid-animation" promptRevealMoving true
qp_assert "the root banner is mid-animation" rootBannerGrowing true
qp_assert "prompt button tweening waits for reveal" promptAcceptColorAnimationOff true
qp_assert "prompt buttons animate after reveal" promptAcceptColorAnimationOn true
qp_assert "the accept color never flashes" promptAcceptColorStable true
qp_assert "the password field is present" promptFieldFound true
qp_assert "the password field is sensitive" promptSensitive true
qp_assert "Caps Lock reaches the password echo" promptCaps true
qp_assert "the password field masks its text" promptMasked true
qp_assert "the root banner is present" rootBannerFound true
qp_assert "the root banner starts closed" rootBannerInitial 0
qp_assert "the prompt reaches full reveal" promptRevealEnd 1
qp_assert "the root banner settles open" rootBannerHeight 28
qp_assert "the root banner is showing" rootBannerVisible true
qp_assert "the root banner content is vertically centered" rootBannerContentCentered true
qp_assert "the root banner carries the warning" rootBannerMessage true
qp_assert "the root banner keeps its lock icon" rootBannerKeepsIcon true
qp_assert "the root banner hides the path" rootBannerHidesPath true
qp_assert "the root banner puts Exit at the end" rootBannerActionAtEnd true
qp_assert "the root banner clears the header divider" rootBannerTopGap true
qp_assert "root mode is stored on the active tab" perTabRootState true
qp_assert "root ownership stays inside the elevated tab" rootOwnerScoped true
qp_assert "new tabs unroot admin paths" newTabsUnrootAdminPaths true
qp_assert "root listings move between the admin and real paths" rootListingRelocates true
qp_assert "root tab titles use their own state" rootTabTitleUsesOwnState true
qp_assert "split tabs track their own root state" splitRootState true
qp_assert "split root crumbs use their own base" splitRootCrumbs true
qp_assert "the preview stays at the body top" previewNotPushed true
qp_assert "audio metadata uses the requested rows" mediaAudioLabels "Artist,Track name,Album,Year,Description,Duration,Audio"
qp_assert "audio metadata carries its values" mediaAudioValues "Artist Name|Track Name|Album Name|2019|Liner notes|4:05|AAC • 2 channels • 48 kHz • 320 kbps"
qp_assert "media durations use clock notation" mediaDurationDetail true
qp_assert "audio codec and channel facts reach the preview" mediaAudioDetail true
qp_assert "audio never shows artwork resolution or bitrate" mediaAudioNoResolution true
qp_assert "video metadata uses the requested rows" mediaVideoLabels "Title,Description,Duration,Codec,Resolution,Bitrate,Container type,Stream bandwidth"
qp_assert "video carries container and stream bandwidth" mediaVideoDetail true
qp_assert "video shows codec and resolution" mediaVideoResolution true
qp_assert "still images show format and resolution" mediaImageRows "Format,Resolution"
qp_assert "the preview never shows text contents" previewNeverShowsText true
qp_assert "numpad Home is a separate shortcut" numpadHomeShortcut true
qp_assert "both sidepanels keep a visible border" sidepanelBorders true
qp_assert "error summaries omit zero counts" errorSummaryHidesZeroCounts true
qp_assert "summaries keep real counts" errorSummaryKeepsCounts true
qp_assert "failed operations drop item counts and timing" failedSummaryHidden true
qp_assert "notifications stack as separate cards" noticeStackSeparate true
qp_assert "a detailed settled card outlives a short one" operationDwellContentAware true
qp_assert "an error card outlives its normal form" operationDwellErrorLonger true
qp_assert "a prompt card never expires on its own" operationDwellPromptPersistent true
qp_assert "the newest notification sits at the bottom" noticeStackNewestBelow true
qp_assert "an older card keeps its content" noticeStackKeepsContent true
qp_assert "delete notifications hide their redundant count" deleteStatsHidden true
qp_assert "delete summaries keep only timing" deleteSummaryCountHidden true
qp_assert "progress counts are accented" toastStatsAccented true
qp_assert "final counts are accented" toastSummaryAccented true
qp_assert "middle-clicking a mounted device opens a tab" deviceMiddleClickTab true
qp_assert "root mode keeps a clean path label" rootDisplayPath /home
qp_assert "one tab leaves the strip in sync with split view" tabStripOneTabCorrect true
qp_assert "a split pane keeps its tab strip visible" tabStripShownForSplit true
qp_assert "devices are split from removable media" fixedDevices 1
qp_assert "removable media has its own section" removableDevices 1
qp_assert "hidden devices stay out of the list" hiddenDevicesFiltered true
qp_assert "show hidden restores them" hiddenDevicesRevealed true
qp_assert "the device row shows an indeterminate bar" deviceBusyBar true
qp_assert "a bookmark gets a folder icon" bookmarkFolderIcon file-folder
qp_assert "a file bookmark still gets the folder icon" bookmarkFileIcon file-folder
qp_assert "the column menu lists every detail column" columnMenuEntries 9
qp_assert "column entries are checkmarks" columnMenuChecked true
qp_assert "the column menu has the metadata keys" columnMenuKeys column:size,column:type,column:path,column:modified,column:permissions,column:octal,column:owner,column:group,column:created
qp_assert "normal permissions reach the column" columnValuePermissions rw-r--r--
qp_assert "octal permissions reach the column" columnValueOctal 0644
qp_assert "symlink targets reach the Path column" columnValuePath ../target
qp_assert "the Path column stays empty for non-symlinks" columnValueNotSymlink true
qp_assert "a file menu omits folder-only actions" fileMenuHidesFolderActions true
qp_assert "a folder menu keeps folder actions" folderMenuKeepsFolderActions true
qp_assert "a folder menu offers a bookmark action" folderMenuAddsBookmark true
qp_assert "folder actions form one uninterrupted section" folderActionSection true
qp_assert "root browsing keeps write actions" rootMenuWrites true
qp_assert "root empty space can create and paste" rootEmptyWrites true
qp_assert "a remote folder row offers a permanent delete" remoteMenuDeletes true
qp_assert "the Delete key on a remote folder confirms deletion" remoteDeleteConfirms true
qp_assert "root mode keeps creation enabled" rootEmptyCreates true
qp_assert "read-only folders disable creation" readOnlyCreateDisabled true
qp_assert "writable folders enable creation" writableCreateEnabled true
qp_assert "the bookmarks section is a drop target" bookmarkDropTarget true
qp_assert "the bookmark drop area accepts its own bounds" bookmarkDropHit true
qp_assert "the bookmark drop finds an insertion slot" bookmarkDropSlot true
qp_assert "the bookmark drop area rejects outside points" bookmarkDropMiss true
qp_assert "a bookmark drop shows only its insertion line" bookmarkDropHighlight true
qp_assert "the bookmark panel grows with its rows" bookmarkPanelGrows true
qp_assert "bookmark insertion carries a settle target" bookmarkInsertAnimation true
qp_assert "a folder cannot be dropped into itself or below itself" dragDropFolderRejectsSelf true
qp_assert "dropping entries onto their own folder is not a move" dragDropFolderRejectsOwnParent true
qp_assert "another folder is a valid drop target" dragDropFolderAcceptsFolders true
qp_assert "mounted and unmounted device rows have one compact height" deviceRowsUniform true
qp_assert "device rows are separated by a compact gap" deviceRowGaps true
qp_assert "device tooltips sit above the row" deviceTooltipSide true
qp_assert "the toast has a hover pause" toastHoverHandler true
qp_assert "device keys reorder in both directions" deviceReorder true
qp_assert "going back selects the child folder just left" backSelectsChild true
qp_assert "Shift+arrow extends the selection" shiftArrowSelection true
qp_assert "an arrow key moves the selected row" arrowSelection true
qp_assert "the status bar describes a selected file" statusFileInfo true
qp_assert "the status bar describes a selected folder" statusFolderInfo true
qp_assert "same-name rows stay independently selectable" independentCollisionSelection true
qp_assert "mutation arguments carry the selected row identity" keyedMutationArguments true
qp_assert "long selected names elide in the status bar" statusLongNameElided true
qp_assert "a symlink shows its target when the preview is closed" statusSymlinkTarget true
qp_assert "the target stays out of the status bar while preview is open" statusSymlinkTargetHiddenWithPreview true
qp_assert "a broken symlink colours only its target red" statusBrokenSymlink true
qp_assert "the left status bar names the current folder owner" statusOwnerModule true
qp_assert "the right status modules have separators but no leading one" statusSelectionModule true
qp_assert "zero byte sizes stay out of the status bar" statusHidesZeroBytes true
qp_assert "zero file and folder counts stay out of the status bar" statusHidesZeroCounts true
qp_assert "an empty folder does not report zero items" statusHidesZeroItems true
qp_assert "rename enters edit state immediately" renameStartsImmediately true
qp_assert "F2 shows the rename field" renameFieldShown true
qp_assert "cancelling hides the rename field" renameFieldHidden true
qp_assert "scroll offsets clamp to the content" scrollClamped true
qp_assert "navigation resets the scroll offset" scrollReset true
qp_assert "the delete prompt accents and underlines its target" deletePromptAccent true
qp_assert "a running compression titles its card with the accented target" compressionTitle true
qp_assert "a missing details fact dashes while inapplicable facts stay blank" detailColumnDash true
qp_assert "details headers land with the list, without a reveal" detailsHeaderReveal true
qp_assert "details zebra stripes continue below the last row" zebraTailStripes true
qp_assert "dragging a column edge changes its width" columnResizeApplied true
qp_assert "resizing does not rebuild the header repeater" columnResizeKeepsRepeaterModel true
qp_assert "the resized width is persisted" columnResizePersisted true
qp_assert "dragging the name column edge changes its width" nameColumnResizeApplied true
qp_assert "the name column width is persisted" nameColumnResizePersisted true
qp_assert "wide detail columns get a horizontal scrollbar" horizontalScrollbar true
qp_assert "the resting horizontal scrollbar is hidden" horizontalScrollbarResting true
  qp_assert "side panes boot at their stored widths" paneWidthsAtBoot true
  qp_assert "pane width motion waits for the first frame" paneMotionDeferredAtBoot true
  qp_assert "pane width motion arms once the window has painted" paneMotionReadyAfterBoot true
  qp_assert "closing the sidebar slides it shut" sidebarCloseAnimated true
  qp_assert "a closed sidebar gives its space back to the listing" sidebarCloseLanded true
  qp_assert "opening the sidebar slides it out" sidebarOpenAnimated true
  qp_assert "an open sidebar reaches its stored width" sidebarOpenLanded true
  qp_assert "closing the preview slides it shut" previewCloseAnimated true
  qp_assert "the icon grid paints its last row at the scroll end" gridBootEndGaps none
  qp_assert "zooming keeps the grid row the user was on" gridZoomKeepsRow true
  qp_assert "zooming while scrolled leaves no blank grid band" gridZoomEndGaps none
  qp_assert "the zoomed icon grid still scrolls" gridZoomEndScrollable true
  qp_assert "the sidebar divider has a ten-pixel hit target" sidebarResizerHitTarget true
qp_assert "the sidebar divider has no thick accent rail" sidebarResizerHasNoThickRail true
qp_assert "the sidebar scrollbar overlay exists" sidebarScrollAreaFound true
qp_assert "the sidebar scrollbar overlay shares the divider parent" sidebarScrollAreaSameParent true
qp_assert "the sidebar scrollbar overlay keeps its z" sidebarScrollAreaZ 21
qp_assert "the sidebar scrollbar sits above the divider handle" sidebarScrollbarAboveResizer true
qp_assert "dragging the divider changes the sidebar width" sidebarResizeApplied true
qp_assert "the divider width is persisted" sidebarResizePersisted true
qp_assert "the preview has its own ten-pixel divider" previewResizerHitTarget true
qp_assert "the preview divider has no thick accent rail" previewResizerHasNoThickRail true
qp_assert "dragging the preview divider changes its width" previewResizeApplied true
qp_assert "the preview width is persisted" previewResizePersisted true
qp_assert "the main file view keeps a visible resting vertical bar" verticalScrollbarResting true
qp_assert "the detail header follows horizontal scroll" horizontalHeaderTracks true
qp_assert "the name column has a drag border" nameHeaderResizable true
qp_assert "Type sorting changes type groups without reversing filenames" typeSortDirection true
qp_assert "Modified sorting reverses by timestamp" modifiedSortDirection true
qp_assert "leaving Type sorting restores folders-first" typeSortRestoresFoldersFirst true
qp_assert "arrow keys from the search field select a result" searchArrowSelection true
qp_assert "the search field forwards arrow navigation" searchFieldForwardsArrows true
qp_assert "search results mark the matching run" searchHighlightMarksTheMatch true
qp_assert "search results mark every matching run" searchHighlightMarksEveryRun true
qp_assert "search highlighting escapes markup in names" searchHighlightEscapesMarkup true
qp_assert "names without a match render plain" searchHighlightSkipsNonMatches true
qp_assert "search results always use the details view" searchUsesDetailsView true
qp_assert "closing search returns to the selected view" closingSearchRestoresView true
qp_assert "a search result file offers its target path" searchMenuHasTargetPath true
qp_assert "a search result folder has no target-path action" searchMenuTargetPathSkipsFolders true
qp_assert "opening a multi-selection never opens several folders" multiFolderOpenStaysPut true
qp_assert "a folder-only selection does not offer Open" multiFolderOpenHidden true
qp_assert "folder actions are separated from Open" openActionSeparated true
qp_assert "file menus no longer offer Refresh" emptyMenuHasNoRefresh true
qp_assert "Alt+Left goes to the previous folder" altLeftGoesBack true
qp_assert "Alt+Right goes to the next folder" altRightGoesForward true
qp_assert "grid art clears the selection top edge" gridArtTopInset true
qp_assert "grid cells leave room for the inset" gridCellTaller true
qp_assert "grid labels wrap to three lines then elide" gridLabelsThreeLines true
qp_assert "grid label slots are fixed and uniform" gridLabelSlotsUniform true
qp_assert "grid file-type glyphs are slightly larger" gridIconSlightlyLarger true
qp_assert "root-owned folders the user cannot enter are detected" restrictedFolderDetected true
qp_assert "an inaccessible folder disables every open action" restrictedMenuOpsDisabled true
qp_assert "readable root-owned folders stay normal" readableRootFolderNormal true
qp_assert "opening a protected folder reports Permission denied" permissionDeniedNotice true
qp_assert "protected grid folders tint their art tile red" gridRestrictedTint true

unset VIBRANIUM_STATE
if [[ -n $OLD_STATE ]]; then export VIBRANIUM_STATE="$OLD_STATE"; fi
rm -rf "$MAIN_STATE"
MAIN_STATE=""

# Split view, column drag, paste conflicts and drive facts run in their own
# boot with an isolated state file: enabling split persists, and the conflict
# fixture must not touch the user's own folders.
SPLIT_DIR="$(mktemp -d "${TMPDIR:-/tmp}/vb-fm-split.XXXXXX")"
SPLIT_STATE="$(mktemp -d "${TMPDIR:-/tmp}/vb-fm-split-state.XXXXXX")"
mkdir -p "$SPLIT_DIR/src" "$SPLIT_DIR/dest" "$SPLIT_DIR/config/gtk-3.0"
printf 'source' > "$SPLIT_DIR/src/same.txt"
printf 'drag' > "$SPLIT_DIR/src/drag-copy.txt"
printf 'move' > "$SPLIT_DIR/src/drag-move.txt"
printf 'existing' > "$SPLIT_DIR/dest/same.txt"
printf 'hidden' > "$SPLIT_DIR/dest/.hidden-dest"
printf 'file://%s/dest dest\n' "$SPLIT_DIR" > "$SPLIT_DIR/config/gtk-3.0/bookmarks"
# Home is always a Place, so this bookmark must still get its own row instead
# of being filtered out as a Places duplicate.
printf 'file://%s home\n' "$HOME" >> "$SPLIT_DIR/config/gtk-3.0/bookmarks"
trap_add 'rm -rf "${STATE_DIR:-}" "${MAIN_STATE:-}" "${SPLIT_DIR:-}" "${SPLIT_STATE:-}"; qp_teardown'
OLD_STATE="${VIBRANIUM_STATE-}"
OLD_CONFIG="${XDG_CONFIG_HOME-}"
export VIBRANIUM_STATE="$SPLIT_STATE"
export XDG_CONFIG_HOME="$SPLIT_DIR/config"
export VB_FM_SPLIT_DIR="$SPLIT_DIR"
if ! qp_run "$TESTS_SHELL_DIR/suites/qml/probes/file-manager-split.qml" 25; then
  t_no "the split-view probe reached ##DONE##" \
    "$(printf 'probe did not finish.\n%s' "$(qp_out | tail -40)")"
else
  t_eq "the split probe ran without throwing" "" "$(qp_get probe.error)"
  qp_assert "the split probe constructs the window" constructed true
  qp_assert "split view has intermediate opening frames" splitOpenMid true
  qp_assert "the split toggle persists its open state" splitOpenState true
  qp_assert "the split pane exists" splitPaneFound true
  qp_assert "bookmarks loaded from the GTK file" bookmarkRows 2
  qp_assert "bookmark rows render in the sidebar" bookmarkRendered true
  qp_assert "bookmarks that overlap Places stay in the GTK list" bookmarkOverlapsPlace true
  qp_assert "the bookmark panel grows with its rows" bookmarkPanelHeight 97
  qp_assert "editing a bookmark opens a prefilled path and implicit name" bookmarkEditorOpens true
  qp_assert "editing rewrites the path and uses the folder name" bookmarkEditorSaves true
  qp_assert "editing closes its popup" bookmarkEditorCloses true
  qp_assert "editing can rename a bookmark" bookmarkEditorRenames true
  qp_assert "bookmark dragging shows the shared drop line" bookmarkReorderLine true
  qp_assert "bookmarks reorder by dragging" bookmarkReorder true
  qp_assert "the split divider exists" splitResizerFound true
  qp_assert "the split pane has no toolbar of its own" splitHeaderHidden true
  qp_assert "the split pane carries the details header" splitDetailsHeader true
  qp_assert "the split details header follows zoom" splitHeaderFollowsZoom true
  qp_assert "main rows use the configured height" mainRowHeightMatches true
  qp_assert "split rows use the configured height" splitRowHeightMatches true
  qp_assert "the split pane has no outer border" splitPaneBorder 0
  qp_assert "the split divider is one separator line" splitSeparatorFound true
  qp_assert "the split pane carries its own tab strip" splitTabStripFound true
  qp_assert "the left pane keeps its tab strip" mainTabStripShownInSplit true
  qp_assert "the split tab strip stays inside its pane" splitTabStripFitsPane true
  qp_assert "split view shows two pane-aware path fields" splitPathFieldsFound true
  qp_assert "the two path fields split the bar evenly" splitPathFieldsEven true
  qp_assert "the right path field edits the right pane" splitPathEditorPane true
  qp_assert "Ctrl+L edits the focused pane path" ctrlLEditsFocusedPane true
  qp_assert "search opens in the focused split pane" splitSearchFocusedPane true
  qp_assert "split search lives in the right path field" splitSearchFieldInPath true
  qp_assert "split search leaves the left search field closed" mainSearchFieldHidden true
  qp_assert "both path bars stay visible during split search" pathsVisibleInSearch true
  qp_assert "split search does not touch the left pane results" mainRowsUntouchedBySplitSearch true
  qp_assert "split search filters only the right pane" splitSearchResults true
  qp_assert "each pane keeps its own search query" splitSearchQueryIsPerPane true
  qp_assert "closing split search restores the right pane" splitSearchClosed true
  qp_assert "the right search field hides when split search closes" searchFieldRestored true
  qp_assert "the main row menu can copy to the right pane" mainContextHasRight true
  qp_assert_contains "the main row menu names the right pane" mainContextRightActions "Copy to Right Pane"
  qp_assert "the split tab has a close control" splitTabCloseFound true
  qp_assert "the split tab strip lives inside the pane" splitTabStripInsidePane true
  qp_assert "both pane tab strips share a baseline" splitTabStripAligned true
  qp_assert "the split pane starts with one tab" splitTabCount 1
  qp_assert "the split tab is active" splitTabActive true
  qp_assert "the focused pane is marked" splitFocusMarked true
  qp_assert "the unfocused pane fades its mark out" mainFocusUnmarked true
  qp_assert "the split pane has a rubber-band overlay" splitRubberBandPresent true
  qp_assert "the split views do not use touch-drag scrolling" splitWheelNotTouch true
  qp_assert "the split views share the incremental row model" splitIncrementalModel true
  qp_assert "the right pane spawns a row context menu" splitContextMenu true
  qp_assert_contains "the right row menu can move to the left pane" splitContextActions "Move to Left Pane"
  qp_assert_contains "the right row menu carries its own actions" splitContextActions "Delete Permanently"
  qp_assert "the right row menu targets the split pane" splitContextHasMove true
  qp_assert "the right menu dispatches to split actions" splitMenuDispatches true
  qp_assert "a multi-selection is dragged as one set" dragMultiSelection true
  qp_assert "a drag from the left finds the right pane" dragReverseTargetDetected true
  qp_assert "a left-to-right drag targets the right pane" dragMainToSplitTarget true
  qp_assert "the right pane shows its square drop overlay" dragMainToSplitOverlay true
  qp_assert "a right-to-left drag targets the left pane" dragSplitToMainTarget true
  qp_assert "the left pane shows its square drop overlay" dragSplitToMainOverlay true
  qp_assert "the right pane spawns an empty context menu" splitEmptyContextMenu true
  qp_assert_contains "the empty menu creates folders" splitEmptyActions "Create New Folder"
  qp_assert_contains "the empty menu can paste" splitEmptyActions "Paste"
  qp_assert "a new tab opens in the focused right pane" splitTabRoutesRight true
  qp_assert "a second split tab can be added" splitTabAddedCount 2
  qp_assert "a new split tab takes focus" splitTabActivates true
  qp_assert "an inactive tab is a drag target" dragTabHit true
  qp_assert "dragging over a tab targets its pane" dragTabTargeted true
  qp_assert "the hovered tab opens after the delay" dragTabAutoOpened true
  qp_assert "the drag overlay is a real row card" dragOverlayFound true
  qp_assert "the drag overlay shows the icon and filename" dragOverlayIdentity true
  qp_assert "the new split tab opens its folder" splitTabPath src
  qp_assert "split tabs are titled by folder" splitTabTitle src
  qp_assert "rectangle selection works in the right pane" splitRubberSelected true
  qp_assert "the status bar follows the right selection" splitStatusReacts true
  qp_assert "the preview follows the right selection" splitPreviewReacts true
  qp_assert "clicking the left pane moves the focus mark" mainFocusMarkedAfterClick true
  qp_assert "the split focus mark fades when the left pane is focused" splitFocusUnmarkedAfterClick true
  qp_assert "focusing the split again restores its mark" splitFocusRestored true
  qp_assert "a sidebar location opens in the focused split pane" sidebarOpensFocusedPane true
  qp_assert "split navigation has history" splitNavBackReady true
  qp_assert "split navigation is focused on the split pane" splitFocusedForNav true
  qp_assert "main stays put before split navigation" mainDirBeforeSplitNav dest
  qp_assert "Back moves only the split pane" splitNavBack src
  qp_assert "main does not move with split Back" mainDirAfterSplitNav dest
  qp_assert "split keeps focus after navigation" splitFocusedAfterNav true
  qp_assert "split Back consumes its history" splitBackHistory 0
  qp_assert "split Back fills forward history" splitForwardHistory true
  qp_assert "an inactive split tab can close" splitTabClosed true
  qp_assert "closing a split tab keeps the pane open" splitTabCloseKeptPane true
  qp_assert "dragging into the left pane targets it" dragTargetDetected true
  qp_assert "Ctrl-drag starts a copy" dragCopyStarted true
  qp_assert "the copied file lands in the left pane" dragCopyLanded true
  qp_assert "the cross-pane drag keeps copy semantics" dragCopyWasCopy true
  qp_assert "an unmodified drag starts a move" dragMoveStarted true
  qp_assert "the move uses move semantics" dragMoveWasMove true
  qp_assert "the moved file leaves the right pane" dragMoveLanded true
  qp_assert "an existing target opens the drag conflict prompt" dragConflictPrompt true
  qp_assert "the drag conflict uses the shared conflict title" dragConflictTitle "This File Already Exists"
  qp_assert "split view gives both panes the same width" splitPanesEqualWidth true
  qp_assert "both panes resize during the opening animation" splitMainResizedMid true
  qp_assert "left tabs follow pane width during opening" fileManagerTabTracksWidth true
  qp_assert "right tabs follow pane width during opening" fileManagerSplitTabTracksWidth true
  qp_assert "native drag offers encoded local paths" externalFileOffer true
  qp_assert "the split pane sits beside the main pane" splitPaneAdjacent true
  qp_assert "the split pane opens the requested folder" splitPathEnd /dest
  qp_assert "the split pane lists the folder" splitRows 1
  qp_assert "the split pane hides dotfiles independently" splitHiddenPerPanel true
  qp_assert "the split hidden toggle can be reversed" splitHiddenRestored true
  qp_assert "the split pane keeps its own icons view" splitIndependentIcons true
  qp_assert "split view has intermediate closing frames" splitCloseMid true
  qp_assert "split view closes and hides its pane" splitClosed true
  qp_assert "closing the last split tab forgets its folder" splitLastTabForgotten true
  qp_assert "reopening split starts beside the main pane" splitReopensBesideMain true
  qp_assert "closing the last left tab promotes the right pane" lastMainTabPromotesSplit true
  qp_assert "Open in Split View reopens the pane" splitReopened true
  qp_assert "Open as Root sits directly below Open in" splitRootAfterOpenIn true
  qp_assert "Open in Split View uses the chosen folder" splitPathReopened src
  qp_assert "Open in Split View is disabled while active" splitMenuDisabled true
  qp_assert "dragging a header changes the column order" columnOrderChanged true
  qp_assert "an existing target opens the shared conflict prompt" pastePromptKind fileConflict
  qp_assert "the conflict uses the shared conflict title" pastePromptTitle "This File Already Exists"
  qp_assert "the conflict prompt keeps the full filename" pastePromptValue same.txt
  qp_assert "the conflict prompt selects only the base name" pasteSelectStart 0
  qp_assert "the conflict prompt leaves the extension unselected" pasteSelectEnd 4
  qp_assert "the ordinary conflict prompt keeps Overwrite" pastePromptOverwrite true
  qp_assert "the conflict prompt carries the file icon" pastePromptIcon file
  qp_assert "the conflict prompt offers Keep Both" pastePromptAccept "Keep Both"
  qp_assert "pasting a file into its own folder prompts" samePromptKind fileConflict
  qp_assert "the same-path prompt uses the shared conflict title" samePromptTitle "This File Already Exists"
  qp_assert "the same-path prompt keeps the full filename" samePromptValue same.txt
  qp_assert "the same-path prompt hides Overwrite" samePromptOverwrite false
  qp_assert "the same-path prompt selects only the base" sameSelectStart 0
  qp_assert "the same-path prompt keeps the extension unselected" sameSelectEnd 4
  qp_assert "a drive opens the native properties popup" devicePromptKind deviceProperties
  qp_assert "the disk popup measures against the window" devicePromptWidth 760
  qp_assert "the disk popup is titled Disk properties" devicePromptTitle "Disk properties"
  qp_assert "the disk popup lays its facts out in two columns" devicePromptColumns 2
  qp_assert_match "the disk popup carries the gathered facts" devicePromptLines '^(1[0-9]|[2-9][0-9])$'
fi
unset VB_FM_SPLIT_DIR
unset VIBRANIUM_STATE
unset XDG_CONFIG_HOME
if [[ -n $OLD_STATE ]]; then export VIBRANIUM_STATE="$OLD_STATE"; fi
if [[ -n $OLD_CONFIG ]]; then export XDG_CONFIG_HOME="$OLD_CONFIG"; fi
rm -rf "$SPLIT_DIR" "$SPLIT_STATE"
SPLIT_DIR=""
SPLIT_STATE=""

# Tab chips are placed from the same live widths that animate them. A
# positioner lays children out on a later polish pass, which shows up as a gap
# or an overlap for one frame while a tab opens or the pane is resized.
TAB_STATE="$(mktemp -d "${TMPDIR:-/tmp}/vb-fm-tabs-state.XXXXXX")"
export VIBRANIUM_STATE="$TAB_STATE"
if ! qp_run "$TESTS_SHELL_DIR/suites/qml/probes/file-manager-tab-motion.qml" 25; then
  t_no "the tab-motion probe reached ##DONE##" \
    "$(printf 'probe did not finish.\n%s' "$(qp_out | tail -40)")"
else
  t_eq "the tab-motion probe ran without throwing" "" "$(qp_get probe.error)"
  qp_assert "a new tab grows from an intermediate width" tabMotionGrewMid true
  qp_assert "neighbouring tabs give the space up on the same frame" tabMotionOthersShrankMid true
  qp_assert "tab chips stay contiguous while opening" tabMotionContiguous true
  qp_assert "tab chips settle at an equal share" tabMotionSettledEqual true
  qp_assert "a closing tab leaves an animated reserve" tabCloseShrankMid true
  qp_assert "the closing reserve collapses without a gap" tabCloseReserveCollapsed true
  qp_assert "rapid create and close stays contiguous" rapidTabLayout true
  qp_assert "splitting really opened the pane" resizeSplitOpened true
  qp_assert "tabs follow the pane width while split opens" resizeTabLayout true
fi
unset VIBRANIUM_STATE
rm -rf "$TAB_STATE"

# A reopened window restores the previous session's tab order, selected tab
# and split state, and the Restore tabs switch turns that off.
SESSION_DIR="$(mktemp -d "${TMPDIR:-/tmp}/vb-fm-session-dir.XXXXXX")"
SESSION_STATE="$(mktemp -d "${TMPDIR:-/tmp}/vb-fm-session-state.XXXXXX")"
mkdir -p "$SESSION_DIR/alpha" "$SESSION_DIR/beta"
printf 'a' > "$SESSION_DIR/alpha/a.txt"
printf 'b' > "$SESSION_DIR/beta/b.txt"
export VIBRANIUM_STATE="$SESSION_STATE"
export VB_FM_SESSION_DIR="$SESSION_DIR"
if ! qp_run "$TESTS_SHELL_DIR/suites/qml/probes/file-manager-session.qml" 30; then
  t_no "the session probe reached ##DONE##" \
    "$(printf 'probe did not finish.\n%s' "$(qp_out | tail -40)")"
else
  t_eq "the session probe ran without throwing" "" "$(qp_get probe.error)"
  qp_assert "the stored session survives the window closing" sessionStored true
  qp_assert "the reopened window has both tabs" sessionTabCount 2
  qp_assert "the tab folders return in their original order" sessionTabOrder \
    "$SESSION_DIR/beta|$SESSION_DIR/alpha"
  qp_assert "the selected tab is restored" sessionActiveTab true
  qp_assert "the restored tabs keep their identities" sessionIds true
  qp_assert "split view and its tab are restored" sessionSplitRestored true
  qp_assert "the Restore tabs switch disables restoration" sessionDisabled true
fi
unset VB_FM_SESSION_DIR
unset VIBRANIUM_STATE
rm -rf "$SESSION_DIR" "$SESSION_STATE"

t_summary
