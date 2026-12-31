#!/bin/bash
# Suite: common/ui/WheelBoost.qml - wheel intake for mice and touchpads.
#
# A discrete mouse notch tweens by the pane step, while a touchpad
# stroke (small angle deltas beside surface-unit pixel deltas on
# Wayland) must travel by the same step-normalized angle rule: taking
# its pixelDelta literally moved a whole stroke a few dozen pixels.
# A stroke that ends moving keeps gliding with constant
# deceleration from its sampled velocity; slow strokes, detents and
# motion-off strokes never launch a glide. The probe drives the
# handler's own wheelDelta() conversion, its scrollBy() application
# and its handleWheel() phase handling against a real Flickable
# with the event shapes Qt delivers per device class.

source "$(dirname "${BASH_SOURCE[0]}")/../../../../../../../tests/shell/lib/lib.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../../../../../../../tests/shell/lib/harness.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../../../../../../../tests/shell/lib/qmlprobe.sh"

t_init "wheel-boost" "common/ui/WheelBoost.qml: detent tween, touchpad angle travel"
require_qs

trap_add qp_teardown
if ! qp_run "$TESTS_SHELL_DIR/fixtures/qml/probes/wheel-boost.qml" 30; then
  t_no "the probe reached ##DONE##" "$(printf 'the probe did not finish.\n%s' "$(qp_out)")"
  t_summary
  exit $?
fi

qp_assert "the probe ran without throwing during construction" "probe.error" ""

t_section "mouse detents keep their step and their tween"
t_eq "one notch travels one step from its angle" "-144" "$(qp_get notch.dy)"
t_eq "one notch is not direct" "false" "$(qp_get notch.direct)"
t_eq "two notches travel two steps" "-288" "$(qp_get doubleNotch.dy)"
t_eq "a notch does not jump in the delivery frame" "0" "$(qp_get mf.notchImmediate)"
t_eq "a notch starts the tween" "true" "$(qp_get mf.notchAnimates)"
t_eq "the tween destination is the stepped offset" "144" "$(qp_get mf.notchTarget)"
t_eq "the tween settles on the stepped offset" "144" "$(qp_get mf.notchSettled)"

t_section "touchpad strokes travel by the angle, directly"
t_eq "a stroke frame scales by step/120, not by its pixel" "-432" "$(qp_get padFrame.dyX10)"
t_eq "a stroke frame applies directly" "true" "$(qp_get padFrame.direct)"
t_eq "a zero-pixel slow frame still travels by its angle" "-84" "$(qp_get padSlow.dyX10)"
t_eq "a slow stroke frame applies directly" "true" "$(qp_get padSlow.direct)"
t_eq "ten stroke frames move ten scaled frames" "432" "$(qp_get stroke.contentY)"
t_eq "a stroke beats the literal-pixel crawl" "true" "$(qp_get stroke.beatsLiteralPixel)"
t_eq "wheeling up reverses a stroke" "157" "$(qp_get padUp.contentY)"

t_section "fractional, pixel-only and zero frames"
t_eq "a high-resolution quarter notch scales by its angle" "-36" "$(qp_get hires.dy)"
t_eq "a high-resolution frame applies directly" "true" "$(qp_get hires.direct)"
t_eq "a pixel-only axis stays literal" "-5" "$(qp_get pixelOnly.dy)"
t_eq "a pixel-only axis applies directly" "true" "$(qp_get pixelOnly.direct)"
t_eq "a pixel-only frame lands literally" "5" "$(qp_get pixelOnly.contentY)"
t_eq "a zero frame carries no vertical travel" "0" "$(qp_get zero.dy)"
t_eq "a zero frame carries no horizontal travel" "0" "$(qp_get zero.dx)"

t_section "speed, steps and the horizontal walk"
t_eq "speed 0.7 scales touchpad travel at intake" "-3024" "$(qp_get speed07.dyX100)"
t_eq "a non-positive speed falls back to 1" "-432" "$(qp_get speed0.dyX10)"
t_eq "a horizontal notch uses stepX" "-72" "$(qp_get hNotch.dx)"
t_eq "a horizontal notch tweens" "false" "$(qp_get hNotch.direct)"
t_eq "the walk sends vertical travel sideways" "-432" "$(qp_get walk.dxX10)"
t_eq "the walk leaves no vertical travel" "0" "$(qp_get walk.dy)"
t_eq "travel clamps at the far edge" "4700" "$(qp_get edge.clamped)"

t_section "kinetic touchpad glide"
t_eq "a fast stroke samples its content velocity" "true" "$(qp_get pad.velInRange)"
t_eq "the stroke end edge is taken" "true" "$(qp_get pad.endAccepted)"
t_eq "the release launches the glide" "true" "$(qp_get pad.animRunning)"
t_eq "the glide uses the constant-deceleration profile" "true" "$(qp_get pad.easingOutQuad)"
t_eq "the glide stops at the velocity's stopping distance" "true" "$(qp_get pad.targetMatches)"
t_eq "the glide duration matches its initial velocity" "true" "$(qp_get pad.durationMatches)"
t_eq "the glide passes through intermediate offsets" "true" "$(qp_get pad.midBetween)"
t_eq "the glide settles on its target" "true" "$(qp_get pad.settledMatchesY)"
t_eq "a slow stroke launches no glide" "false" "$(qp_get slow.animRunning)"
t_eq "a detent tween survives a stroke end edge" "true" "$(qp_get detentEnd.kept)"

t_section "no glide while motion is disabled"
t_eq "motion-off travel stays direct" "1259" "$(qp_get motionOff.contentY)"
t_eq "motion-off strokes are not sampled" "0" "$(qp_get motionOff.samples)"
t_eq "motion-off strokes launch no glide" "false" "$(qp_get motionOff.animRunning)"

t_skip "real compositor wheel delivery" \
  "offscreen has no compositor or synthesised input; the probe drives the handler's own conversion, application and phase handling"

t_summary
