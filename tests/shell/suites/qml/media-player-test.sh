#!/bin/bash
# Suite: media-player - the QML backend client and preview queue against
# the real vb-media-player binary, headlessly.

source "$(dirname "${BASH_SOURCE[0]}")/../../lib/lib.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/harness.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/qmlprobe.sh"

t_init "media-player" "backend client and preview queue against vb-media-player"

require_qs
require_tools python3 ffmpeg
# Runner resolves this backend only via the declared media-player
# artifact (fail-closed below if unset); VB_TEST_RUN_ID is set only by
# the runner. Direct runs keep the legacy dev-build fallback.
if [[ -z ${VB_TEST_RUN_ID:-} ]]; then
  export VIBRANIUM_MEDIA_PLAYER_BACKEND="${VIBRANIUM_MEDIA_PLAYER_BACKEND:-$VIBRANIUM_DIR/native/apps/media-player/build/bin/vb-media-player}"
elif [[ -z ${VIBRANIUM_MEDIA_PLAYER_BACKEND:-} ]]; then
  t_block "vb-media-player: declared artifact env VIBRANIUM_MEDIA_PLAYER_BACKEND unset under runner"
fi
[[ -x "$VIBRANIUM_MEDIA_PLAYER_BACKEND" ]] || t_block "vb-media-player is not built; run make -C native/apps/media-player first"

FIX="$(mktemp -d "${TMPDIR:-/tmp}/vb-mp-qml.XXXXXX")"
CACHE="$(mktemp -d "${TMPDIR:-/tmp}/vb-mp-qml-cache.XXXXXX")"
trap_add 'rm -rf "$FIX" "$CACHE"; qp_teardown'

ffmpeg -nostdin -loglevel error -y -f lavfi -i "testsrc2=size=320x240:rate=30:duration=6" \
  -c:v libx264 -preset ultrafast -crf 23 -g 60 -pix_fmt yuv420p -an "$FIX/v.mp4" || t_block "fixture encode failed"
export MP_TEST_VIDEO="$FIX/v.mp4" MP_TEST_AUDIO="$FIX/v.mp4"
export VIBRANIUM_CACHE="$CACHE"

if ! qp_run "$TESTS_SHELL_DIR/suites/qml/probes/media-player.qml" 40; then
  t_no "the media-player probe reached ##DONE##" "$(printf 'probe did not finish.\n%s' "$(qp_out | tail -40)")"
else
  t_eq "backend became ready" "true" "$(qp_get backend_ready)"
  t_eq "probe answered fps" "30" "$(qp_get probe_fps)"
  t_eq "probe answered duration" "6000" "$(qp_get probe_duration)"
  t_match "strip sheet is a cache file" '^file://' "$(qp_get strip_url)"
  t_match "overview sheet is a cache file" '^file://' "$(qp_get overview_url)"
  t_match "still is a cache file" '^file://' "$(qp_get still_url)"
  t_eq "sheet image decodes" "true" "$(qp_get sheet_image_ready)"
fi

t_summary
