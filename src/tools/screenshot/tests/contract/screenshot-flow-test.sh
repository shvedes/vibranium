#!/bin/bash
_HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [[ -z ${VB_REPO_ROOT:-} ]]; then
  VB_REPO_ROOT="$(cd "$_HERE"/../../../../.. && pwd)"
  export VB_REPO_ROOT
fi
# Suite: screenshot-flow - headless contracts for the screenshot
# proxy, with no compositor and no session mutation.
#
# Part 1 runs the real vb-core-screenshot artifact offscreen (no
# WAYLAND_DISPLAY): probe/help/usage shapes, the --json error path and
# the portal window gate, all pinned to what the binary actually does
# offscreen (src/tools/screenshot/ARCHITECTURE.md + its component
# tests/run.sh headless subset).
#
# Part 2 loads ScreenshotsProxy.qml in a qs probe against a fake
# vb-core-screenshot recording argv: the pure translation table, exit-code
# mapping, the picker visit through AnnotationActions, annotate via
# the binary's --annotate flag (its Annotation1 leg is proven by
# cli/annotation-contract) and quiesce refusal. The fake answers
# canned exits per run (FAKE_SS_MODE); live capture needs a
# compositor and is not claimed here.

source "$VB_REPO_ROOT/tests/shell/lib/lib.sh"
source "$VB_REPO_ROOT/tests/shell/lib/harness.sh"
source "$VB_REPO_ROOT/tests/shell/lib/qmlprobe.sh"

t_init "screenshot-flow" "vb-core-screenshot flag CLI offscreen and ScreenshotsProxy translation"

require_qs
require_tools timeout grep
trap_add qp_teardown

# Runner resolves the real binary only via the declared screenshot
# artifact (fail-closed below if unset); direct runs keep the
# legacy dev-build fallback. Same arrangement as cli/clipboard-service.
if [[ -z ${VB_TEST_RUN_ID:-} ]]; then
  BIN="${VB_SCREENSHOT_BIN:-$VIBRANIUM_DIR/src/tools/screenshot/build/bin/vb-core-screenshot}"
elif [[ -z ${VB_SCREENSHOT_BIN:-} ]]; then
  t_block "screenshot: declared artifact env VB_SCREENSHOT_BIN unset under runner"
else
  BIN="$VB_SCREENSHOT_BIN"
fi
if [[ ! -x $BIN ]]; then
  t_block "vb-core-screenshot not prepared (runner artifact or dev build missing): $BIN"
fi
t_ok "screenshot artifact is prepared" "bin=$BIN"

WORK="$(mktemp -d "${TMPDIR:-/tmp}/vb-screenshot-flow.XXXXXX")"
trap_add "rm -rf \"$WORK\""
mkdir -p "$WORK/bin" "$WORK/run" "$WORK/pictures"
chmod 700 "$WORK/run"
export XDG_RUNTIME_DIR="$WORK/run"
export XDG_PICTURES_DIR="$WORK/pictures"
OUT="$WORK/stdout.txt"
ERR="$WORK/stderr.txt"
RC=0

run_bin() {
  env -u WAYLAND_DISPLAY timeout 30 "$BIN" "$@" >"$OUT" 2>"$ERR"
  RC=$?
}

# ---------------------------------------------------------------------------
t_section "the binary, offscreen: probe, help and usage"

run_bin --probe
t_eq "probe exits 0" "0" "$RC"
t_eq "probe handshake is exact" '{"event": "ready", "protocol": 1}' "$(cat "$OUT")"
t_empty "probe stderr stays clean" "$(cat "$ERR")"

run_bin --help
t_eq "help exits 0" "0" "$RC"
t_true "help prints the Usage line" grep -q '^Usage: vb-core-screenshot \[OPTIONS\]' "$OUT"
t_true "help prints Options" grep -q '^Options:' "$OUT"
t_not_contains "help no longer names the editor seam" "VIBRANIUM_SCREENSHOT_EDITOR" "$(cat "$OUT")"

