#!/bin/bash

source "$(dirname "${BASH_SOURCE[0]}")/../../lib/lib.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/harness.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/qmlprobe.sh"

t_init "yt-music-sticky-title" "the same heading follows scroll and lands in the measured bar slot"
require_qs

if qp_run "$TESTS_SHELL_DIR/suites/qml/probes/yt-music-sticky-title.qml" 15; then
  qp_assert "all page and artist variants pass scroll, reversal and resize checks" samples 77
  qp_assert "hero meta lines share one text size" meta.sameSize true
  qp_assert "the artist line scales with the hero meta text" meta.artistScaleMatches true
  qp_assert "the delete playlist trash icon is red" delete.iconRed true
  qp_assert "delete playlist is a two-stage confirm" delete.twoStage true
  qp_assert "the detail save state derives from library membership" detail.savedFromWarmList true
else
  t_no "all title geometry samples passed" "$(qp_out | tail -12)"
fi

t_summary
