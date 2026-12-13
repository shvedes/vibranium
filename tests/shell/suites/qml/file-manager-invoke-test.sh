#!/bin/bash
# Suite: repeated File Manager invocations (keybind/launcher pipeline)
# always add exactly one window, or one tab under the
# tabs-instead-of-windows preference, including rapid repeats while
# windows are still initializing.

source "$(dirname "${BASH_SOURCE[0]}")/../../lib/lib.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/harness.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/qmlprobe.sh"

t_init "file-manager-invoke" "File Manager invocation accumulation regression"

require_qs
# Runner resolves this backend only via the declared file-manager
# artifact (fail-closed below if unset); VB_TEST_RUN_ID is set only by
# the runner. Direct runs keep the legacy dev-build fallback.
if [[ -z ${VB_TEST_RUN_ID:-} ]]; then
  export VIBRANIUM_FILE_MANAGER_BACKEND="${VIBRANIUM_FILE_MANAGER_BACKEND:-$VIBRANIUM_DIR/native/apps/file-manager/build/bin/vb-file-manager}"
elif [[ -z ${VIBRANIUM_FILE_MANAGER_BACKEND:-} ]]; then
  t_block "vb-file-manager: declared artifact env VIBRANIUM_FILE_MANAGER_BACKEND unset under runner"
fi

WIN_DIR="$(mktemp -d "${TMPDIR:-/tmp}/vb-fm-invoke.XXXXXX")"
WIN_STATE="$(mktemp -d "${TMPDIR:-/tmp}/vb-fm-invoke-state.XXXXXX")"
trap_add 'rm -rf "${WIN_DIR:-}" "${WIN_STATE:-}"; qp_teardown'

mkdir -p "$WIN_DIR/a"
printf 'a' > "$WIN_DIR/a/a.txt"
printf '{"screens":[{"name":"File Manager test","width":1920,"height":1080}]}\n' > "$WIN_STATE/screen.json"

export VIBRANIUM_STATE="$WIN_STATE"
export VB_FM_WIN_A="$WIN_DIR/a"

if ! qp_run "$TESTS_SHELL_DIR/suites/qml/probes/file-manager-invoke.qml" 30 "$WIN_STATE/screen.json"; then
  t_no "the invocation probe reached ##DONE##" \
    "$(printf 'probe did not finish.\n%s' "$(qp_out | tail -40)")"
else
  t_eq "the invocation probe ran without throwing" "" "$(qp_get probe.error)"
  qp_assert "first invocation opens one window" present1 1
  qp_assert "second invocation opens another" present2 2
  qp_assert "third invocation opens a third" present3 3
  qp_assert "rapid repeats each add one while initializing" rapidTwo 5
  qp_assert "toggle launches instead of closing" toggleLaunches true
  qp_assert "preference invocation opens a tab, not a window" prefTabNoWindow true
  qp_assert "preference invocation adds the tab" prefTabAdded true
  qp_assert "explicit New Window still opens a window under the preference" explicitWindowUnderPref true
  qp_assert "cold launch creates exactly one window with stale sessions stored" coldLaunchOneWindow true
  qp_assert "cold launch restores the most recent stored folder" coldLaunchRestoredDir true
  qp_assert "stale stored sessions are pruned on save" staleSessionsPruned true
fi

unset VB_FM_WIN_A VIBRANIUM_STATE
rm -rf "$WIN_DIR" "$WIN_STATE"

t_summary
