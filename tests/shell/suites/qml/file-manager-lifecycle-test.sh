#!/bin/bash
# Suite: File Manager networks, archive progress and backend lifecycle

# Split from file-manager-surfaces so each probe group gets its own cold start
# in parallel with the others instead of queueing behind them.

source "$(dirname "${BASH_SOURCE[0]}")/../../lib/lib.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/harness.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/qmlprobe.sh"

t_init "file-manager-lifecycle" "File Manager networks, archive progress and backend lifecycle"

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

t_section "network drives in the sidebar"
NETWORK_STATE="$(mktemp -d "${TMPDIR:-/tmp}/vb-fm-network.XXXXXX")"
export VIBRANIUM_STATE="$NETWORK_STATE"
if ! qp_run "$TESTS_SHELL_DIR/suites/qml/probes/file-manager-networks.qml" 25; then
  t_no "the network probe reached ##DONE##" \
    "$(printf 'probe did not finish.\n%s' "$(qp_out | tail -40)")"
else
  t_eq "the network probe ran without throwing" "" "$(qp_get probe.error)"
  qp_assert "NETWORKS is a permanent sidebar section" networkSection true
  qp_assert "connected and saved drives render as rows" networkRowCount 2
  qp_assert "network rows use the link glyph" networkRowIcons true
  qp_assert "saved and live rows merge without duplicates" networkRowsMergeLiveAndPinned true
  qp_assert "the backend scheme list includes MTP" networkSchemeList true
  qp_assert "an unmounted phone offers Connect" phoneAdvertisedUnmounted true
  qp_assert "network folders leave permission checks to the server" networkFolderPermissionIsServerOwned true
  qp_assert "the path bar uses the network icon" pathUsesNetworkIcon true
  qp_assert "an MTP phone uses the phone glyph in the sidebar and path bar" smartphoneUsesPhoneGlyph true
  qp_assert "cameras and shares keep their own glyphs" cameraAndShareKeepTheirOwnGlyphs true
  qp_assert "the NETWORKS header fades into an add action" networkHeaderDynamicTitle true
  qp_assert "the add action is hover-driven and menus are gone" networkHeaderHoverAction true
  qp_assert "clicking the add action opens the network dialog" networkHeaderOpensAdd true
  qp_assert "the address example rotates without editing the typed text" networkPlaceholderRotates true
  qp_assert "the address example slides on the calm motion token" networkPlaceholderCalmSwap true
  qp_assert "the address example stops when the dialog closes" networkPlaceholderStopsWhenClosed true
  qp_assert "a multi-selection starts as a group" selectionStartedAsGroup true
  qp_assert "a plain click collapses it to one row" selectionCollapsedToOne true
  qp_assert "the network dialog has name, address and credential fields" networkDialogFields true
  qp_assert "the password field is masked and sensitive" networkDialogMasksPassword true
  qp_assert "the address field follows live URI syntax rules" networkAddressSyntaxRules true
  qp_assert "the address field rejects unknown protocols" networkAddressRejectsUnknownProtocol true
  qp_assert "a diverged scheme marks the field red" networkAddressMarksDivergedScheme true
  qp_assert "an invalid address marks the field red" networkAddressMarksInvalid true
  qp_assert "a missing authority is invalid" networkAddressMarksMissingHost true
  qp_assert "fixing the address clears the error" networkAddressClearsWhenValid true
  qp_assert "saved network rows carry Edit and the short Unpin" networkMenuEditsSaved true
  qp_assert "connected network rows carry Disconnect and Properties" networkMenuEditsConnected true
  qp_assert "Disconnect uses the broken-link glyph" networkMenuDisconnectIcon true
  qp_assert "live-only rows carry Disconnect and Pin" networkMenuActionsConnected true
  qp_assert "offline rows do not offer Disconnect" networkMenuHidesDisconnectWhenOffline true
  qp_assert "network Properties shows the known fields" networkPropertiesPopup true
  qp_assert "network Properties never echoes a password" networkPropertiesRedactsPassword true
  qp_assert "statusbar network folders use the link glyph" networkStatusLinkIcon true
  qp_assert "Edit opens with the saved drive's data" networkEditPrefillSaved true
  qp_assert "Edit opens with a live drive's data" networkEditPrefillLive true
  qp_assert "saving a live drive's edit pins it" networkEditPinsConnected true
  qp_assert "editing a saved drive renames it" networkEditRenamesPinnedRow true
  qp_assert "authentication reuses the network dialog" networkAuthDialog true
  qp_assert "a connected drive can be pinned" networkPinAddsSavedDrive true
  qp_assert "a saved drive can be unpinned" networkUnpinRemovesSavedDrive true
  qp_assert "the section reports the missing-GVfs state" networkDisablesWithMissingGvfs true
  qp_assert "the section shows its reading row before the inventory arrives" networkNoticeWhileReading true
  qp_assert "the loaded empty state replaces the reading row in place" networkNoticeAfterLoad true
  qp_assert "an empty section offers a ghost placeholder" networkEmptyPlaceholder true
  qp_assert "the empty placeholder has a normal row height" networkEmptyPlaceholderSized true
  qp_assert "the placeholder folds away when a network appears" networkPlaceholderRemoved true
fi
unset VIBRANIUM_STATE
rm -rf "$NETWORK_STATE"

t_section "rename entry"
RENAME_STATE="$(mktemp -d "${TMPDIR:-/tmp}/vb-fm-rename.XXXXXX")"
export VIBRANIUM_STATE="$RENAME_STATE"
if ! qp_run "$TESTS_SHELL_DIR/suites/qml/probes/file-manager-rename.qml" 25; then
  t_no "the rename probe reached ##DONE##" \
    "$(printf 'probe did not finish.\n%s' "$(qp_out | tail -40)")"
