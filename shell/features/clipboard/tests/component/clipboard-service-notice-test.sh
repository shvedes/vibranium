#!/bin/bash
_HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [[ -z ${VB_REPO_ROOT:-} ]]; then
  VB_REPO_ROOT="$(cd "$_HERE"/../../../../.. && pwd)"
  export VB_REPO_ROOT
fi
export VB_LEGACY_SUITE_DIR="$VB_REPO_ROOT/tests/shell/fixtures/qml"
# Suite: clipboard-service-notice - the clipboard proxy tells the panel
# when vb-core-clipboard cannot serve it, and why. Each case runs the
# real proxy + panel offscreen against a private runtime dir holding a
# broken or absent service (fixtures/clipboard-stream-svc.py modes):
#   absent   - no socket node                       -> down
#   stale    - a node nobody listens on (crash)     -> down
#   noaccess - a node with mode 000                 -> unreachable
#   mute     - accepts, never answers               -> unresponsive
#   legacy   - pre-stream replies (no "t" field)    -> incompatible
#   stream   - a working service                    -> ok, no notice

source "$VB_REPO_ROOT/tests/shell/lib/lib.sh"
source "$VB_REPO_ROOT/tests/shell/lib/harness.sh"
source "$VB_REPO_ROOT/tests/shell/lib/qmlprobe.sh"

t_init "clipboard-service-notice" "QS clipboard panel: service down / unreachable / unresponsive / outdated notices"
require_qs
require_tools python3

ROOT="$(mktemp -d "${TMPDIR:-/tmp}/vb-clipboard-notice.XXXXXX")"
trap_add 'rm -rf "$ROOT"'
trap_add qp_teardown
SVC="${VB_LEGACY_SUITE_DIR}/fixtures/clipboard-stream-svc.py"
PROBE="$TESTS_SHELL_DIR/fixtures/qml/probes/clipboard-service-notice.qml"

run_case() {
  local mode="$1"
  WORK="$ROOT/$mode"
  mkdir -p "$WORK/config" "$WORK/state" "$WORK/cache" "$WORK/run" "$WORK/data"
  export XDG_CONFIG_HOME="$WORK/config" XDG_STATE_HOME="$WORK/state" XDG_CACHE_HOME="$WORK/cache"
  export XDG_DATA_HOME="$WORK/data" XDG_RUNTIME_DIR="$WORK/run" VB_CLIPBOARD_RUNTIME_DIR="$WORK/run"
  local pid=""
  if [[ "$mode" != "absent" ]]; then
    python3 "$SVC" "$WORK" "$mode" &
    pid=$!
    trap_add "kill $pid 2>/dev/null"
    for _ in $(seq 1 50); do [[ -e "$WORK/svc.ready" ]] && break; sleep 0.1; done
  fi
  if ! qp_run "$PROBE" 30; then
    t_no "$mode: the probe reached ##DONE##" "$(qp_out)"
  fi
  [[ -n "$pid" ]] && kill "$pid" 2>/dev/null
}

t_section "daemon down: no socket"
run_case absent
t_eq "absent: verdict" "down" "$(qp_get state)"
t_eq "absent: ServerNotFound reached QML as a number" "2" "$(qp_get code)"
t_eq "absent: notice title" "Clipboard service is not running" "$(qp_get title)"
t_eq "absent: the panel shows the notice" "true" "$(qp_get panelServiceDown)"
t_eq "absent: status reports it" "down" "$(qp_get statusService)"

t_section "daemon down: stale socket after a crash"
run_case stale
t_eq "stale: verdict" "down" "$(qp_get state)"
t_eq "stale: ConnectionRefused code" "0" "$(qp_get code)"
t_eq "stale: the panel shows the notice" "true" "$(qp_get panelServiceDown)"

t_section "can't communicate: permission denied"
run_case noaccess
t_eq "noaccess: verdict" "unreachable" "$(qp_get state)"
t_eq "noaccess: SocketAccessError code" "3" "$(qp_get code)"
t_eq "noaccess: notice title" "Can't reach the clipboard service" "$(qp_get title)"
t_eq "noaccess: the panel shows the notice" "true" "$(qp_get panelServiceDown)"

t_section "can't communicate: connected but silent"
run_case mute
t_eq "mute: verdict" "unresponsive" "$(qp_get state)"
t_eq "mute: notice title" "Clipboard service is not responding" "$(qp_get title)"
t_eq "mute: the panel shows the notice" "true" "$(qp_get panelServiceDown)"

t_section "can't communicate: outdated service"
run_case legacy
t_eq "legacy: verdict" "incompatible" "$(qp_get state)"
t_eq "legacy: notice title" "Clipboard service is out of date" "$(qp_get title)"

t_section "working service"
run_case stream
t_eq "stream: verdict" "ok" "$(qp_get state)"
t_eq "stream: available" "true" "$(qp_get available)"
t_eq "stream: no notice" "none" "$(qp_get title)"
t_eq "stream: the panel shows rows, not a notice" "false" "$(qp_get panelServiceDown)"

t_section "recovery: the service appears after the shell"
WORK="$ROOT/recover"
mkdir -p "$WORK/config" "$WORK/state" "$WORK/cache" "$WORK/run" "$WORK/data"
export XDG_CONFIG_HOME="$WORK/config" XDG_STATE_HOME="$WORK/state" XDG_CACHE_HOME="$WORK/cache"
export XDG_DATA_HOME="$WORK/data" XDG_RUNTIME_DIR="$WORK/run" VB_CLIPBOARD_RUNTIME_DIR="$WORK/run"
# The service starts once the probe has reported "down" (a one-shot
# watcher on the probe's own output, not a guessed delay).
(
  for _ in $(seq 1 300); do
    # qp_run writes the probe's output to a fresh vb-shell-probe.* file;
    # the marker is unique to this probe's recovery run.
    grep -qls '##KV## wantService=1' "${TMPDIR:-/tmp}"/vb-shell-probe.* 2>/dev/null && break
    sleep 0.05
  done
  exec python3 "$SVC" "$WORK" stream
) &
RECOVER_PID=$!
trap_add "pkill -P $RECOVER_PID 2>/dev/null; kill $RECOVER_PID 2>/dev/null"
CLIP_NOTICE_RECOVER=1 qp_run "$PROBE" 40 || t_no "recover: the probe reached ##DONE##" "$(qp_out)"
t_eq "recover: first verdict was down" "down" "$(qp_get state)"
t_eq "recover: the link healed without shell action" "ok" "$(qp_get recoveredState)"
t_eq "recover: rows arrived" "4" "$(qp_get recoveredRows)"
t_eq "recover: the notice cleared" "false" "$(qp_get recoveredPanelServiceDown)"

t_summary
