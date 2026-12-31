#!/bin/bash
# Suite: the shared ContextMenu in a real event loop.
#
# Layout, clamping, the disabled/separator guard and auto-close are QML
# behavior, so they are driven through the real card. The pure geometry is
# covered by suites/js/context-menu-placement.test.mjs.

source "$(dirname "${BASH_SOURCE[0]}")/../../../../../../../tests/shell/lib/lib.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../../../../../../../tests/shell/lib/harness.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../../../../../../../tests/shell/lib/qmlprobe.sh"

t_init "context-menu" "the shared card places, guards and closes"

require_qs
trap_add qp_teardown
if ! qp_run "$TESTS_SHELL_DIR/fixtures/qml/probes/context-menu.qml" 30; then
  t_no "the context-menu probe reached ##DONE##" \
    "$(printf 'probe did not finish.\n%s' "$(qp_out | tail -40)")"
  t_summary
  exit $?
fi

t_eq "the probe ran without throwing" "" "$(qp_get probe.error)"
t_eq "the menu is open" true "$(qp_get open)"
t_eq "and visible" true "$(qp_get visible)"
t_eq "the content is measured" true \
  "$([[ $(qp_get content) -gt 0 && $(qp_get shown) -gt 0 ]] && echo true || echo false)"
t_eq "the card is measured" true \
  "$([[ $(qp_get width) -gt 0 && $(qp_get height) -gt 0 ]] && echo true || echo false)"
t_eq "a point outside the bounds is clamped inside" true "$(qp_get inside)"
t_eq "and lands on the shared edge inset" true "$(qp_get atEdge)"
t_eq "an enabled row activates" true "$(qp_get enabled)"
t_eq "the payload reaches the consumer" 1 "$(qp_get activated)"
t_eq "activation closes the card" false "$(qp_get closed)"
t_eq "a disabled row refuses activation" false "$(qp_get disabled)"
t_eq "and leaves the card open" true "$(qp_get disabledOpen)"
t_eq "every row fits the flickable viewport" true "$(qp_get rowsFitViewport)"
t_eq "a separator owns its own row height" true "$(qp_get separatorOwnsHeight)"
t_eq "with the row gap on both sides" true "$(qp_get separatorGaps)"
t_eq "and its hairline inset from both edges" true "$(qp_get separatorInset)"
t_eq "a separator refuses activation" false "$(qp_get separator)"
t_eq "and leaves the card open too" true "$(qp_get separatorOpen)"
t_eq "the separator fired no action" 1 "$(qp_get noSeparatorActivation)"
t_eq "the natural width fits the widest entry" true "$(qp_get naturalWidthFitsContent)"
t_eq "an anchored menu hangs off its anchor" true "$(qp_get wideNearAnchor)"
t_eq "and opens above a bottom-edge anchor" true "$(qp_get wideAboveAnchor)"
t_eq "and is not pinned to the top-left" true "$(qp_get wideNotTopLeft)"
t_eq "and stays inside the bounds" true "$(qp_get wideInside)"
t_eq "and is never narrower than its floor" true "$(qp_get wideAtLeastFloor)"
t_eq "and widens to its widest entry" true "$(qp_get wideFitsWidestEntry)"
t_eq "an over-wide entry yields to the bounds" true "$(qp_get hugeClampedInside)"
t_eq "fractional bounds clamp inside" true "$(qp_get fractionalClampedInside)"
t_eq "the disabled row tip exists" true "$(qp_get disabledRowTipPresent)"
t_eq "the disabled row tip is not suppressed by its own menu" true "$(qp_get disabledRowTipNotSuppressed)"

t_summary
