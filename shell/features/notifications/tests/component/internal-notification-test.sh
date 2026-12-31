#!/bin/bash
_HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [[ -z ${VB_REPO_ROOT:-} ]]; then
  VB_REPO_ROOT="$(cd "$_HERE"/../../../../.. && pwd)"
  export VB_REPO_ROOT
fi
# Suite: the in-process notification post (Notifications.send and
# InternalNotification), plus Exec.notify's route to it and its fallback.
#
# Two probes, because the two halves of Exec.notify need different
# environments:
#
# internal-notification.qml imports the real qs.features.notifications
# module. On the offscreen platform that module cannot construct two things:
# NotificationsView (a LayerSurface/PanelWindow) and the qs.services module
# it pulls in for Privacy.shareOn (Screenshots reaches a LayerSurface too).
# The suite copies the shell tree into a throwaway directory and applies
# exactly two seams, each pinned below:
#
# - features/notifications/NotificationsView.qml becomes a bare Item.
# - features/notifications/Notifications.qml loses its
# `import qs.services as Core` line and its single
# `Core.Privacy.shareOn` read becomes `false`. Forced-share DND is the
# only behavior not under test; manual DND and the withdraw/flush path
# are still exercised.
#
# Everything else is the shipped file: send, admission, slot and tag
# replacement, the deadline policy, the card bound, history, dismissal and
# Exec.notify's in-process route.
#
# exec-notify-fallback.qml imports only qs.common, so it runs in the
# standard mirror. It records the notify-send argv through a stub on PATH and
# proves the fallback is byte-for-byte the argv the callers used to build.
#
# What this suite cannot observe, and records as skips:
# * the real NotificationsView / PanelWindow (no offscreen backend);
# * a rendered card (the view seam draws nothing);
# * forced-share DND (the Privacy seam).
source "$VB_REPO_ROOT/tests/shell/lib/lib.sh"
source "$VB_REPO_ROOT/tests/shell/lib/harness.sh"
source "$VB_REPO_ROOT/tests/shell/lib/qmlprobe.sh"

t_init "internal-notification" "the in-process post: object, send, slot/tag replace, DND, deadlines, bound, history, Exec route and fallback"

require_qs
require_tools dbus-run-session grep sed cp mktemp

WORK="$(mktemp -d "${TMPDIR:-/tmp}/vb-shell-internal-notification.XXXXXX")" || t_block "could not create a work directory"
STUB_BIN="$WORK/bin"
STUB_LOG="$WORK/notify-send.log"
mkdir -p "$STUB_BIN"

cleanup() {
  qp_teardown
  rm -rf "$WORK"
}
trap_add cleanup
# ---------------------------------------------------------------------------
# the module probe's seams
# ---------------------------------------------------------------------------
t_section "the module probe's two environment seams are pinned to the source"

SOURCE_QML="$SHELL_DIR/features/notifications/Notifications.qml"
CORE_REFS="$(grep -c 'Core\.' "$SOURCE_QML" || true)"
t_count "the source has exactly one Privacy read to seam out" 1 "$CORE_REFS"
if [[ $CORE_REFS -ne 1 ]]; then
  t_no "the module probe can run only while the seam matches" \
    "found $CORE_REFS Core references in Notifications.qml; update the seam in this suite"
  t_summary
  exit $?
fi

mkdir -p "$WORK/cfg"
cp -a "$SHELL_DIR/." "$WORK/cfg/" || t_block "could not copy the shell tree"
cp "$TESTS_SHELL_DIR/fixtures/qml/probes/internal-notification.qml" "$WORK/cfg/__probe.qml"
printf 'import QtQuick\nItem { width: 1; height: 1 }\n' >"$WORK/cfg/features/notifications/NotificationsView.qml"
sed -i '/^import qs\.services as Core$/d; s/Core\.Privacy\.shareOn/false/g' \
  "$WORK/cfg/features/notifications/Notifications.qml"

