#!/bin/bash
# Suite: the shared Dropdown's panel sizing and tooltip suppression.
#
# The panel must never be narrower than its trigger, must widen to fit
# its widest entry (geometry willing), must follow entry changes while
# expanded, and must stay inside the surface. Its trigger's tooltip
# must stay hidden while expanded — across dismissal, rapid reopen and
# anchor destruction — and return afterwards (a delayed tip re-arms its
# normal delay instead of flashing). The pure placement geometry is
# covered by suites/js/dropdown-placement.test.mjs.

source "$(dirname "${BASH_SOURCE[0]}")/../../../../../../../tests/shell/lib/lib.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../../../../../../../tests/shell/lib/harness.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../../../../../../../tests/shell/lib/qmlprobe.sh"

t_init "dropdown-sizing" "panel width follows entries; expanded list suppresses the trigger tip"

require_qs
trap_add qp_teardown
if ! qp_run "$TESTS_SHELL_DIR/fixtures/qml/probes/dropdown-sizing.qml" 30; then
  t_no "the dropdown-sizing probe reached ##DONE##" \
    "$(printf 'probe did not finish.\n%s' "$(qp_out | tail -40)")"
  t_summary
  exit $?
fi

t_eq "the probe ran without throwing" "" "$(qp_get probe.error)"
t_eq "the tip shows before the list opens" true "$(qp_get tipVisibleBefore)"
t_eq "the delayed tip is still pending before opening" true "$(qp_get delayedTipPending)"
t_eq "the tip is hidden while the list is expanded" true "$(qp_get tipHiddenWhileOpen)"
t_eq "the delayed tip is hidden while expanded" true "$(qp_get delayedTipHiddenWhileOpen)"
t_eq "the panel was found" true "$(qp_get panelFound)"
t_eq "the panel is at least the trigger width" true "$(qp_get panelAtLeastTrigger)"
t_eq "the panel widens past the trigger for its entries" true "$(qp_get panelWiderThanTrigger)"
t_eq "the widest entry is not truncated" true "$(qp_get longEntryNotTruncated)"
t_eq "the panel stays inside the surface" true "$(qp_get panelInsideSurface)"
t_eq "the panel widens when entries change while open" true "$(qp_get panelWidensWhileOpen)"
t_eq "the tip stays hidden across a rapid reopen" true "$(qp_get tipHiddenAfterRapidReopen)"
t_eq "the tip returns after dismissal" true "$(qp_get tipReturnsAfterClose)"
t_eq "the delayed tip does not flash on dismissal" true "$(qp_get delayedTipNoFlash)"
t_eq "the delayed tip returns after its delay" true "$(qp_get delayedTipReturns)"
t_eq "the second tip shows on its own anchor" true "$(qp_get secondTipVisible)"
t_eq "the second tip is hidden while expanded" true "$(qp_get secondTipHiddenWhileOpen)"
t_eq "destroying a suppressed tip's anchor is clean" true "$(qp_get anchorDestroyedNoError)"
t_eq "the tip returns after the destruction cycle" true "$(qp_get tipReturnsFinal)"

t_summary
