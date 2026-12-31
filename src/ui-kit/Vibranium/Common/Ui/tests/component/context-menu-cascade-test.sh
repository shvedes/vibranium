#!/bin/bash
# Suite: recursive cascades and content sizing in the shared ContextMenu.

source "$(dirname "${BASH_SOURCE[0]}")/../../../../../../../tests/shell/lib/lib.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../../../../../../../tests/shell/lib/harness.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../../../../../../../tests/shell/lib/qmlprobe.sh"

t_init "context-menu-cascade" "nested menus, 100ms hover, chevrons and dynamic size"

require_qs
trap_add qp_teardown
if ! qp_run "$TESTS_SHELL_DIR/fixtures/qml/probes/context-menu-cascade.qml" 30; then
  t_no "the context-menu cascade probe reached ##DONE##" \
    "$(printf 'probe did not finish.\n%s' "$(qp_out | tail -40)")"
  t_summary
  exit $?
fi

t_eq "the probe ran without throwing" "" "$(qp_get probe.error)"
t_eq "a cascade row wears a chevron" true "$(qp_get chevron)"
t_eq "and it is pinned to the right inside the row" true "$(qp_get chevronRight)"
t_eq "with rendered space reserved at the right edge" true "$(qp_get chevronRenderedRight)"
t_eq "a remote child row keeps its chevron" true "$(qp_get remoteChevron)"
t_eq "an ordinary row has no chevron" true "$(qp_get plainNoChevron)"
t_eq "a non-empty cascade is detected" true "$(qp_get hasCascade)"
t_eq "the hover delay is 100ms" 100 "$(qp_get hoverMs)"
t_eq "the cascade starts closed" false "$(qp_get cascadeOpenBefore)"
t_eq "pointer entry schedules the cascade without opening it immediately" true "$(qp_get cascadePending)"
t_eq "the cascade opens after the hover delay" true "$(qp_get cascadeWaited)"
t_eq "the child card fades in and renders its entries" true "$(qp_get childRendered)"
t_eq "the child card honors the minimum width" true "$(qp_get childMinWidth)"
t_eq "the cascade first entry aligns with its parent row" true "$(qp_get cascadeRowsAligned)"
t_eq "the child card clears the parent card by a full gap" true "$(qp_get cardsSeparated)"
t_eq "nested cascades recurse" true "$(qp_get recursiveChevron)"
t_eq "the cascade stays open over a child row" true "$(qp_get hoverOverChild)"
t_eq "the parent row fill stays lit inside its cascade" true "$(qp_get parentFillWhileInChild)"
t_eq "a live permission update enables the child in place" true "$(qp_get updatedLeafInPlace)"
t_eq "a leaf inside a cascade activates once" 1 "$(qp_get activatedCount)"
t_eq "with its untouched payload" 3 "$(qp_get activatedPayload)"
t_eq "activation closes the root" false "$(qp_get rootOpenAfterActivation)"
t_eq "and closes the nested cascade" false "$(qp_get cascadeOpenAfterActivation)"
t_eq "a cascade against the right edge resolves to the left" left "$(qp_get edgeCascadeSide)"
t_eq "and its parent chevron points left" true "$(qp_get edgeChevronFlipped)"
t_eq "a nested cascade remains inside its own resolved side" true \
  "$(qp_get nestedChevronMatches)"
t_eq "moving the open menu restores the rightward chevron" true \
  "$(qp_get edgeChevronRestored)"

t_eq "the card is not hardcoded to one width" true \
  "$([[ $(qp_get longWidth) -gt $(qp_get shortWidth) ]] && echo true || echo false)"
t_eq "width follows the longest rendered entry" true \
  "$(qp_get widestRowsFit)"
t_eq "height follows the number of entries" true \
  "$([[ $(qp_get longHeight) -gt $(qp_get shortHeight) ]] && echo true || echo false)"

t_summary