run_bin --bogus
t_eq "unknown option exits 2" "2" "$RC"
t_empty "usage error prints no stdout" "$(cat "$OUT")"
t_true "usage error names the option" grep -qF "vb-core-screenshot: unrecognized option '--bogus'" "$ERR"
t_true "usage error carries the Try trailer" \
  grep -qFx "Try 'vb-core-screenshot --help' for more information." "$ERR"

run_bin --region=12x34
t_eq "bad region syntax exits 2" "2" "$RC"
t_true "bad region is a usage error" grep -qF "vb-core-screenshot: --region: region must have the form" "$ERR"

run_bin --window=bogus
t_eq "bad window value exits 2" "2" "$RC"
t_true "bad window value is a usage error" grep -qF "vb-core-screenshot: --window must be 'active' or 'pick'" "$ERR"

run_bin --from-stdin --region
t_eq "--from-stdin with a capture target exits 2" "2" "$RC"
t_true "--from-stdin target conflict is a usage error" \
  grep -qF "vb-core-screenshot: --from-stdin cannot be combined with a capture target" "$ERR"

# Delivery-only stdin handoff used by the shell picker: the tool decodes the
# PNG line and runs the same save, clipboard and JSON path as a capture.
PNG_B64='iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII='
printf '%s\n' "data:image/png;base64,$PNG_B64" | \
  env -u WAYLAND_DISPLAY timeout 30 "$BIN" --from-stdin --save --json >"$OUT" 2>"$ERR"
RC=$?
t_eq "--from-stdin delivery exits 0" "0" "$RC"
t_empty "--from-stdin stderr stays clean" "$(cat "$ERR")"
STDIN_SAVED="$(python3 - "$OUT" <<'PY'
import json, sys
obj = json.load(open(sys.argv[1], encoding='utf-8'))
assert obj.get('outcome') == 'success'
assert obj.get('verb') == 'image'
paths = obj.get('paths') or []
print(paths[0] if len(paths) == 1 else '')
PY
)"
t_true "--from-stdin saved one PNG" test -n "$STDIN_SAVED"
t_true "--from-stdin saved path is a valid PNG" python3 - "$STDIN_SAVED" <<'PY'
import sys
with open(sys.argv[1], 'rb') as fh:
    sys.exit(0 if fh.read(8) == b'\x89PNG\r\n\x1a\n' else 1)
PY

printf 'not-a-png\n' | \
  env -u WAYLAND_DISPLAY timeout 30 "$BIN" --from-stdin --save --json >"$OUT" 2>"$ERR"
RC=$?
t_eq "--from-stdin with invalid data exits 3" "3" "$RC"
t_true "--from-stdin invalid data reports a capture error" \
  grep -q '^error: capture:' "$ERR"

# ---------------------------------------------------------------------------
t_section "the binary, offscreen: --json errors and the portal gate"

# Errors are unchanged by --json (ARCHITECTURE.md): the unsupported
# portal-all path answers exit 2 with one stderr error line and no
# stdout object, with or without a bus.
run_bin --all --portal --json
t_eq "json unsupported exits 2" "2" "$RC"
t_empty "json error prints no stdout object" "$(cat "$OUT")"
t_true "json error is one unsupported error line" grep -q '^error: unsupported:' "$ERR"

# Window capture offscreen: with no session bus the portal read fails
# as unsupported (exit 2), never as a capture. The bus address is
# pinned to an absent socket so the lane is deterministic.
env -u WAYLAND_DISPLAY DBUS_SESSION_BUS_ADDRESS="unix:path=$WORK/no-bus" \
  timeout 20 "$BIN" --window=active --timeout 10 --json >"$OUT" 2>"$ERR"
