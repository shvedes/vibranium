#!/bin/bash
# Suite: the standalone picker's leaf page documents its options without notes.

source "$(dirname "${BASH_SOURCE[0]}")/../../../../../tests/shell/lib/lib.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../../../../../tests/shell/lib/harness.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../../../../../tests/shell/lib/qmlprobe.sh"

t_init "tools-picker-help" "the pick leaf documents its options without notes"
require_qs

trap_add qp_teardown
if ! qp_run "$TESTS_SHELL_DIR/fixtures/qml/probes/tools-picker-help.qml" 30; then
  t_no "the probe reached ##DONE##" "probe did not finish. $(qp_out)"
  t_summary
  exit $?
fi
if qp_probe_ran "probe.error"; then
  t_no "the probe ran without throwing" "$(qp_get probe.error)"
  t_summary
  exit $?
fi
t_ok "the probe ran without throwing"

t_eq "the help page is a success" "true" "$(qp_get help.ok)"
t_eq "the pick leaf has no notes" "[]" "$(qp_get help.notes)"
t_eq "the usage keeps the literal option" \
  "vb-shell tools picker pick [silent] [logical] [--freeze=<PNG>] [--outputs=<JSON>] [--mode=region|window|output]" "$(qp_get help.usage)"
t_eq "silent, logical and the freeze/outputs/mode words are documented" \
  '[{"name":"silent","summary":"Hide the live dimensions beside the cursor"},{"name":"logical","summary":"Return desktop coordinates in logical pixels"},{"name":"--freeze=<PNG>","summary":"Seed the region picker with this absolute PNG path; the reply stays in PNG pixels unless logical is given"},{"name":"--outputs=<JSON>","summary":"JSON array of {name,x,y,modeWidth,modeHeight,scale,transform} outputs; selects the shell screen by name, falling back to the primary screen"},{"name":"--mode=<MODE>","summary":"Selection mode: region (default), window, or output"}]' \
  "$(qp_get help.options)"

t_summary
