#!/bin/bash
_HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [[ -z ${VB_REPO_ROOT:-} ]]; then
  VB_REPO_ROOT="$(cd "$_HERE"/../../../../.. && pwd)"
  export VB_REPO_ROOT
fi
# Suite: clipboard-service - live-lane checks against the real
# vb-core-clipboard service (live mode, never --test-mode) on a private
# session bus, with real Wayland capture/replay (wl-copy/wl-paste + a
# custom multi-mime Wayland source) inside a nested Hyprland started by
# this suite. No shell process is started; the host shell service and
# session selection are never touched (all clients use this suite's
# WAYLAND_DISPLAY override).
#
# Notes on the test setup:
# - The suite runs host-nested: it starts its own nested Hyprland,
#   AQ_BACKEND=headless first, falling back to the host session socket
#   when headless cannot create its backend. The nested compositor's own
#   socket lives in this suite's short temp runtime dir.
# - wl-copy makes single-type offers, so the 3-type source is a small
#   custom core-protocol wl_data_source compiled by the fixture
#   (text/plain;charset=utf-8 + text/html + image/png, one entry). The
#   capture, service re-offer and wl-paste readback are all live Wayland.
# - A marker-only wl-copy offer (x-special/gnome-copied-files alone)
#   carries no primary payload and the service drops it (no entry), so the
#   cut marker is offered FM-shaped (text/uri-list + the marker) by the
#   same custom source; the marker payload replay is asserted verbatim.
#   The file-manager paste-move half is manual and is not claimed.
# - `wl-copy --sensitive` offers the text plus
#   x-kde-passwordManagerHint=secret live. Secrets are never re-offered by
#   the service on capture, so "replay works" is asserted two live ways:
#   wl-paste while the source lives, and after D-Bus Activate (the service
#   becomes the secret source) with the source then killed. The journal
#   half is the service stderr log file.
# - The suite never starts a shell, so shell independence is by
#   construction plus a stable D-Bus owner pid across phase boundaries;
#   the real `systemctl --user restart vibranium-shell` variant is manual
#   and is not claimed.
#
# Harness: own dbus-daemon (session bus), nested Hyprland BEFORE the service
# (the service exits 75 without a data-control global; one retry-on-75 is
# also implemented in the fixture), service stderr to a temp log. Cleanup
# kills only pids this suite started (service, nested Hyprland, bus),
# zombie-aware, and removes the temp roots; orphans are asserted dead.

source "$VB_REPO_ROOT/tests/shell/lib/lib.sh"
source "$VB_REPO_ROOT/tests/shell/lib/harness.sh"

t_init "clipboard-service" "vb-core-clipboard live checks (nested Hyprland, real Wayland capture/replay)"

require_tools python3 dbus-daemon busctl timeout Hyprland wl-copy wl-paste cc node


t_section "the prepared artifact"
# Runner resolves this only via the declared clipboard artifact
# (fail-closed below if unset); VB_TEST_RUN_ID is set only by the runner.
# Direct runs keep the legacy dev-build fallback.
if [[ -z ${VB_TEST_RUN_ID:-} ]]; then
  SERVICE_BIN="${VB_CLIPBOARD_BIN:-$VIBRANIUM_DIR/src/services/clipboard/build/bin/vb-core-clipboard}"
elif [[ -z ${VB_CLIPBOARD_BIN:-} ]]; then
  t_block "clipboard: declared artifact env VB_CLIPBOARD_BIN unset under runner"
else
  SERVICE_BIN="$VB_CLIPBOARD_BIN"
fi
if [[ ! -x $SERVICE_BIN ]]; then
  t_block "vb-core-clipboard not prepared (runner artifact or dev build missing): $SERVICE_BIN"
fi
t_ok "clipboard artifact is prepared" "bin=$SERVICE_BIN"
if [[ -z ${VB_TEST_RUN_ID:-} ]]; then
  SCREENSHOT_BIN="${VB_SCREENSHOT_BIN:-$VIBRANIUM_DIR/src/tools/screenshot/build/bin/vb-core-screenshot}"
elif [[ -z ${VB_SCREENSHOT_BIN:-} ]]; then
  t_block "screenshot: declared artifact env VB_SCREENSHOT_BIN unset under runner"
else
  SCREENSHOT_BIN="$VB_SCREENSHOT_BIN"
