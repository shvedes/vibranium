#!/bin/bash
# Suite: File Manager startup and media preview

# Split from file-manager-surfaces so each probe group gets its own cold start
# in parallel with the others instead of queueing behind them.

source "$(dirname "${BASH_SOURCE[0]}")/../../lib/lib.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/harness.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/qmlprobe.sh"

t_init "file-manager-surfaces" "File Manager startup and media preview"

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

#!/bin/bash
# Suite: the File Manager's user-visible surfaces - startup, media preview,
# narrow layout, search, thumbnails, networks, live sizes, archive progress and
# backend lifecycle - each driven by its own offscreen Quickshell probe.
#
# Split from file-manager-ui so a failure or a hang in one surface group cannot
# hide the other, and so the two halves can run concurrently.

source "$(dirname "${BASH_SOURCE[0]}")/../../lib/lib.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/harness.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/qmlprobe.sh"

t_init "file-manager-surfaces" "File Manager preview, layout and backend lifecycle"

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
trap_add 'rm -rf "${STATE_DIR:-}" "${START_DIR:-}"; qp_teardown'

t_section "the native window opens before its contents attach"
if ! qp_run "$TESTS_SHELL_DIR/suites/qml/probes/file-manager-startup.qml" 25 "$START_DIR/screen.json"; then
  t_no "the startup probe reached ##DONE##" "$(qp_out | tail -40)"
else
  qp_assert "the cold request shows a window before the file view exists" surfaceShownDuringCompile true
  qp_assert "the cold window reserves its status bar" coldStatusBar true
  qp_assert "the cold status bar shows the running update icon" coldSpinner true
  qp_assert "the cold status bar names what is loading beside the icon" coldStatusLabel true
  qp_assert "the file view uses the same window" sameSurface true
  qp_assert "the file view attaches to the window content item" contentAttached true
  qp_assert "the startup spinner retires when the file view attaches" coldSpinnerRetired true
  qp_assert "cold content fades into the window" coldContentFaded true
  t_eq "the first content frame already has the listing" 1 "$(qp_get firstContentRows)"
  qp_assert "closing hides the window" closeHidesSurface true
  qp_assert "closing retains the compiled component" componentRetained true
  qp_assert "the warm request shows its window before the file view exists" warmRequestShowsWindow true
  qp_assert "the warm request reserves its status bar" warmLoadingBar true
  qp_assert "warm content fades in after its listing" warmContentFaded true
  qp_assert "the warm window shows its normal status bar after the fade" warmStatusBar true
  qp_assert "the warm window shows Places after the fade" warmPlaces true
  qp_assert "reopening creates a visible window with the requested rows" reopened true
  qp_assert "reopening starts a different backend process" backendRestarted true
  qp_assert "closing stops the backend process" backendStopped true
  t_note "cold content frame: $(qp_get coldContentMs) ms; warm window frame: $(qp_get warmWindowMs) ms; warm content: $(qp_get warmContentMs) ms"
fi

t_section "the preview renders native media metadata"
# Already resolved fail-closed at the top of this file; no dev fallback here.
PREVIEW_BACKEND="$VIBRANIUM_FILE_MANAGER_BACKEND"
if command -v python3 >/dev/null && command -v readelf >/dev/null &&
    readelf -d "$PREVIEW_BACKEND" 2>/dev/null | grep -q 'NEEDED.*libmediainfo'; then
  mkdir -p "$START_DIR/preview/"{audio,other} "$START_DIR/preview-state"
  python3 - "$START_DIR/preview/audio/This is a longer preview filename for resizing.wav" <<'PY'
import sys
import wave

with wave.open(sys.argv[1], "wb") as audio:
    audio.setparams((1, 2, 8000, 0, "NONE", "not compressed"))
    audio.writeframes(b"\0\0" * 8000)