t_eq "the view seam is the bare item the singleton only needs to construct" \
  "$(printf 'import QtQuick\nItem { width: 1; height: 1 }')" \
  "$(cat "$WORK/cfg/features/notifications/NotificationsView.qml")"
t_count "the privacy seam removed every live Core reference" 0 \
  "$(grep -c 'Core\.' "$WORK/cfg/features/notifications/Notifications.qml" || true)"
t_count "the forced-share flag reads the seam constant" 1 \
  "$(grep -c 'dndForcedShare: false' "$WORK/cfg/features/notifications/Notifications.qml")"
t_note "the copy's NotificationsView is a 1x1 Item and dndForcedShare is false; every other line of the probe's module is the shipped file"

# ---------------------------------------------------------------------------
# the module probe
# ---------------------------------------------------------------------------
mkdir -p "$WORK/xdg-config" "$WORK/xdg-state" "$WORK/xdg-cache" "$WORK/runtime" "$WORK/runtime/vibranium"
chmod 700 "$WORK/runtime" "$WORK/runtime/vibranium"
MODULE_OUT="$WORK/module.log"

run_module_probe() {
  setsid dbus-run-session -- env \
    -u DISPLAY -u WAYLAND_DISPLAY -u QS_CONFIG_PATH -u QS_CONFIG_NAME -u QS_MANIFEST \
    QT_QPA_PLATFORM=offscreen \
    XDG_CONFIG_HOME="$WORK/xdg-config" \
    XDG_STATE_HOME="$WORK/xdg-state" \
    XDG_CACHE_HOME="$WORK/xdg-cache" \
    XDG_RUNTIME_DIR="$WORK/runtime" \
    VIBRANIUM="$VIBRANIUM_DIR" \
    VIBRANIUM_RUNTIME="$WORK/runtime/vibranium" \
    VIBRANIUM_STATE="$WORK/xdg-state" \
    VIBRANIUM_CACHE="$WORK/xdg-cache" \
    qs --no-color -p "$WORK/cfg/__probe.qml" >"$MODULE_OUT" 2>&1 &
  local pid=$! waited=0
  while ((waited < 600)); do
    grep -q '##DONE##' "$MODULE_OUT" 2>/dev/null && break
    kill -0 "$pid" 2>/dev/null || break
    sleep 0.05
    ((waited++))
  done
  kill -TERM -"$pid" 2>/dev/null
  wait "$pid" 2>/dev/null
  grep -q '##DONE##' "$MODULE_OUT"
}

t_section "the module probe finishes in a private session bus"
if ! run_module_probe; then
  t_no "the module probe reached ##DONE##" \
    "$(printf 'the probe did not finish.\n%s' "$(cat "$MODULE_OUT")")"
  t_summary
  exit $?
fi
_QP_OUT="$MODULE_OUT"
t_ok "the module probe reached ##DONE##"
t_not_contains "the module probe logged no QML runtime error" "ERROR qml:" "$MODULE_OUT"

# --- InternalNotification: the published surface ---------------------------
t_section "InternalNotification: the Notification surface and its defaults"
qp_assert "id defaults to 0" "defaults.id" "0"
qp_assert "slot defaults to 0" "defaults.slot" "0"
qp_assert "the content strings are the D-Bus defaults" "defaults.strings" \
  '{"summary":"","body":"","appName":"Vibranium","appIcon":"","desktopEntry":"","image":""}'
qp_assert "the state defaults and the internal marker" "defaults.state" \
  '{"urgency":1,"expireTimeout":-1,"hintsEmpty":true,"actionsEmpty":true,"hasActionIcons":false,"tracked":false,"internal":true,"closed":false}'

t_section "InternalNotification.adopt: strings, hints, actions and signals"
qp_assert "every content field is adopted, a number is stringified" "adopt.fields" \
  '{"summary":"42","body":"body","appName":"App","appIcon":"icon","desktopEntry":"desk","image":"img","urgency":2,"expireTimeout":2500,"hintValue":0.5,"actions":1}'
