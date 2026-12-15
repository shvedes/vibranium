#!/bin/bash

source "$(dirname "${BASH_SOURCE[0]}")/../../lib/lib.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/harness.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/qmlprobe.sh"

t_init "yt-music-album-discs" "multi-disc albums show Disc headings and per-disc numbers from albumDiscs against the fake backend"
require_qs
require_tools python3

WORK="$(mktemp -d "${TMPDIR:-/tmp}/vb-yt-discs.XXXXXX")"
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

if qp_run "$TESTS_SHELL_DIR/suites/qml/probes/yt-music-album-discs.qml" 30; then
  qp_assert "probe did not error" probe.error ""
  qp_assert "the album's disc layout arrives" discs.layout "3+2"
  qp_assert "each disc gets a heading" discs.headers "Disc 1|Disc 2"
  qp_assert "rows are numbered within their disc" discs.numbers "1,2,3,1,2"
  qp_assert "tracks carry their disc" discs.trackDiscs "1,1,1,2,2"
  qp_assert "tracks carry the per-disc number" discs.trackNumbers "1,2,3,1,2"
  qp_assert "a sorted view drops the disc headings" discs.sortedHeaders ""
  qp_assert "an album without a layout shows no headings" plain.headers ""
  qp_assert "an album without a layout has none" plain.layout 0
else
  t_no "album-discs probe completed" "$(qp_out | tail -40)"
fi

t_summary
