#!/bin/bash
# Suite: list-retarget-tween - mutating a running tween's `to` vs reseating.
#
# List.qml carried two contradictory claims: pursue bent its running
# tween by writing scrollAnim.to mid-flight, while the follow retarget in
# onContentHeightChanged stated this engine captures endpoints at start,
# so mutating `to` is ignored and only a reseat bends the flight. The
# probe settles it on an isolated contentY-like property, Timer-sampled
# like probes/ui.qml: leg A rewrites `to` mid-flight (pursue's pattern),
# leg B reseats from the current value (seatTo's pattern). The verdicts
# are read off the landed values, not off `to` read back mid-flight.

source "$(dirname "${BASH_SOURCE[0]}")/../../../../../../../tests/shell/lib/lib.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../../../../../../../tests/shell/lib/harness.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../../../../../../../tests/shell/lib/qmlprobe.sh"

t_init "list-retarget-tween" "tween retarget: to-mutation ignored, reseat bends"

require_qs

trap_add qp_teardown
if ! qp_run "$TESTS_SHELL_DIR/fixtures/qml/probes/list-retarget-tween.qml" 25; then
  t_no "the probe reached ##DONE##" "$(printf 'the probe did not finish.\n%s' "$(qp_out)")"
  t_summary
  exit $?
fi

t_eq "the probe ran without throwing" "none" "$(qp_get probe.error)"

t_section "mutating to mid-flight (pursue's old bend) is ignored"
qp_assert "the tween was running when to was rewritten" a.mutate.running true
qp_assert "the readback shows the new to, which is the false evidence" a.mutate.toAfter 300
qp_assert "and the tween landed on the OLD target anyway" a.final 100
qp_assert "so the verdict is continues-to-old" a.verdict continues-to-old
qp_assert "and it finished rather than stopping" a.finished true

t_section "reseating from the current value bends to the new target"
# Mid-flight is the contract (strictly between start and the old
# target), not an exact sample: the reseat turn's wall-clock position
# varies under load (10.0 nominal, 10.1 measured at 16 jobs).
t_true "the reseat took off from a mid-flight value" \
  awk -v v="$(qp_get b.reseat.atValue)" 'BEGIN { exit !(v > 0 && v < 50) }'
t_eq "and the reseat starts from exactly that value" "$(qp_get b.reseat.atValue)" "$(qp_get b.reseat.from)"
qp_assert "with the new target" b.reseat.to 300
qp_assert "and the tween landed on it" b.final 300
qp_assert "so the verdict is bends-to-new" b.verdict bends-to-new
qp_assert "and it finished rather than stopping" b.finished true

t_note "sampled leg A (mutate): $(qp_get a.samples)"
t_note "sampled leg B (reseat): $(qp_get b.samples)"

t_summary