else
  t_eq "the rename probe ran without throwing" "" "$(qp_get probe.error)"
  qp_assert "the details label is on screen" details.labelFound true
  qp_assert "details rename keeps the name on its line" details.aligned true
  qp_assert "details rename preselects the name without the extension" details.baseSelected true
  qp_assert "the list label is on screen" list.labelFound true
  qp_assert "list rename keeps the name on its line" list.aligned true
  qp_assert "list rename preselects the name without the extension" list.baseSelected true
  qp_assert "the icon label is on screen" icons.labelFound true
  qp_assert "icon rename keeps the name on its line" icons.aligned true
  qp_assert "icon rename preselects the name without the extension" icons.baseSelected true
  qp_assert "a dotfile is preselected whole" baseLengthDotfile true
  qp_assert "only the last extension stays out of the selection" baseLengthLastExtension true
  qp_assert "a name without an extension is preselected whole" baseLengthNoExtension true
fi
unset VIBRANIUM_STATE
rm -rf "$RENAME_STATE"

t_section "file sizes update while the writer is open"
if [[ -x "$VIBRANIUM_FILE_MANAGER_BACKEND" ]]; then
  STATE_DIR="$(mktemp -d "${TMPDIR:-/tmp}/vb-fm-live-size.XXXXXX")"
  mkdir -p "$STATE_DIR/state" "$STATE_DIR/files"
  touch "$STATE_DIR/files/growing.txt"
  truncate -s 2048 "$STATE_DIR/files/other.txt"
  if VIBRANIUM_STATE="$STATE_DIR/state" VB_FM_LIVE_SIZE_DIR="$STATE_DIR/files" \
      qp_run "$TESTS_SHELL_DIR/suites/qml/probes/file-manager-live-size.qml" 25 "$START_DIR/screen.json"; then
    qp_assert "details, selection and folder totals update in both panes" sizesUpdated true
    qp_assert "metadata changes keep both directory listings in place" listingPreserved true
    qp_assert "live size changes preserve the selected filename label" selectionLabelStable true
  else
    t_no "file sizes update live" "$(qp_out | tail -30)"
  fi
  rm -rf "$STATE_DIR"
  STATE_DIR=""
else
  t_skip "file sizes update live" "native backend unavailable"
fi

t_section "archive work stays in the background"
# Already resolved fail-closed at the top of this suite; no dev fallback here.
ARCHIVE_UI_BACKEND="$VIBRANIUM_FILE_MANAGER_BACKEND"
if [[ -x "$ARCHIVE_UI_BACKEND" ]] && command -v cc >/dev/null && pkg-config --exists libarchive; then
  STATE_DIR="$(mktemp -d "${TMPDIR:-/tmp}/vb-fm-archive-ui.XXXXXX")"
  mkdir -p "$STATE_DIR/state" "$STATE_DIR/files/copies"
  truncate -s 256K "$STATE_DIR/files/source.bin"
  touch "$STATE_DIR/gate"
  if cc -shared -fPIC -o "$STATE_DIR/stall.so" \
      "$TESTS_SHELL_DIR/suites/static/fixtures/file-manager-archive-stall.c" \
      $(pkg-config --cflags libarchive) -ldl &&
      LD_PRELOAD="$STATE_DIR/stall.so" VIBRANIUM_STATE="$STATE_DIR/state" \
      VIBRANIUM_FILE_MANAGER_BACKEND="$ARCHIVE_UI_BACKEND" VB_FM_ARCHIVE_UI_ROOT="$STATE_DIR/files" \
      VB_FM_ARCHIVE_GATE="$STATE_DIR/gate" VB_FM_ARCHIVE_ENTERED="$STATE_DIR/entered" \
      qp_run "$TESTS_SHELL_DIR/suites/qml/probes/file-manager-archive-concurrent.qml" 25; then
    if qp_probe_ran skipped; then
      t_note "$(qp_get skipped)"
    else
      t_eq "the foreground input, copy, reopen and cancellation probe ran without throwing" "" "$(qp_get probe.error)"
      qp_assert "a staged archive appears in the listing while the codec is held" outputVisibleWhileWriting true
      qp_assert "only the staged icon box displays the checkerboard" outputCheckerboard true
      qp_assert "the published archive fades to full opacity under motion policy" outputFaded true
      qp_assert "archive work leaves the File Manager usable" concurrentArchive passed
    fi
  else
    t_no "archive work leaves the File Manager usable" "$(qp_out | tail -30)"
  fi
else
  t_note "The concurrent archive probe requires the native backend and libarchive development files"
fi
# STATE_DIR is reused by the next section, so release this one now instead of
# letting the exit trap see only the final value.
rm -rf "$STATE_DIR"
STATE_DIR=""

t_section "backend lifecycle and close protection"
STATE_DIR="$(mktemp -d "${TMPDIR:-/tmp}/vb-fm-close.XXXXXX")"
cp "$TESTS_SHELL_DIR/suites/qml/probes/file-manager-lifecycle-backend.py" "$STATE_DIR/backend"
chmod +x "$STATE_DIR/backend"
if VIBRANIUM_STATE="$STATE_DIR" VIBRANIUM_FILE_MANAGER_BACKEND="$STATE_DIR/backend" \
    qp_run "$TESTS_SHELL_DIR/suites/qml/probes/file-manager-lifecycle.qml" 25 "$START_DIR/screen.json"; then
  t_eq "the lifecycle probe ran without throwing" "" "$(qp_get probe.error)"
  qp_assert "startup printer discovery produces the print menu entries" \
    printStartup true
  qp_assert "all mutations guard close and only confirmed close drains and stops" lifecycle passed
else
  t_no "the lifecycle probe reached ##DONE##" "$(qp_out | tail -40)"
fi

t_summary
