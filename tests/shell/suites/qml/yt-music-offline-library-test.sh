#!/bin/bash

source "$(dirname "${BASH_SOURCE[0]}")/../../lib/lib.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/harness.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/qmlprobe.sh"

t_init "yt-music-offline-library" "downloads and the Local tab use the backend data and events"
require_qs
require_tools python3

WORK="$(mktemp -d "${TMPDIR:-/tmp}/vb-yt-local.XXXXXX")"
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

if qp_run "$TESTS_SHELL_DIR/suites/qml/probes/yt-music-offline-library.qml" 20; then
  qp_assert "progress updates the same download row without refetching" downloads.progress true
  qp_assert "Local navigates back, passes target and plays complete tracks" local.navigation true
  qp_assert "detail Download button binds live per-collection progress" collections.download true
else
  t_no "offline library probe completed" "$(qp_out | tail -20)"
fi

t_summary