qp_assert "each adopted field fires its own change signal once" "adopt.signals" "1,1,1,1"
qp_assert "adopt(null) and adopt(undefined) are no-ops" "adopt.noop" "keep,2,99"

t_section "InternalNotification.adopt: malformed numbers fall back to the field default"
qp_assert "null is not Low and not 'never expire'" "adopt.null" "1,-1"
qp_assert "an empty string is not zero" "adopt.empty" "1,-1"
qp_assert "a numeric string is not an enum number" "adopt.strings" "1,-1"
qp_assert "an out-of-enum number and a boolean fall back" "adopt.outofrange" "1,-1"
qp_assert "zero is a real urgency and a real timeout" "adopt.zero" "0,0"
qp_assert "a fraction truncates; 1.5 is not an enum value" "adopt.fraction" "1,2500"
qp_assert "NaN and Infinity fall back" "adopt.nonfinite" "1,-1"
qp_assert "adopt({}) resets unknown fields but keeps the declared defaults" "adopt.reset" \
  '{"summary":"","appName":"Vibranium","urgency":1,"expireTimeout":-1,"hints":0,"actions":0}'

t_section "InternalNotification.closed: the two reasons, emitted once"
qp_assert "dismiss reports Dismissed and a later close is ignored" "closed.dismiss" "2,true"
qp_assert "expire reports Expired and a later dismiss is ignored" "closed.expire" "1,true"

# --- send: the admission path ----------------------------------------------
t_section "send: an empty notice is not admitted"
qp_assert "no options, null, an empty object and empty strings all answer 0" "send.empty" "0,0,0,0,0,0"

t_section "send: a plain notice enters the daemon like any other"
qp_assert "the id comes from the private positive range" "send.id.range" "true"
qp_assert "the entry holds an internal notification in slot 0" "send.entry" "true,true,true"
qp_assert "one tracked entry, one card, one history row" "send.counts" "1,1,1"
qp_assert "the live history row is keyed by the id and still open" "send.history" "true,true"
qp_assert "every field reaches the snapshot with its no-value answer" "send.snapshot" \
  '{"summary":"42","body":"body","appName":"Vibranium","appIcon":"i","desktopEntry":"d","image":"m","urgency":1,"expireTimeout":-1,"progress":-1,"vol":-1,"volMuted":false,"hideMeta":false,"preview":"","iconColor":"","replaceTag":"","actions":0}'
qp_assert "a second notice is a second id, entry, card and row" "send.second" "true,true,true,true"
qp_assert "the newest row is first in history and present in the pile" "send.order" "true,true"

# --- replaceId is a controller-side slot -----------------------------------
t_section "send: replaceId updates one card in place"
qp_assert "the same slot keeps the same id, entry, card and row" "replace.same" "true,true,true,true"
qp_assert "the content and the single history row both move" "replace.content" "two,2,two"
qp_assert "the replacement went through touch()" "replace.revisions" "true"
qp_assert "the returned id is accepted as the slot" "replace.byid" "true"
qp_assert "a fractional slot truncates to the same slot" "replace.trunc" "true"
qp_assert "0, a boolean and a word are not slots" "replace.ignored" "true,true,true,true"
qp_assert "those three sends all landed in slot 0" "replace.types" "0,0,0"
qp_assert "a leaving card is not revived; the next send is a new entry" "replace.after-dismiss" "true,true,true"

t_section "send: timeoutMs coercion and the full hint map"
qp_assert "'', true, NaN are no timeout; a numeric string and a fraction are" "timeout.coerce" "-1,-1,2500,-1,2500"
qp_assert "a malformed timeout takes the 5s default, not 'never expire'" "timeout.default-deadline" "5000,5000,2500"
qp_assert "the plain option names land in the hints the snapshot reads" "hints.snapshot" \
  '{"progress":0.25,"vol":42,"volMuted":true,"hideMeta":true,"preview":"/tmp/p.png","iconColor":"orange"}'