fi
if [[ ! -x $SCREENSHOT_BIN ]]; then
  t_block "vb-core-screenshot not prepared (runner artifact or dev build missing): $SCREENSHOT_BIN"
fi
t_ok "screenshot artifact is prepared" "bin=$SCREENSHOT_BIN"
export VB_SCREENSHOT_BIN="$SCREENSHOT_BIN"

ROOT="$(mktemp -d "${TMPDIR:-/tmp}/vb-clipboard-service.XXXXXX")"
SHORT="$(mktemp -d /tmp/vbcs.XXXXXX)"
mkdir -p "$ROOT/run" "$ROOT/cache" "$ROOT/home" "$ROOT/work" "$ROOT/config"
chmod 700 "$ROOT/run"
ln -sfn "$ROOT/run" "$SHORT/r"
export HOME="$ROOT/home"
export XDG_CONFIG_HOME="$ROOT/config"
export XDG_CACHE_HOME="$ROOT/cache-home"
mkdir -p "$XDG_CACHE_HOME"
export VIBRANIUM_CACHE="$ROOT/cache"
export VB_CLIPBOARD_DIR="$ROOT/state/clipboard"
export VB_CLIPBOARD_RUNTIME_DIR="$ROOT/run"
export VB_CLIPBOARD_SERVICE_BIN="$SERVICE_BIN"
export VB_CLIPBOARD_SVC_LOG="$ROOT/svc.log"
export VB_CLIPBOARD_WORK="$ROOT/work"
export VB_CLIPBOARD_REPO="$VIBRANIUM_DIR"

t_section "CLI surface"
HELP_OUT="$("$SERVICE_BIN" --help 2>&1)"; HELP_RC=$?
t_eq "--help exits 0" "0" "$HELP_RC"
HELP_WANT="$(printf '%s\n' \
  "Usage: $(basename "$SERVICE_BIN") [options]" \
  "" \
  "Vibranium's clipboard history deamon." \
  "" \
  "  -h, --help        Show this help and exit" \
  "      --version     Print version and exit" \
  "  -v, --verbose     Log capture events to stderr" \
  "      --test-mode   Do not connect to Wayland; captures arrive via Offer")"
t_eq "--help prints exactly the documented text" "$HELP_WANT" "$HELP_OUT"
VERSION_OUT="$("$SERVICE_BIN" --version 2>&1)"; VERSION_RC=$?
t_eq "--version exits 0" "0" "$VERSION_RC"
t_eq "--version prints vb-core-clipboard 1.0" "vb-core-clipboard 1.0" "$VERSION_OUT"
"$SERVICE_BIN" --bogus > /dev/null 2> "$ROOT/cli-bogus.err"; BOGUS_RC=$?
t_eq "unknown flag exits 2" "2" "$BOGUS_RC"
if grep -q "unrecognized option '--bogus'" "$ROOT/cli-bogus.err" && grep -q "Try '.* --help' for more information\." "$ROOT/cli-bogus.err"; then
  t_ok "unknown flag message shape"
else
  t_no "unknown flag message shape" "$(cat "$ROOT/cli-bogus.err" 2>/dev/null)"
fi
"$SERVICE_BIN" stray > /dev/null 2> "$ROOT/cli-stray.err"; STRAY_RC=$?
t_eq "positional argument exits 2" "2" "$STRAY_RC"
"$SERVICE_BIN" -h > /dev/null 2>&1; t_eq "-h exits 0" "0" "$?"


HYPR_PID=""
HYPR_MODE=""
BUS_PID=""
SVC_PID_FINAL=""

_pid_dead() {
  local pid="$1" state=""
  [[ -n $pid ]] || return 0
  [[ -d /proc/$pid ]] || return 0
  state="$(cat "/proc/$pid/stat" 2>/dev/null)"
  state="${state##*) }"
  [[ ${state%% *} == "Z" ]]
}

_kill_pid_poll() {
  local pid="$1" i=0 state=""
  [[ -n $pid && -d /proc/$pid ]] || return 0
  _pid_dead "$pid" && return 0
  kill -TERM "$pid" 2>/dev/null
  while [[ -d /proc/$pid && $i -lt 250 ]]; do
    state="$(cat "/proc/$pid/stat" 2>/dev/null)"
    state="${state##*) }"
    [[ ${state%% *} == "Z" ]] && break
    sleep 0.02
    i=$((i + 1))
  done
  if [[ -d /proc/$pid ]] && ! _pid_dead "$pid"; then
    kill -KILL "$pid" 2>/dev/null
    sleep 0.2
  fi
}