RC=$?
t_eq "window offscreen exits 2" "2" "$RC"
t_empty "window offscreen prints no stdout" "$(cat "$OUT")"
t_true "window offscreen is unsupported" grep -q '^error: unsupported:' "$ERR"

run_bin --clipboard-holder
t_eq "removed --clipboard-holder mode is a usage error" "2" "$RC"
t_true "removed mode reports unknown option" \
  grep -qF "vb-core-screenshot: unrecognized option '--clipboard-holder'" "$ERR"

# ---------------------------------------------------------------------------
t_section "static contracts (socket pick, no editor, OfferAndSelect)"
SCREENSHOT_SRC="$VIBRANIUM_DIR/src/tools/screenshot/src"
t_false "screenshot sources read no editor environment variable" \
  grep -R -n -E 'VIBRANIUM_SCREENSHOT_EDITOR|defaultEditorCommand|qEnvironmentVariable\("EDITOR"\)' "$SCREENSHOT_SRC"
t_false "shell pick does not spawn vb-shell or use QProcess" \
  grep -n -E 'QProcess|setProgram\(|vb-shell' "$SCREENSHOT_SRC/shell_pick.cpp"
t_true "shell pick uses the shared ShellClient" \
  grep -qF 'vb::cli::ShellClient' "$SCREENSHOT_SRC/shell_pick.cpp"
t_true "shell pick sends a v1 call request" \
  grep -qF 'literalFrom' "$SCREENSHOT_SRC/shell_pick.cpp"
t_false "clipboard holder source is gone" \
  test -e "$SCREENSHOT_SRC/clipboard_holder.cpp"
t_false "clipboard holder mode is gone" \
  grep -R -n -- '--clipboard-holder' "$SCREENSHOT_SRC"
t_false "clipboard holder timeout env is gone" \
  grep -R -n 'VIBRANIUM_SCREENSHOT_CLIPBOARD_TIMEOUT' "$SCREENSHOT_SRC"
t_true "clipboard offer calls OfferAndSelect" \
  grep -qF 'OfferAndSelect' "$SCREENSHOT_SRC/clipboard_offer.cpp"
t_false "clipboard handoff writes no PNG temp file" \
  grep -R -n 'clipboard.png' "$SCREENSHOT_SRC"
t_true "annotation uses only Annotation1" \
  grep -qF 'org.vibranium.Annotation1' "$SCREENSHOT_SRC/annotate.cpp"

# ---------------------------------------------------------------------------
t_section "the proxy: fake vb-core-screenshot"

cat >"$WORK/bin/vb-core-screenshot" <<'FAKE'
#!/bin/bash
printf '%s\n' "$*" >>"$FAKE_SS_LOG"
if [[ ${1:-} == --probe ]]; then
  printf '%s\n' '{"event": "ready", "protocol": 1}'
  exit "${FAKE_SS_PROBE_RC:-0}"
fi
if [[ ${1:-} == --from-stdin ]]; then
  IFS= read -r payload || payload=""
  printf '%s' "$payload" >"${FAKE_SS_STDIN:-/dev/null}"
fi
case ${FAKE_SS_MODE:-ok} in
  ok) printf '{"outcome":"success","verb":"region","paths":["%s"],"clipboard":true,"clipboard_holder_pid":null,"annotated":false}\n' "$FAKE_SS_SAVED" ;;
  cancel) printf 'error: cancelled: user cancelled\n' >&2; exit 1 ;;
  unavailable) printf 'error: unsupported: portal unavailable\n' >&2; exit 2 ;;
  deliveryfail) printf 'error: clipboard: offer declined\n' >&2; exit 4 ;;
  *) printf 'error: capture: fake mode unknown\n' >&2; exit 3 ;;
esac
FAKE
chmod +x "$WORK/bin/vb-core-screenshot"
printf 'fake png placeholder\n' >"$WORK/shot.png"