qp_assert "the named options win beside an unrelated caller hint" "hints.map" \
  '{"custom":"x","value":0.25,"x-vb-vol":42,"x-vb-vol-muted":true,"x-vb-hide-meta":true,"x-vb-preview":"/tmp/p.png","x-vb-icon-color":"orange"}'

# --- tags adopt, slots update ----------------------------------------------
t_section "send: a tag is adopted by the live card carrying it"
qp_assert "one entry, one card and one history row survive adoption" "tag.same" "true,true,true"
qp_assert "adoption carries the new notification's id" "tag.id" "true,true"
qp_assert "the keeper's content and tag move, its identity does not" "tag.entry" "vol,b,0.5"
qp_assert "the arrival clock is the keeper's, not the replacement's" "tag.clock" "true"
qp_assert "history keeps one row, now keyed by the adopted id" "tag.history" "true,true"
qp_assert "a slot replacement clears the tag the entry was keyed by" "tag.slot-clears" "true,true,true"
qp_assert "a later tagged send no longer finds that entry" "tag.no-stale" "true,2"
qp_assert "a tagged send can also carry a slot, and adoption moves it" "tag.slot-new" "true,12"
qp_assert "the adopted slot then answers replaceId" "tag.slot-replace" "true"

# --- DND --------------------------------------------------------------------
t_section "send: DND buffers internal notices and takes live cards down"
qp_assert "two held entries, no cards, both tracked" "dnd.held" "true,0,2,2"
qp_assert "lifting DND releases them in arrival order" "dnd.flushed" "2,0"
qp_assert "entering DND withdraws what is already up" "dnd.withdrawn" "0,2"
qp_assert "lifting DND brings it back" "dnd.returned" "2"
qp_assert "a replacement still updates a held card" "dnd.replace" "true,1,0"

# --- the pile bound --------------------------------------------------------
t_section "send: the arrival path applies the same eight-card bound"
qp_assert "ten transients leave eight holding a slot" "bound.live" "8"
qp_assert "the displaced transients are fading, not untracked" "bound.leaving" "true"
qp_assert "the two oldest are the ones that went" "bound.oldest" "true,true"
qp_assert "all ten are in history; the two dropped records say Expired" "bound.history" "10,2"
qp_assert "finishing the fades leaves exactly the eight shown" "bound.dropped" "8,8"
qp_assert "a full pile of no-deadline cards parks the newcomer in overflow" "bound.pinned" "8,1,8"
qp_assert "dismissing a pinned card promotes the waiter" "bound.promote" "0,false"

# --- dismissal and history -------------------------------------------------
t_section "send: dismissal and history answer for internal notices"
qp_assert "an internal notice has no actions to invoke" "action.none" "false"
qp_assert "markHandled drops the row but keeps the card" "action.handled" "true,1,0"
qp_assert "dismiss is one-shot and the manually handled row stays gone" "action.dismiss" "true,false,0"
qp_assert "dismissAll answers its count and leaves no history" "action.dismissAll" "2,0"
qp_assert "clear answers everything it held" "action.clear" "2"
qp_assert "clearHistory suppresses the row of a still-live notice" "history.clear-live" "0"
qp_assert "an automatic close after clearHistory does not write it back" "history.stay-clear" "0"

# --- Exec.notify routes in-process -----------------------------------------
t_section "Exec.notify routes to the registered daemon in-process"
qp_assert "the notifications unit registered itself" "exec.registered" "notifications"
qp_assert "the return is a numeric id, not a Process" "exec.type" "number"
qp_assert "Exec's options map onto the same send fields" "exec.mapped" \
  '{"summary":"Exec hello","body":"exec body","appName":"Probe","urgency":2,"expireTimeout":1234,"slot":42}'
qp_assert "critical urgency still removes the deadline" "exec.critical" "true,0"
qp_assert "notifyStatus shares slot 3, restarts the clock and keeps one card" "exec.status" "true,1,3,3000,Status two"
qp_assert "an empty notice answers 0 rather than spawning anything" "exec.empty" "0"
qp_assert "replaceId 0 still means no slot through Exec" "exec.zero-replace" "true"
qp_assert "a summary-only notice carries an empty body and the default app" "exec.plain" "number,plain,,Vibranium"

