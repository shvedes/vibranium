#!/bin/bash

source "$(dirname "${BASH_SOURCE[0]}")/../../lib/lib.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/harness.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/qmlprobe.sh"

t_init "yt-music-artwork-retry" "artwork failures, empty replies, disconnects and vanished cache files retry until every visible card decodes"
require_qs
require_tools python3

WORK="$(mktemp -d "${TMPDIR:-/tmp}/vb-yt-artwork.XXXXXX")"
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

if qp_run "$TESTS_SHELL_DIR/suites/qml/probes/yt-music-artwork-retry.qml" 60; then
  qp_assert "probe did not error" probe.error ""
  qp_assert "cards recover from the opening failures" art.initialReady true
  qp_assert "error-reply card decodes after retry" art.card0Ready true
  qp_assert "empty-reply card decodes after retry" art.card1Ready true
  qp_assert "disconnect card decodes after reconnect" art.card2Ready true
  qp_assert "vanish card decodes before the delete" art.card3Ready true
  qp_assert "track row decodes after retry" art.rowReady true
  qp_assert "fresh row recovers from the deleted cached file" art.vanishAgainReady true
  qp_assert "first vanish card recovers with it" art.vanishFirstReady true
  qp_assert "every visible card ends decoded" art.allReady true
  qp_assert_match "error artwork was requested again" art.requestsError "^[2-9][0-9]*$"
  qp_assert_match "empty artwork was requested again" art.requestsEmpty "^[2-9][0-9]*$"
  qp_assert_match "disconnect artwork was requested again" art.requestsDisconnect "^[2-9][0-9]*$"
  qp_assert_match "row artwork was requested again" art.requestsRowError "^[2-9][0-9]*$"
  qp_assert_match "vanish artwork was re-requested after invalidation" art.requestsVanish "^[3-9][0-9]*$|^[0-9]{2,}$"
  qp_assert "queue title column fills to the duration with no dead lane" queue.titleWidth 304
  qp_assert "queue rows carry no download button" queue.downloadHidden true
  qp_assert "no hover remove button on queue artwork" queue.hoverRemoveAbsent true
  qp_assert "first fade cover lands" fade.firstLanded true
  qp_assert "track switch artwork fades in mid-flight" fade.midSeen true
  qp_assert "outgoing cover stays latched during the fade" fade.midSettledOld true
  qp_assert "incoming cover settles after the fade" fade.settledTall true
  qp_assert "artwork zooms through intermediate scales" zoom.midSeen true
  qp_assert "artwork reaches the zoomed scale" zoom.fullSeen true
  qp_assert "artwork zooms back on unhover" zoom.backSeen true
  qp_assert "the strip blur zooms with the cover" zoom.stripMatches true
else
  t_no "artwork retry probe completed" "$(qp_out | tail -30)"
fi

t_summary