export FAKE_SS_BIN="$WORK/bin/vb-core-screenshot"
export FAKE_SS_SAVED="$WORK/shot.png"
PROBE="$TESTS_SHELL_DIR/fixtures/cli/fixtures/screenshot-flow-probe.qml"

run_probe() {
  local mode="$1" log="$2"
  export FAKE_SS_MODE="$mode"
  export FAKE_SS_LOG="$log"
  export FAKE_SS_STDIN="$WORK/stdin-$mode"
  : >"$log"
  : >"$FAKE_SS_STDIN"
  if ! qp_run "$PROBE" 45; then
    t_no "the probe reached ##DONE## ($mode)" "$(printf 'the probe did not finish.\n%s' "$(qp_out)")"
    t_summary
    exit $?
  fi
  qp_assert "the probe ran without throwing ($mode)" "probe.error" ""
}

# --- ok lane: translation, picker visit, annotate forward, quiesce ---
run_probe ok "$WORK/ok.log"

t_section "pure capture translation (argv without argv0)"
qp_assert "screen plan" "plan.screen" "--output eDP-1 --save --clipboard --json"
qp_assert "region copy plan" "plan.region" "--region --save --clipboard --json"
qp_assert "window plan picks" "plan.window" "--window=pick --save --clipboard --json"
qp_assert "window current plan is active" "plan.windowCurrent" "--window=active --save --clipboard --json"
qp_assert "plain suppresses the annotate forward" "plan.plainSave.annotate" "false"
qp_assert "auto-annotate plan flags the forward" "plan.autoAnnotate.annotate" "true"
qp_assert "auto-annotate plan passes --annotate to the binary" \
  "plan.autoAnnotate.argv" "--output eDP-1 --annotate --save --clipboard --json"
qp_assert "no-save plan" "plan.noSave.argv" "--output eDP-1 --no-save --clipboard --json"
qp_assert "picker save plan reads stdin" "plan.picker.save" "--from-stdin --save --clipboard --json"
qp_assert "picker auto-annotate plan reads stdin" "plan.picker.auto" "--from-stdin --annotate --save --clipboard --json"
qp_assert "picker no-save plan reads stdin" "plan.picker.noSave" "--from-stdin --no-save --clipboard --json"
qp_assert "current off window is refused" "plan.badSub.error" "error: 'current' is only valid with window"
qp_assert "screen without an output name is refused" "plan.screenNoName.error" "error: capture refused"

t_section "pure exit mapping"
qp_assert "exit 0 is ok" "exit0.code" "ok"
qp_assert "exit 0 reply" "exit0.reply" "ok"
qp_assert "exit 0 paths" "exit0.paths" "/x/a.png"
qp_assert "exit 1 is refused" "exit1.code" "refused"
qp_assert "exit 1 reply" "exit1.reply" "refused: capture cancelled"
qp_assert "exit 1 client rc" "exit1.clientRc" "1"
qp_assert "exit 2 is unavailable" "exit2.code" "unavailable"
qp_assert "exit 2 reply" "exit2.reply" "unavailable: unsupported: portal unavailable"
qp_assert "exit 3 is invalid-argument" "exit3.code" "invalid-argument"
qp_assert "exit 3 reply" "exit3.reply" "error: capture failed"
qp_assert "exit 3 client rc" "exit3.clientRc" "2"
qp_assert "exit 4 is unavailable" "exit4.code" "unavailable"
qp_assert "exit 4 reply" "exit4.reply" "unavailable: clipboard: offer declined"

t_section "quiesce refuses new work"
qp_assert "quiesce envelope ok" "quiesce.ok" "true"
qp_assert "quiesce data quiesced" "quiesce.quiesced" "true"
qp_assert "quiesce data sha256 is null (no legacy file owner)" "quiesce.sha256" "null"
qp_assert "quiesced capture is refused" "quiesce.capture.reply" "error: capture refused"
qp_assert "quiesced picker is refused" "quiesce.picker.reply" "error: picker unavailable"
qp_assert "unquiesce clears" "unquiesce.quiesced" "false"