t_skip "the real NotificationsView / PanelWindow" "no offscreen PanelWindow backend; the view seam is a bare Item"
t_skip "a rendered notification card" "the view seam draws nothing; card geometry and paint are covered by the notifications UI suites"
t_skip "forced-share DND" "Privacy.shareOn is the one seamed input; manual and withdraw/flush DND are asserted above"

# ---------------------------------------------------------------------------
# deadlines, in the one place time has to pass
# ---------------------------------------------------------------------------
t_section "send: timeoutMs and the hint decide the deadline, and the timer fires it"
qp_assert "40ms from the option, 40ms from the hint, 0 pinned, critical pinned, 5s default" "deadline.armed" "40,40,0,0,5000"
qp_assert "0 and critical are persistent; a 40ms notice is not" "deadline.persistent" "true,true,false"
qp_assert "the two 40ms entries expired and were dropped" "deadline.expired" "true,true"
qp_assert "the pinned, critical and default notices are still up" "deadline.kept" "true,true,true"
qp_assert "expiry is recorded as reason 1, from the option" "deadline.reason" "1"
qp_assert "and from the x-vb-timeout hint" "deadline.hint-reason" "1"

t_section "the module probe"
qp_assert "the probe ran without throwing" "probe.error" ""

# ---------------------------------------------------------------------------
# Exec.notify's fallback: no registered unit, a recording notify-send
# ---------------------------------------------------------------------------
t_section "Exec.notify falls back to the old notify-send argv"
cat >"$STUB_BIN/notify-send" <<'EOF'
#!/bin/bash
# One write per invocation: the three fallback calls run concurrently, and a
# prefix and an args line in two writes can be interleaved with another
# child's. $0 is the resolved path when the script is found through PATH, so
# argv[0] is recorded by name rather than as the temporary directory.
line='<notify-send>'
for arg in "$@"; do line+="<$arg>"; done
printf '%s\n' "$line" >> "$VB_STUB_LOG"
exit 0
EOF
chmod +x "$STUB_BIN/notify-send"
: >"$STUB_LOG"
export VB_STUB_LOG="$STUB_LOG"
export PATH="$STUB_BIN:$PATH"

if ! qp_run "$TESTS_SHELL_DIR/fixtures/qml/probes/exec-notify-fallback.qml" 30; then
  t_no "the fallback probe reached ##DONE##" \
    "$(printf 'the probe did not finish.\n%s' "$(qp_out)")"
  t_summary
  exit $?
fi

qp_assert "the notifications unit is genuinely absent" "fallback.unregistered" "true"
qp_assert "the fallback returns a Process with an argv" "fallback.kind" "true,true"
qp_assert "the default argv is the old four-word form, with no empty body" "fallback.command.1" \
  "notify-send|-a|Vibranium|Fallback one"
qp_assert "app, urgency, replace-id and timeout survive in their old positions" "fallback.command.2" \
  "notify-send|-a|Probe|-u|critical|-r|7|-t|0|Fallback two|body text"
qp_assert "notifyStatus still spells -r 3 -t 3000" "fallback.command.3" \
  "notify-send|-a|Vibranium|-r|3|-t|3000|Status|line"
qp_assert "the fallback probe ran without throwing" "probe.error" ""

t_count "the stub was actually executed once per fallback call" 3 \
  "$(grep -c '<' "$STUB_LOG" || true)"
t_contains "the default call reached the child with that exact argv" \
  "<notify-send><-a><Vibranium><Fallback one>" "$(cat "$STUB_LOG")"
t_contains "the optioned call reached the child with that exact argv" \
  "<notify-send><-a><Probe><-u><critical><-r><7><-t><0><Fallback two><body text>" "$(cat "$STUB_LOG")"
t_contains "the status call reached the child with that exact argv" \
  "<notify-send><-a><Vibranium><-r><3><-t><3000><Status><line>" "$(cat "$STUB_LOG")"

t_summary