PY
  # The short name proves the other side of the same rule: a label that fits
  # stops travelling. One fixture file cannot do both inside a docked pane.
  cp "$START_DIR/preview/audio/This is a longer preview filename for resizing.wav" \
    "$START_DIR/preview/audio/Clip.wav"
  touch "$START_DIR/preview/other/note.txt"
  export VB_FM_PREVIEW_DIR="$START_DIR/preview"
  export VIBRANIUM_STATE="$START_DIR/preview-state"
  if ! qp_run "$TESTS_SHELL_DIR/suites/qml/probes/file-manager-preview.qml" 25 "$START_DIR/screen.json"; then
    t_no "the media preview probe reached ##DONE##" "$(qp_out | tail -40)"
  else
    qp_assert "selecting an audio file renders its codec" selectionMedia true
    qp_assert "an overflowing preview name marquees without elision" narrowNameScrolls true
    qp_assert "widening the preview pane past the name stops the marquee" resizeStopsScroll true
    qp_assert "a preview name stops scrolling as soon as it fits" wideNameStaysStill true
    qp_assert "leaving the selected file clears its media facts" selectionCleared true
    qp_assert "restoring a tab restores its selected file metadata" restoredMedia true
    qp_assert "hiding the preview clears its media facts" hiddenMediaCleared true
    qp_assert "showing the preview again restores its media facts" reopenedPreviewMedia true
  fi
else
  t_note "The native media preview probe requires Python, readelf and a backend built with MediaInfo"
fi

t_section "the preview stays muted and the picture toggles playback"
if command -v ffmpeg >/dev/null && [[ -d "$(qmake6 -query QT_INSTALL_QML 2>/dev/null)/QtMultimedia" ]]; then
  mkdir -p "$START_DIR/video-preview" "$START_DIR/video-state"
  ffmpeg -v error -y -f lavfi -i "testsrc2=s=320x180:r=15" -t 2 -c:v mpeg4 \
    "$START_DIR/video-preview/clip.mp4"
  ffmpeg -v error -y -f lavfi -i "testsrc2=s=320x180:r=10" -t 1 \
    "$START_DIR/video-preview/anim.gif"
  cp "$START_DIR/video-preview/clip.mp4" "$START_DIR/video-preview/clip2.mp4"
  touch "$START_DIR/video-preview/note.txt"
  export VB_FM_VIDEO_DIR="$START_DIR/video-preview"
  export VIBRANIUM_STATE="$START_DIR/video-state"
  if ! qp_run "$TESTS_SHELL_DIR/suites/qml/probes/file-manager-video-preview.qml" 25 "$START_DIR/screen.json"; then
    t_no "the video preview probe reached ##DONE##" "$(qp_out | tail -40)"
  else
    qp_assert "a selected video starts playing" videoPlaying true
    qp_assert "the preview audio is muted at zero volume" videoMuted true
    qp_assert "the seek lane and its surface are present" transportFound true
    qp_assert "no volume or mute controls exist" noVolumeControls true
    qp_assert "the seek lane stays hidden without hover" seekHidden true
    qp_assert "clicking the picture pauses playback" clickPaused true
    qp_assert "clicking again resumes playback" clickResumed true
    qp_assert "the seek bar moves playback" seekApplied true
    qp_assert "leaving the video releases its player" videoReleased true
    qp_assert "a selected GIF animates in the preview" gifPlaying true
    qp_assert "the GIF preview carries multiple frames" gifAnimated true
    qp_assert "the GIF preview has no transport chrome" gifNoTransport true
    qp_assert "the GIF scales to fill the preview frame" gifFillsFrame true
    qp_assert "the GIF keeps its aspect ratio" gifAspectPreserved true
    qp_assert "leaving the GIF releases its animation" gifReleased true
    t_eq "no preview volume reaches the state file" "null" \
      "$(jq -r '.data.fileManager.previewVolume // "null"' "$START_DIR/video-state/shell.jsonc")"
    t_eq "no preview mute state reaches the state file" "null" \
      "$(jq -r '.data.fileManager.previewMuted // "null"' "$START_DIR/video-state/shell.jsonc")"
    if ! qp_run "$TESTS_SHELL_DIR/suites/qml/probes/file-manager-video-relaunch.qml" 25 "$START_DIR/screen.json"; then
      t_no "the relaunch probe reached ##DONE##" "$(qp_out | tail -40)"
    else
      qp_assert "a relaunch still starts muted" relaunchMuted true
    fi
  fi
else
  t_note "The video preview probe requires ffmpeg and the QtMultimedia QML module"
fi

t_summary