t_section "app mode settlement (fake exit 0)"
qp_assert "app screen sync reply" "app.screen.syncReply" "ok"
qp_assert "app region sync reply" "app.region.syncReply" "ok"
qp_assert "app window current sync reply" "app.windowCurrent.syncReply" "ok"
qp_assert "app window sync reply" "app.window.syncReply" "ok"
qp_assert "app annotate sync reply" "app.ann.syncReply" "ok"
qp_assert "app settled exit code" "app.lastResult.exitCode" "0"
qp_assert "app settled code" "app.lastResult.code" "ok"
qp_assert "app last path is the saved file" "app.lastPath" "$WORK/shot.png"
qp_assert "app annotate instance last path" "app.ann.lastPath" "$WORK/shot.png"
qp_assert "annotate instance last path" "app.ann.lastPath" "$WORK/shot.png"
qp_assert "app probe state" "app.probeState" "ok"
qp_assert "app settled count" "app.settledCount" "5"
qp_assert "the picker visit settles and closes" "picker.stub.calls" "open,close,open,close"

t_section "app mode argv as recorded by the fake binary"
t_true "screen argv" grep -Fxq -- "--output eDP-1 --save --clipboard --json" "$WORK/ok.log"
t_true "region argv" grep -Fxq -- "--region --save --clipboard --json" "$WORK/ok.log"
t_true "window pick argv" grep -Fxq -- "--window=pick --save --clipboard --json" "$WORK/ok.log"
t_true "window active argv" grep -Fxq -- "--window=active --save --clipboard --json" "$WORK/ok.log"
t_true "binary probe ran" grep -Fxq -- "--probe" "$WORK/ok.log"
t_true "picker delivery argv reads the PNG on stdin" \
  grep -Fxq -- "--from-stdin --save --clipboard --json" "$WORK/ok.log"
t_eq "picker delivery carries the cropped PNG" \
  "data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=" \
  "$(cat "$WORK/stdin-ok")"
t_eq "picker delivery runs one job and never a region recapture" "1" \
  "$(grep -Fxc -- "--from-stdin --save --clipboard --json" "$WORK/ok.log")"
t_false "no picker region recapture argv is recorded" \
  grep -Eq -- '^--output .*--region=' "$WORK/ok.log"
t_true "standalone annotate reaches the binary exactly once" \
  grep -Fxq -- "--output eDP-1 --annotate --save --clipboard --json" "$WORK/ok.log"
t_eq "exactly one --annotate argv line was recorded" "1" \
  "$(grep -ac -- "--annotate" "$WORK/ok.log")"

# --- cancel lane: exit 1 settles refused, nothing forwarded or kept ---
run_probe cancel "$WORK/cancel.log"
t_section "app mode settlement (fake exit 1, cancelled)"
qp_assert "cancel settled exit code" "app.lastResult.exitCode" "1"
qp_assert "cancel settled code" "app.lastResult.code" "refused"
qp_assert "cancel settled reply" "app.lastResult.reply" "refused: capture cancelled"
qp_assert "cancel keeps no last path" "app.lastPath" ""
qp_assert "cancel still probed ok" "app.probeState" "ok"
t_true "cancel screen argv still recorded" \
  grep -Fxq -- "--output eDP-1 --save --clipboard --json" "$WORK/cancel.log"

# --- delivery-failure lane: exit 4 settles unavailable, nothing kept ---
run_probe deliveryfail "$WORK/delivery.log"
t_section "app mode settlement (fake exit 4, delivery failed)"
qp_assert "delivery settled exit code" "app.lastResult.exitCode" "4"
qp_assert "delivery settled code" "app.lastResult.code" "unavailable"
qp_assert "delivery settled reply" "app.lastResult.reply" "unavailable: clipboard: offer declined"
qp_assert "delivery keeps no last path" "app.lastPath" ""

t_summary
