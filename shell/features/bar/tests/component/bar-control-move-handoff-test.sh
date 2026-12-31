#!/bin/bash
# Suite: the bar control keeps move-view registrations made before its runtime
# attaches, so the status bar's top/bottom drag gesture survives the URL load.
source "$(dirname "${BASH_SOURCE[0]}")/../../../../../tests/shell/lib/lib.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../../../../../tests/shell/lib/harness.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../../../../../tests/shell/lib/qmlprobe.sh"

t_init "bar-control-move-handoff" "early move views are replayed when the bar runtime attaches"

require_qs
trap_add qp_teardown
# Private settings so the probe cannot touch the user's configuration.
WORK="$(mktemp -d "${TMPDIR:-/tmp}/vb-bar-move.XXXXXX")"
mkdir -p "$WORK/config" "$WORK/state" "$WORK/cache" "$WORK/data" "$WORK/run" "$WORK/run/vibranium"
export XDG_CONFIG_HOME="$WORK/config"
export XDG_STATE_HOME="$WORK/state"
export XDG_CACHE_HOME="$WORK/cache"
export XDG_DATA_HOME="$WORK/data"
export VIBRANIUM_RUNTIME="$WORK/run/vibranium"
trap_add 'qp_teardown; rm -rf "$WORK"'
if ! qp_run "$TESTS_SHELL_DIR/fixtures/qml/probes/bar-control-move-handoff.qml" 30; then
  t_no "the probe reached ##DONE##" "$(printf 'the probe did not finish.\n%s' "$(qp_out)")"
  t_summary
  exit $?
fi

t_eq "the probe ran without throwing" "" "$(qp_get probe.error)"
t_eq "no runtime at the start" "true" "$(qp_get noRuntimeAtStart)"
t_eq "a withdrawn early view is not replayed" "1" "$(qp_get heldCount)"
t_eq "the surviving early view is replayed" '["DP-2"]' "$(qp_get replayed)"
t_eq "the replay bumps the revision proxies watch" "true" "$(qp_get revisionBumped)"
t_eq "the held views are cleared" "true" "$(qp_get heldCleared)"
t_eq "lookups forward to the runtime" "true" "$(qp_get lookupForwards)"
t_eq "later registrations go straight through" '["DP-2","late-view"]' "$(qp_get lateDirect)"
t_eq "another proxy cannot cancel the gesture" "true" "$(qp_get otherProxyCannotCancel)"
t_eq "the owning proxy can cancel" "true" "$(qp_get ownerCanCancel)"
t_eq "the owner reaches the runtime" '["DP-2","HDMI-1"]' "$(qp_get cancelCalls)"

t_summary
