#!/bin/bash
# Suite: clipboard-overlay - the QS-hosted clipboard overlay in
# shell/features/clipboard, proven offscreen: the Clipboard singleton
# constructs (with its ClipboardView child), mirrors the service's
# row stream (fixtures/clipboard-stream-svc.py on the private
# clipboard.sock: a full sync, then a delta that must reuse unchanged
# entries), drives the panel-facing state (visibility, query
# submit/clear, pinned entry/exit), routes the copy bridge and preview
# requests over the socket, and constructs ClipboardPanel, which
# attaches itself to the proxy.
#
# The service-hosted overlay this suite used to drive live (layer
# surface trace, keyboard grab, focus-loss close, Esc ladder in a
# nested compositor) no longer exists: the service hosts no window.
# Those live halves are not claimed here; what replaces them is the
# construction + stream-mirror proof below, plus the js suites
# for the controller logic.

source "$(dirname "${BASH_SOURCE[0]}")/../../../../../tests/shell/lib/lib.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../../../../../tests/shell/lib/harness.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../../../../../tests/shell/lib/qmlprobe.sh"

t_init "clipboard-overlay" "QS clipboard overlay: singleton constructs, stream mirror, panel state, panel attaches"
require_qs

require_tools python3

WORK="$(mktemp -d "${TMPDIR:-/tmp}/vb-clipboard-overlay.XXXXXX")"
trap_add 'rm -rf "$WORK"'

# Private XDG roots and the clipboard runtime dir the probe's proxy
# resolves. Nothing here reads or writes the session's real state.
mkdir -p "$WORK/config" "$WORK/state" "$WORK/cache" "$WORK/run" "$WORK/data"
export XDG_CONFIG_HOME="$WORK/config"
export XDG_STATE_HOME="$WORK/state"
export XDG_CACHE_HOME="$WORK/cache"
export XDG_DATA_HOME="$WORK/data"
export XDG_RUNTIME_DIR="$WORK/run"
export VB_CLIPBOARD_RUNTIME_DIR="$WORK/run"

# A real 1x1 PNG as the seeded image row's preview file.
python3 - "$WORK/preview.png" <<'PY'
import base64, sys
png = base64.b64decode(
    "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8Xw8AAwMCAO+ip1sAAAAASUVORK5CYII=")
with open(sys.argv[1], "wb") as fh:
    fh.write(png)
PY

# Stand-in service on the private socket; it logs every line it gets.
python3 "$(dirname "${BASH_SOURCE[0]}")/../../../../../tests/shell/fixtures/qml/fixtures/clipboard-stream-svc.py" "$WORK" &
FAKE_PID=$!
trap_add "kill $FAKE_PID 2>/dev/null"
for _ in $(seq 1 50); do [[ -e "$WORK/svc.ready" ]] && break; sleep 0.1; done
t_eq "the stand-in service listens" "true" "$([[ -S "$WORK/run/clipboard.sock" ]] && echo true || echo false)"

trap_add qp_teardown
if ! qp_run "$TESTS_SHELL_DIR/fixtures/qml/probes/clipboard-overlay.qml" 30; then
  t_no "the probe reached ##DONE##" "$(printf 'the probe did not finish.\n%s' "$(qp_out)")"
  t_summary
  exit $?
fi

t_eq "no observation threw during construction" "0" "$(qp_get probe.threw)"
t_eq "panel starts hidden" "false" "$(qp_get visible0)"
t_eq "open follows visible (false)" "false" "$(qp_get open0)"

t_section "stream mirror"
t_eq "history mirrors all seeded rows" "4" "$(qp_get historyCount)"
t_eq "pinned count mirrors the pinned row" "1" "$(qp_get pinnedCount)"
t_eq "normal count mirrors the rest" "3" "$(qp_get normalCount)"
t_eq "pinned bucket first (row 0 is the pinned text)" "text" "$(qp_get firstType)"
t_eq "row 0 pinned flag survives import" "true" "$(qp_get firstPinned)"
t_eq "default filter is the normal bucket" "3" "$(qp_get filteredCount)"
t_eq "matchedCount tracks the filter" "3" "$(qp_get matchedCount)"

t_section "panel state transitions"
t_eq "showPanel sets visible" "true" "$(qp_get visibleAfterShow)"
t_eq "showPanel sets open" "true" "$(qp_get openAfterShow)"
t_eq "submit(needle) filters the normal bucket to the match" "1" "$(qp_get filteredAfterSubmit)"
t_eq "query recorded" "needle" "$(qp_get queryAfterSubmit)"
t_eq "clearQuery consumes the escape" "true" "$(qp_get clearQueryConsumed)"
t_eq "filter restored after clear" "3" "$(qp_get filteredAfterClear)"
t_eq "enterPinned flips showPinned" "true" "$(qp_get showPinnedAfterEnter)"
t_eq "pinned filter shows the pinned row" "1" "$(qp_get filteredPinned)"
t_eq "exitPinned leaves pinned mode" "false" "$(qp_get showPinnedAfterExit)"
t_eq "hidePanel clears visible" "false" "$(qp_get visibleAfterHide)"

t_section "stream deltas, copy bridge and previews"
t_eq "the proxy subscribed with no prior state" "sub - 0" "$(head -n 1 "$WORK/svc.log")"
t_eq "the copy bridge answered accepted" "true" "$(qp_get copyAccepted)"
t_contains "the glyph went over the socket, percent-encoded" "copy %E2%9C%93" "$(cat "$WORK/svc.log")"
t_eq "the delta grew history to six rows" "6" "$(qp_get historyAfterDelta)"
t_eq "the delta row lands newest in the normal bucket" "15" "$(qp_get secondIdAfterDelta)"
t_eq "an unchanged row is reused, not re-imported" "true" "$(qp_get reusedEntry)"
t_eq "the stream row's preview stands in for raw" "plain needle" "$(qp_get reusedRaw)"
t_eq "service-probed fields arrive on the row" "12" "$(qp_get fileSizeAfterDelta)"
t_eq "a file preview is the service's text card" "textfile" "$(qp_get previewKind)"
t_eq "the preview keeps its validator tag" "t1" "$(qp_get previewTag)"
t_contains "re-selecting sends the tag back" "probe 16 t1" "$(cat "$WORK/svc.log")"
t_eq "a same answer keeps the held preview" "notes body" "$(qp_get previewAfterSame)"
t_eq "the proxy reports the live stream" "true" "$(qp_get streaming)"

t_section "panel construction and attach"
t_eq "ClipboardPanel constructed (item exists)" "true" "$(qp_get panelItem)"
if [[ "$(qp_get panelsAttached)" =~ ^[0-9]+$ ]] && (( $(qp_get panelsAttached) >= 1 )); then
  t_ok "panel attached itself to the proxy" "panels=$(qp_get panelsAttached)"
else
  t_no "panel attached itself to the proxy" "panels=$(qp_get panelsAttached)"
fi

t_note "gate retarget: the former service-overlay live gates (layer-surface trace, keyboard grab, focus-loss and Esc ladder in a nested compositor) are retired with the service-hosted window; this suite now proves QS construction, the stream mirror and panel state offscreen. Live compositor behavior of the QS overlay is covered by qml/construction buckets and remains unverified here."

t_summary
