#!/bin/bash

source "$(dirname "${BASH_SOURCE[0]}")/../../lib/lib.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/harness.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/qmlprobe.sh"

t_init "yt-music-lyrics-glide" "the current-line switch glides: intermediate scale samples and stepped contentY, not a one-frame jump"
require_qs
require_tools python3

WORK="$(mktemp -d "${TMPDIR:-/tmp}/vb-yt-glide.XXXXXX")"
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

if qp_run "$TESTS_SHELL_DIR/suites/qml/probes/yt-music-lyrics-glide.qml" 30; then
  qp_assert "probe did not error" probe.error ""
  qp_assert "the pane reached a ready sheet" glide.paneReady true
  qp_assert "the transcript view was found" glide.viewFound true
  qp_assert "both cue delegates were found" glide.linesFound true
  qp_assert "animations are on in the probe" glide.animOn true
  qp_assert "reopening the same sheet arms gliding without a manual scroll" glide.reopenFollowReady true
  qp_assert "a playback anchor does not jump past the next cue" glide.anchorStayedBelowCue true
  qp_assert "the switch passes through intermediate scales and stepped scroll" glide.smoothSwitch true
  first_frame="$XDG_RUNTIME_DIR/lyrics-glide-0.png"
  second_frame="$XDG_RUNTIME_DIR/lyrics-glide-1.png"
  if [[ -s $first_frame && -s $second_frame ]] && ! cmp -s "$first_frame" "$second_frame"; then
    t_ok "rendered transcript pixels change during the glide" ""
  else
    t_no "rendered transcript pixels change during the glide" "Intermediate captures are missing or identical"
  fi
  qp_assert "the incoming line settles at full scale" glide.settledFullScale true
  qp_assert "the outgoing first line scales down gradually" glide.outgoingIntermediate true
  qp_assert "cue changes keep both lines' font metrics stable" glide.stableFontMetrics true
  qp_assert "the cue under the playhead is the second line" glide.current 1
else
  t_no "lyrics-glide probe completed" "$(qp_out | tail -30)"
fi

t_summary