cleanup_suite() {
  # Kill only pids this suite started: the fixture already stopped the
  # service (asserted below from its KV); sweep its recorded pid too.
  if [[ -n ${SVC_PID_FINAL:-} ]]; then
    _kill_pid_poll "$SVC_PID_FINAL"
  fi
  if [[ -n ${HYPR_PID:-} ]]; then
    _kill_pid_poll "$HYPR_PID"
  fi
  if [[ -n ${BUS_PID:-} ]]; then
    _kill_pid_poll "$BUS_PID"
  fi
  rm -rf "$SHORT"
}
trap_add cleanup_suite
trap_add 'rm -rf "$ROOT"'

t_section "nested Hyprland (before the service: data-control global)"
cat > "$ROOT/hyprland.conf" <<'EOF'
monitor = , 1280x800@60, 0x0, 1
animations { enabled = false }
misc {
    disable_hyprland_logo = true
    disable_splash_rendering = true
}
input { kb_layout = us }
EOF

_nested_socket() {
  local s
  for s in "$ROOT"/run/wayland-*; do
    [[ -S $s ]] || continue
    case "$s" in
      *.lock) ;;
      *) printf '%s\n' "$(basename "$s")"; return 0 ;;
    esac
  done
  return 1
}

_wait_nested() {
  local i=0
  while [[ $i -lt 16 ]]; do
    _nested_socket > /dev/null && return 0
    kill -0 "$HYPR_PID" 2>/dev/null || return 1
    sleep 0.5
    i=$((i + 1))
  done
  _nested_socket > /dev/null
}

_try_hypr() {
  # _try_hypr <label> <env-args...> - start nested Hyprland with the given
  # env assignments; on success HYPR_PID/HYPR_MODE are set and a fresh
  # wayland-* socket exists in $ROOT/run.
  local label="$1"
  shift
  rm -rf "$ROOT"/run/* "$ROOT"/run/hypr 2>/dev/null
  env "$@" XDG_RUNTIME_DIR="$SHORT/r" Hyprland --config "$ROOT/hyprland.conf" \
    > "$ROOT/hypr-$label.log" 2>&1 &
  HYPR_PID=$!
  if _wait_nested; then
    HYPR_MODE="$label"
    t_ok "nested Hyprland up ($label)" "pid $HYPR_PID socket $(_nested_socket)"
    return 0
  fi
  t_note "nested Hyprland mode $label failed; log tail: $(tail -n 3 "$ROOT/hypr-$label.log" 2>/dev/null | tr '\n' ' ')"
  _kill_pid_poll "$HYPR_PID"
  HYPR_PID=""
  return 1
}

# Mode order: AQ_BACKEND=headless first (preferred provenance), then nested
# on an ambient host socket, then nested on /run/user/<uid>/wayland-* (the
# runner's isolation strips WAYLAND_DISPLAY/XDG_RUNTIME_DIR from the suite
# env, so the ambient socket is usually absent under the runner; the nested
# compositor is a client of the host compositor in fallback modes but owns
# its own runtime socket and session-visible state is untouched).
HOST_SOCK=""
if [[ -n ${WAYLAND_DISPLAY:-} && -n ${XDG_RUNTIME_DIR:-} ]]; then
  case "$WAYLAND_DISPLAY" in
    */*) HOST_SOCK="$WAYLAND_DISPLAY" ;;
    *) HOST_SOCK="$XDG_RUNTIME_DIR/$WAYLAND_DISPLAY" ;;
  esac
  [[ -S $HOST_SOCK ]] || HOST_SOCK=""
fi
UID_SOCK=""
for cand in wayland-1 wayland-0 wayland-2; do
  if [[ -S /run/user/$(id -u)/$cand ]]; then
    UID_SOCK="/run/user/$(id -u)/$cand"
    break
  fi
done

if ! _try_hypr headless -u WAYLAND_DISPLAY AQ_BACKEND=headless; then
  if [[ -n $HOST_SOCK ]]; then
    _try_hypr host-ambient -u AQ_BACKEND WAYLAND_DISPLAY="$HOST_SOCK" || true
  fi
  if [[ -z ${HYPR_PID:-} && -n $UID_SOCK ]]; then
    _try_hypr host-uid -u AQ_BACKEND WAYLAND_DISPLAY="$UID_SOCK" || true
  fi
