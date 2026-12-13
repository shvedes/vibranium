#!/bin/bash
# Suite: mpd-lyrics-external - LyricsPane under externally managed acquisition.
#
# The MPD Player backend is the sole lyrics acquisition owner for its
# window: the shared LyricsPane runs with externalLyrics=true, consumes
# the owner's pending/ready/none/error state, and must never issue its
# own LRCLIB request. The probe constructs the real pane offscreen with
# a fake player and drives the state machine: pending stays loading
# with no request object, ready applies the seeded NowPlaying cache,
# none reports absent, and error falls back to embedded player metadata
# text. Autonomous pane mode (other consumers) is covered by the other
# lyrics suites.

source "$(dirname "${BASH_SOURCE[0]}")/../../lib/lib.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/harness.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/qmlprobe.sh"

t_init "mpd-lyrics-external" "LyricsPane under externally managed acquisition (MPD Player)"
require_qs
trap_add qp_teardown
if ! qp_run "$TESTS_SHELL_DIR/suites/qml/probes/mpd-lyrics-external.qml" 30; then
  t_no "the probe reached ##DONE##" "$(printf 'the probe did not finish.\n%s' "$(qp_out)")"
  t_summary
  exit $?
fi

t_section "pending: no pane-issued request"
qp_assert "pane stays loading while owner pending" "pending.status" "loading"
qp_assert "pane issued no request object" "pending.requestNull" "true"

t_section "ready: seeded cache applied"
qp_assert "pane reports ready" "ready.status" "ready"
qp_assert "seeded lines applied" "ready.lines" "1"
qp_assert "seeded line text shown" "ready.firstText" "seeded line"

t_section "none and error states"
qp_assert "pane reports none" "none.status" "none"
qp_assert "error falls back to embedded metadata text" "error.status" "ready"
qp_assert "embedded fallback lines applied" "error.lines" "2"

t_summary
