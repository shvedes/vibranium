#!/bin/bash
# Suite: yt-music-residency - frontend model residency bounds.
#
# Drives the real YtMusic controller against a fake protocol-1
# backend on a PRIVATE socket (this suite never launches the
# installed daemon and never touches the live session socket):
# 8 search pages (730 unique items, overlapping pages) must leave
# searchItems at the 500-item resident cap with the continuation
# consumed; 5 playlist pages (2500 items) must leave detailTracks
# at the 2000-item window. Trimming drops the oldest items only;
# continuation ownership stays in the controller.

RUNNER_RESULTS="${SHELL_TEST_RESULTS:-}"

source "$(dirname "${BASH_SOURCE[0]}")/../../lib/lib.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/harness.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/qmlprobe.sh"

t_init "yt-music-residency" "the YT Music controller bounds search/detail residency while pagination continues"

require_qs
require_tools mktemp rm mkdir grep python3

WORK="$(mktemp -d "${TMPDIR:-/tmp}/vb-shell-yt-residency.XXXXXX")"
ISOLATION="$WORK/env"
mkdir -p "$ISOLATION/config" "$ISOLATION/state/vibranium" \
  "$ISOLATION/cache/vibranium" "$ISOLATION/data" "$ISOLATION/run/vibranium"
export XDG_RUNTIME_DIR="$ISOLATION/run"
export XDG_CONFIG_HOME="$ISOLATION/config"
export XDG_STATE_HOME="$ISOLATION/state"
export XDG_CACHE_HOME="$ISOLATION/cache"
export XDG_DATA_HOME="$ISOLATION/data"
export VIBRANIUM_STATE="$ISOLATION/state/vibranium"
export VIBRANIUM_CACHE="$ISOLATION/cache/vibranium"
export VIBRANIUM_RUNTIME="$ISOLATION/run"
# The daemon launcher must never fire in tests: point it at /bin/true.
# The fake backend below owns the private socket outright.
export VIBRANIUM_YT_MUSIC_BACKEND=/bin/true

FAKE_PID=""
cleanup() {
  if [[ -n ${FAKE_PID:-} ]]; then
    kill "$FAKE_PID" 2>/dev/null || true
    wait "$FAKE_PID" 2>/dev/null || true
  fi
  qp_teardown
  if [[ -n ${WORK:-} && -d $WORK ]]; then rm -rf "$WORK"; fi
  if [[ -z $RUNNER_RESULTS && -n ${SHELL_TEST_RESULTS:-} ]]; then
    rm -f "$SHELL_TEST_RESULTS"
  fi
}
trap_add cleanup

python3 "$TESTS_SHELL_DIR/suites/qml/probes/yt-music-fake-backend.py" \
  "$ISOLATION/run/vibranium/yt-music.sock" &
FAKE_PID=$!
for _ in $(seq 1 50); do
  if [[ -S $ISOLATION/run/vibranium/yt-music.sock ]]; then break; fi
  sleep 0.1
done

_QP_CFG="$(qp_setup)"

t_section "the probe reaches ##DONE## against the fake private backend"
if ! qp_run "$TESTS_SHELL_DIR/suites/qml/probes/yt-music-residency.qml" 150; then
  t_no "the residency probe reached ##DONE##" "$(printf 'probe did not finish.\n%s' "$(qp_out | tail -30 | tr '\t' ' ')")"
  t_summary
  exit $?
fi
qp_assert "the probe itself did not error" probe.error ""

t_section "playback intents follow the backend's provider capabilities"
qp_assert "playback is enabled while capabilities allow it" gate.canPlayBefore true
qp_assert "a capability denial is explained to the user" gate.notice true
qp_assert "no playback intent reaches a backend that denies playback" gate.sent 0
qp_assert "rows the provider marks unplayable cannot be queued" gate.unplayableQueueable false
qp_assert "playable rows remain queueable" gate.playableQueueable true

t_section "search residency is bounded while pagination completes"
qp_assert "all 8 search pages were fetched" search.pagesFetched 8
qp_assert "resident search items are capped at 500" search.count 500
qp_assert "oldest items were trimmed (first retained is unique index 230)" search.firstId search-230
qp_assert "newest item is retained" search.lastId search-729
qp_assert "continuation was consumed to exhaustion" search.continuation ""

t_section "detail residency is bounded while pagination completes"
qp_assert "all 5 playlist pages were fetched" detail.pagesFetched 5
qp_assert "resident detail tracks are capped at 2000" detail.count 2000
qp_assert "oldest detail items were trimmed" detail.firstId pl-500
qp_assert "newest detail item is retained" detail.lastId pl-2499

t_section "private socket isolation"
qp_assert "the frontend used the suite-private socket" socket.path "$ISOLATION/run/vibranium/yt-music.sock"
t_eq "the suite uses an inert backend launcher" "$VIBRANIUM_YT_MUSIC_BACKEND" "/bin/true"

t_summary