fi
if [[ -z ${HYPR_PID:-} ]]; then
  t_block "nested Hyprland unavailable in all modes (headless log: $(tail -n 3 "$ROOT/hypr-headless.log" 2>/dev/null | tr '\n' ' '))"
fi
NESTED_DISPLAY="$(_nested_socket)"
export WAYLAND_DISPLAY="$NESTED_DISPLAY"
export XDG_RUNTIME_DIR="$SHORT/r"
t_note "nested display for all clients: WAYLAND_DISPLAY=$NESTED_DISPLAY via $XDG_RUNTIME_DIR (mode=$HYPR_MODE); ambient/host display is never used by wl-copy/wl-paste/service"

t_section "private bus"
BUS_OUT="$(dbus-daemon --session --fork --print-address=1 --print-pid=1 2>>"$ROOT/bus.log")"
DBUS_SESSION_BUS_ADDRESS="$(printf '%s\n' "$BUS_OUT" | head -n 1)"
BUS_PID="$(printf '%s\n' "$BUS_OUT" | tail -n 1)"
export DBUS_SESSION_BUS_ADDRESS
if [[ -z $DBUS_SESSION_BUS_ADDRESS || -z $BUS_PID || ! $BUS_PID =~ ^[0-9]+$ ]]; then
  t_no "private session bus started" "$BUS_OUT $(tail -5 "$ROOT/bus.log" 2>/dev/null)"
  t_summary
  exit 1
fi
t_ok "private session bus started" "pid $BUS_PID"

t_section "idle memory (--test-mode)"
VB_CLIPBOARD_DIR="$ROOT/rss-state" VB_CLIPBOARD_RUNTIME_DIR="$ROOT/rss-run" \
  "$SERVICE_BIN" --test-mode > /dev/null 2> "$ROOT/rss-svc.log" &
RSS_PID=$!
RSS_KB=""
for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
  if [[ -r /proc/$RSS_PID/status ]]; then
    RSS_KB="$(sed -n 's/^VmRSS:[[:space:]]*\([0-9]*\) kB/\1/p' "/proc/$RSS_PID/status")"
    [[ -n $RSS_KB ]] && break
  fi
  sleep 0.1
done
sleep 0.3
if [[ -r /proc/$RSS_PID/status ]]; then
  RSS_KB="$(sed -n 's/^VmRSS:[[:space:]]*\([0-9]*\) kB/\1/p' "/proc/$RSS_PID/status")"
fi
kill -TERM "$RSS_PID" 2>/dev/null
wait "$RSS_PID" 2>/dev/null
if [[ -n $RSS_KB && $RSS_KB =~ ^[0-9]+$ ]] && (( RSS_KB <= 5120 )); then
  t_ok "idle VmRSS <= 5120 KiB in --test-mode" "VmRSS=${RSS_KB} KiB"
else
  t_no "idle VmRSS <= 5120 KiB in --test-mode" "VmRSS=${RSS_KB:-unread} KiB log: $(tail -n 2 "$ROOT/rss-svc.log" 2>/dev/null)"
fi

t_section "live gates (fixture drives the real service; live mode only)"
OUT="$ROOT/out.txt"
timeout 150 python3 "$TESTS_SHELL_DIR/fixtures/cli/fixtures/clipboard-service.py" > "$OUT" 2>&1
PY_RC=$?
if [[ $PY_RC -ne 0 ]]; then
  t_note "clipboard-service.py exit code $PY_RC (assertions below use whatever ##KV## lines landed)"
fi
if ! grep -q '##DONE##' "$OUT"; then
  t_no "the clipboard-service probe reached ##DONE##" "$(tail -30 "$OUT")"
  SVC_PID_FINAL="$(sed -n 's/.*##KV## svcFinalPid=//p' "$OUT" | head -1)"
  cleanup_suite
  t_summary
  exit 1
fi
kv() { sed -n "s/.*##KV## $1=//p" "$OUT" | head -1; }
SVC_PID_FINAL="$(kv svcFinalPid)"

