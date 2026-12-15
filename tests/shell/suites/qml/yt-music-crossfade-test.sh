#!/bin/bash

source "$(dirname "${BASH_SOURCE[0]}")/../../lib/lib.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/harness.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/qmlprobe.sh"

t_init "yt-music-crossfade" "the PLAYBACK crossfade slider commits once on release and refuses inline without moving"
require_qs
require_tools python3

WORK="$(mktemp -d "${TMPDIR:-/tmp}/vb-yt-xfade.XXXXXX")"
export XDG_RUNTIME_DIR="$WORK/run"
export VIBRANIUM_YT_MUSIC_BACKEND=/bin/true
mkdir -p "$XDG_RUNTIME_DIR/vibranium"
SOCKET="$XDG_RUNTIME_DIR/vibranium/yt-music.sock"

python3 "$TESTS_SHELL_DIR/suites/qml/probes/yt-music-fake-backend.py" "$SOCKET" &
FAKE_PID=$!
cleanup() {
  kill "$FAKE_PID" 2>/dev/null || true
  wait "$FAKE_PID" 2>/dev/null || true
  qp_teardown
  rm -rf "$WORK"
}
trap_add cleanup

for _ in $(seq 1 50); do
  [[ -S $SOCKET ]] && break
  sleep 0.1
done

if qp_run "$TESTS_SHELL_DIR/suites/qml/probes/yt-music-crossfade.qml" 45; then
  qp_assert "probe did not error" probe.error ""
  qp_assert "the crossfade slider exists" xfade.found true
  qp_assert "the slider commits on release only" xfade.commitOnRelease true
  qp_assert "the slider spans 0..12 in 0.5 steps" xfade.range "0|12|0.5"
  qp_assert "the initial confirmed value is off" xfade.initialValue 0
  qp_assert "zero reads as Off" xfade.initialReadout "Off"
  qp_assert "a confirmed 4.5 reads in seconds" xfade.confirmed45Readout "4.5 s"
  qp_assert "a confirmed 4.5 binds the slider" xfade.confirmed45Value 4.5
  qp_assert "one release writes once" xfade.writeCountDelta 1
  qp_assert "the written value confirms" xfade.afterWriteValue 6
  qp_assert "the readout follows the confirmed write" xfade.afterWriteReadout "6.0 s"
  qp_assert "a refusal shows the backend message inline" xfade.errorText "crossfadeSec must be a number of seconds from 0 (off) to 12."
  qp_assert "a refusal restores the confirmed value" xfade.valueAfterRefusal 6
  qp_assert "a refusal restores the confirmed readout" xfade.readoutAfterRefusal "6.0 s"
  qp_assert "the retry confirms the new value" xfade.retryValue 9
  qp_assert "the retry readout follows" xfade.retryReadout "9.0 s"
  qp_assert "the playback bar shows no crossfading hint" xfade.hintVisible false
  qp_assert "the volume lane is longer" vol.laneWidth 168
  qp_assert "the volume lane stays inside the right cluster" vol.fitsCluster true
  qp_assert "the volume lane is thicker" vol.laneHeight 10
  qp_assert "the window minimum fits the playback bar" win.minimumWidth 1080
  qp_assert "signed-in title accents the user name" acct.titleMarkupOk true
  qp_assert "cookie field aligns with the status text" acct.cookieAligns true
  qp_assert "the elapsed fill becomes the barber pole while seeking ahead" buf.poleVisible true
  qp_assert "the fill fades out under the pole" buf.fillFaded true
  qp_assert "the seek track bed is elevated" buf.trackElevated true
  qp_assert "the buffered span paints ahead of the elapsed fill" buf.bufferedVisible true
  qp_assert "the buffered end tracks position plus bufferedMs" buf.bufferedEnd 80
  qp_assert "the buffered end latches within the buffered span" buf.bufferedLatched 80
  qp_assert "an abrupt seek moves the elapsed bar instantly" buf.instantSeekPosition 120
  qp_assert "an episode title is not a link" buf.titleDestKind ""
  qp_assert "the podcast name routes to the podcast page" buf.podcastRoutePage podcast
  qp_assert "a playing-intent load keeps the pause glyph" buf.playGlyphWhileBuffering pause
  qp_assert "the transport button is inert while loading" buf.playActionableWhileBuffering false
else
  t_no "crossfade probe completed" "$(qp_out | tail -30)"
fi

t_summary
