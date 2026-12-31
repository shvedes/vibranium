#!/bin/bash
_HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [[ -z ${VB_REPO_ROOT:-} ]]; then
  VB_REPO_ROOT="$(cd "$_HERE"/../../../../.. && pwd)"
  export VB_REPO_ROOT
fi
# Suite: exit fallback token and OSD live fade edge.
#
# The real Notifications and OSD singletons cannot be constructed offscreen,
# so the probe (suites/qml/probes/exit-edge-token.qml) evaluates their OWN
# function and handler bodies in a headless QtObject with stubbed timers. It
# pins the state transitions, not just the final values: the fallback drops
# only its armed entry, the card's live edge clears and disarms it, and the
# OSD surface is retained by the card's opacity edge with the timer as ceiling.
source "$VB_REPO_ROOT/tests/shell/lib/lib.sh"
source "$VB_REPO_ROOT/tests/shell/lib/harness.sh"
source "$VB_REPO_ROOT/tests/shell/lib/qmlprobe.sh"

t_init "exit-edge-token" "notification fallback token and OSD live fade edge"

require_qs
trap_add qp_teardown
if ! qp_run "$VIBRANIUM_DIR/tests/shell/fixtures/qml/probes/exit-edge-token.qml" 30; then
  t_no "the probe reached ##DONE##" "$(printf 'the probe did not finish.\n%s' "$(qp_out)")"
  t_summary
  exit $?
fi

NOTIF="$SHELL_DIR/features/notifications/Notifications.qml"
ENTRY="$SHELL_DIR/features/notifications/NotificationEntry.qml"
OSD="$SHELL_DIR/features/osd/OSD.qml"
CARD="$SHELL_DIR/features/osd/OSDCard.qml"

t_section "the slice is the real source"
qp_assert "the probe ran without throwing" "probe.error" ""
qp_assert "the OSD source was read" "slice.osdSource" "true"
qp_assert "the card source was read" "slice.cardSource" "true"
qp_assert "every OSD function under test was found" "osd.missing" ""
qp_assert "the exitTimer onTriggered body was found" "osd.fireFound" "true"
qp_assert "the funnel was instrumented with a call counter" "osd.keepInstrumented" "true"
qp_assert "the card's onOpacityChanged body was found" "osd.cardHandlerFound" "true"

t_section "a released notification owns its exit fallback"
t_file_contains "each entry owns its exit fallback" "property Timer exitFallback" "$ENTRY"
t_file_contains "the fallback runs only while the entry is leaving" "running: root.leaving" "$ENTRY"
t_file_contains "the fallback takes the entry, not the leaving set" "Notifications.noteExitDone(root)" "$ENTRY"
t_file_contains "the live edge drops only a leaving entry" "if (!entry || !entry.leaving) return" "$NOTIF"
t_file_contains "the drop matches the entry by identity" "candidate === entry" "$NOTIF"
t_file_contains "noteExitDone is the live fade edge" "function noteExitDone(entry" "$NOTIF"
t_file_contains "the ceiling is a labelled fallback, not the drop trigger" "exitFallbackMs" "$NOTIF"

t_section "retention follows the card's live opacity edge"
qp_assert "hide arms the exit ceiling" "osd.hide.armedCeiling" "true"
qp_assert "and starts the fade" "osd.hide.dismissing" "true"
qp_assert "but does not linger yet" "osd.hide.notLingeringYet" "true"
qp_assert "the card's edge retains the surface" "osd.edge.keepCalled" "true"
qp_assert "and clears dismissing" "osd.edge.dismissingCleared" "true"
qp_assert "and starts the linger window" "osd.edge.lingering" "true"
qp_assert "exactly once" "osd.edge.lingerRestarted" "true"
qp_assert "the ceiling is disarmed by the edge" "osd.edge.ceilingDisarmed" "true"
qp_assert "retention never relied on firing the timer" "osd.edge.noTimerFired" "true"

t_section "the ceiling and the lock guard still hold"
qp_assert "a never-published card is retained by the timer" "osd.ceiling.keepCalled" "true"
qp_assert "the ceiling clears dismissing" "osd.ceiling.dismissingCleared" "true"
qp_assert "and starts the linger window" "osd.ceiling.lingering" "true"
qp_assert "a suppressed desktop never lingers" "osd.suppressed.noLinger" "true"

t_section "the source still says what the probe measured"
t_not_contains "no timer calls _dropLeaving argument-less" \
  "onTriggered: root._dropLeaving()" "$(<"$NOTIF")"
t_contains "the card publishes its live fade completion" \
  "onOpacityChanged" "$(<"$CARD")"
t_contains "the card reads its own live opacity" \
  "!OSD.visible && root.opacity <= 0.02" "$(<"$CARD")"
t_contains "the card calls the one keep-surface funnel" \
  "OSD._keepSurface()" "$(<"$CARD")"
keep_body="$(sed -n '/function _keepSurface/,/^  }/p' "$OSD")"
if printf '%s' "$keep_body" | grep -qF 'exitTimer.stop()'; then
  t_ok "the OSD funnel stops the exit ceiling"
else
  t_no "the OSD funnel stops the exit ceiling" "the _keepSurface body does not stop exitTimer"
fi
t_contains "the exit timer is the labelled fallback" \
  "id: exitTimer" "$(<"$OSD")"
t_contains "and it calls the same funnel" \
  "onTriggered: root._keepSurface()" "$(<"$OSD")"

t_summary