t_section "harness"
t_eq "multi-mime Wayland source compiled (cc + wayland-client)" "True" "$(kv multiBuildOk)"
t_eq "service started live (not --test-mode) and owns the bus name" "True" "$(kv svcReady)"
t_eq "service bus owner pid == spawned service pid" "True" "$(kv svcOwnerMatchesPid)"
t_note "service stderr log: $VB_CLIPBOARD_SVC_LOG (journal-equivalent for)"

t_section "typed replay (live custom 3-type source)"
t_eq "entry captured with all 3 offered types" "True" "$(kv c1EntryHas3Types)"
t_eq "wl-paste --list-types after capture shows the 3 types" "True" "$(kv c1ListTypes3)"
t_eq "text/plain;charset=utf-8 readback sha256 == source" "True" "$(kv c1PlainMatch)"
t_eq "text/html readback sha256 == source" "True" "$(kv c1HtmlMatch)"
t_eq "image/png readback sha256 == source (binary)" "True" "$(kv c1PngMatch)"
t_eq "Activate re-offers all 3 types with identical bytes" "True" "$(kv c1ActivateReplayOk)"
t_eq "Preview returns a materialized 0600 preview path for the image" "True" "$(kv c1PreviewOk)"
t_eq "the shell stream's full frame carries the image row" "True" "$(kv c1StreamOk)"
t_note "half/half: source, capture, service re-offer and wl-paste readback are live Wayland (custom 3-mime source; wl-copy cannot offer 3 types); store-level multi-payload semantics are additionally unit-proven by native/clipboard-unit"
t_note "observed: paste-types=$(kv c1PasteTypes) src-poll=$(kv c1SrcPoll) src-poll-early=$(kv c1SrcPollEarly) src-err=$(kv c1SrcErr) rows=$(kv c1Observed)"

t_section "source-exit persistence"
t_eq "wl-paste 1s after source client exit returns the bytes" "True" "$(kv c2PasteAfterExitOk)"
t_eq "offer/D-Bus owner pid is the service pid" "True" "$(kv c2OwnerIsService)"
t_eq "source pid differs from service pid (and is dead)" "True" "$(kv c2SourceGone)"

t_section "cut marker"
t_eq "entry carries x-special/gnome-copied-files marker" "True" "$(kv c3ListShowsMarker)"
t_eq "marker replayed verbatim via wl-paste --type (sha256)" "True" "$(kv c3MarkerMatch)"
t_eq "text/uri-list replayed alongside the marker" "True" "$(kv c3UriMatch)"
t_note "deviation: marker-only wl-copy offer has no primary payload and is dropped by the service, so the marker is offered FM-shaped (uri-list + marker) by the custom source; FM paste-move is not covered"

t_section "dedupe and pin rules"
t_eq "re-copy of held content moves it to the top (List order)" "True" "$(kv c5DedupeTopOk)"
t_eq "Pin via D-Bus succeeds" "True" "$(kv c5PinOk)"
t_eq "filler method recorded (D-Bus Offer bulk or live wl-copy)" "True" "$(kv c5FloodDone)"
t_note "filler method: $(kv c5FloodMethod)"
t_eq "pinned entry survives >20 unpinned flood (cap 20 unpinned kept)" "True" "$(kv c5PinnedSurvivesFlood)"
t_eq "pinned entry reloads after service restart" "True" "$(kv c5PinnedAfterRestart)"

t_section "command socket (shell mutation channel)"
t_eq "command socket exists with mode 0600" "True" "$(kv c8SockMode0600)"
t_eq "socket pin moves the row to the pinned bucket" "True" "$(kv c8PinOk)"
t_eq "socket unpin moves the row back" "True" "$(kv c8UnpinOk)"
t_eq "socket activate succeeds" "True" "$(kv c8ActivateOk)"
t_eq "socket rejects an unknown verb" "True" "$(kv c8BadRejected)"
t_eq "socket copy stores the text and takes the live selection" "True" "$(kv c8CopyOk)"
t_eq "socket clear removes the normal bucket with a count" "True" "$(kv c8ClearOk)"
t_eq "socket delete removes the row" "True" "$(kv c8DeleteOk)"

t_section "OfferAndSelect "
t_eq "OfferAndSelect stores the PNG and returns its row id" "True" "$(kv c9SuccessRowOk)"
t_eq "OfferAndSelect makes the PNG the current selection" "True" "$(kv c9SuccessSelectionOk)"
t_eq "oversize OfferAndSelect is refused with id 0" "True" "$(kv c9OversizeZero)"
t_eq "second OfferAndSelect during flight is refused with id 0" "True" "$(kv c9BusySecondZero)"
t_eq "first OfferAndSelect in flight stores and returns its id" "True" "$(kv c9BusyFirstStored)"
t_eq "first OfferAndSelect in flight becomes the current selection" "True" "$(kv c9BusySelectionOk)"

