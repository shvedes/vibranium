#!/bin/bash
# Suite: mpd-lyrics-panel - the shared kit LyricsPanel in embedded
# (MPD Player) mode owns its slide presentation from lyricsVisible:
# closing keeps the panel presented and painted while it slides
# out over the view beneath, unpresenting only on the slide
# animation's completion edge.

source "$(dirname "${BASH_SOURCE[0]}")/../../lib/lib.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/harness.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/qmlprobe.sh"

t_init "mpd-lyrics-panel" "Embedded LyricsPanel slides out over the host view on close"
require_qs
trap_add qp_teardown
if ! qp_run "$TESTS_SHELL_DIR/suites/qml/probes/mpd-lyrics-panel.qml" 30; then
  t_no "the probe reached ##DONE##" "$(printf 'the probe did not finish.\n%s' "$(qp_out)")"
  t_summary
  exit $?
fi

t_section "open presentation"
qp_assert "panel presents at slide 1 when lyrics are shown" open.present true
qp_assert "initial slide is fully in" open.slide 1

t_section "close presentation"
qp_assert "mid-slide sample was taken" close.midSampled true
qp_assert "panel stays presented during slide-out" close.presentDuring true
qp_assert "panel stays visible during slide-out" close.visibleDuring true
qp_assert "panel unpresents on slide completion" close.unpresented true
qp_assert "slide lands at zero" close.finalSlide 0

t_section "reopen presentation"
qp_assert "panel presents during slide-in" reopen.presented true
qp_assert "reopen slide completes" reopen.done true

t_section "controller overlay state"
qp_assert "real controller constructs" ctrl.created true
qp_assert "lyrics start closed" ctrl.initialClosed true
qp_assert "toggle opens the overlay" ctrl.toggleOpens true
qp_assert "opening does not change the view" ctrl.viewUnchangedOnOpen true
qp_assert "navigating closes the overlay" ctrl.navCloses true
qp_assert "navigation lands on the new view" ctrl.viewAfterNav search
qp_assert "closeLyrics closes the overlay" ctrl.closeLyrics true

t_summary