t_section "Screenshot clipboard handoff "
t_eq "vb-core-screenshot --clipboard exits 0" "0" "$(kv c10Exit)"
t_eq "screenshot JSON reports clipboard delivery and null holder pid" "True" "$(kv c10JsonOk)"
t_eq "clipboard contains the saved PNG after the tool exits" "True" "$(kv c10ClipboardExactPng)"
t_eq "no clipboard.png temp file is left behind" "True" "$(kv c10NoClipboardTemp)"

t_section "sensitive-data absence"
t_eq "entry listed as type secret with empty raw/preview" "True" "$(kv c4ListSecretTyped)"
t_eq "plaintext absent from List JSON (both buckets)" "True" "$(kv c4PlaintextAbsentFromList)"
t_eq "wl-paste returns the secret while the source lives" "True" "$(kv c4PasteWhileRunningOk)"
t_eq "Activate replay serves the secret after source death" "True" "$(kv c4ActivateReplayOk)"
t_eq "grep -r over temp state+runtime dirs + service log finds no S3CRET" "True" "$(kv c4AbsentCacheLog)"
t_eq "secret entry absent after service restart (never persisted)" "True" "$(kv c4SecretAbsentAfterRestart)"
t_note "journal half: service stderr log file grepped (journal-equivalent); init-system journal not touched"

t_section "shell independence"
t_eq "offer owner pid stable across live phases (no shell involved)" "True" "$(kv c6OwnerStable)"
t_eq "paste works at phase boundaries with stable owner" "True" "$(kv c6PasteAtBoundariesOk)"
t_note "note: this suite never starts qs/vibranium-shell, so independence holds by construction plus the stable owner pid above; the real-shell-restart variant (systemctl --user restart vibranium-shell) is manual and not claimed here"

t_section "startup while another client owns the selection"
t_eq "service starts under a foreign selection" "True" "$(kv foreignStarted)"
t_eq "no Wayland protocol error at startup" "True" "$(kv foreignNoProtocolError)"
t_eq "the loop idles (CPU ticks over 2 s: $(kv foreignIdleCpuTicks))" "True" "$(kv foreignIdle)"
t_eq "capture still works afterwards" "True" "$(kv foreignCaptureWorks)"

t_section "legacy file ignored + stream mirror"
t_eq "legacy clipboard.json seed is ignored (fresh SQLite store)" "True" "$(kv c7LegacyIgnoredOk)"
t_eq "no legacy secret plaintext in List JSON" "True" "$(kv c7NoPlainInList)"
t_eq "stream full frame carries a revision and List-ordered ids" "True" "$(kv c7StreamOk)"
t_eq "stream rows imported by real ClipboardLib.js (node)" "True" "$(kv c7NodeMatch)"
t_eq "ClipboardLib entryFromStored ids match the stream order" "$(kv c7ExpectedIds)" "$(kv c7NodeIds)"

t_section "cleanup"
cleanup_suite
t_eq "nested Hyprland process dead" "True" "$(_pid_dead "$HYPR_PID" && echo True || echo False)"
t_eq "private bus process dead" "True" "$(_pid_dead "$BUS_PID" && echo True || echo False)"
if [[ -n $SVC_PID_FINAL && $SVC_PID_FINAL =~ ^[0-9]+$ ]]; then
  t_eq "service process dead (recorded pid)" "True" "$(_pid_dead "$SVC_PID_FINAL" && echo True || echo False)"
else
  t_eq "service process dead (recorded pid)" "True" "$(kv svcAllDead)"
fi
t_eq "fixture-tracked clients (wl-copy/custom sources) all dead" "True" "$(kv clientsAllDead)"
t_note "cleanup detail: hypr-pid=$HYPR_PID bus-pid=$BUS_PID svc-pid=${SVC_PID_FINAL:-none} mode=$HYPR_MODE"
if [[ ! -e $SHORT ]]; then
  t_ok "cleanup: short runtime dir removed"
else
  t_no "cleanup: short runtime dir removed" "still present: $SHORT"
fi

t_summary
