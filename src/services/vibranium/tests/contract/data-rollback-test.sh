#!/bin/bash
_HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [[ -z ${VB_REPO_ROOT:-} ]]; then
  VB_REPO_ROOT="$(cd "$_HERE"/../../../../.. && pwd)"
  export VB_REPO_ROOT
fi
# Suite: static/data-rollback - schema/data rollback:
# the HEAD (pre-daemon) Settings.qml must read daemon-written files
# with no fault and the same values. The daemon binary seeds a
# scratch HOME (settings.json, settings.env, pub/); the HEAD tree is
# extracted from git into a scratch mirror and its Settings singleton
# is driven offscreen through a QS probe, exactly as the shell loads
# it. Values are compared against the daemon CLI's own reads.

source "$VB_REPO_ROOT/tests/shell/lib/lib.sh"
source "$VB_REPO_ROOT/tests/shell/lib/harness.sh"
source "$VB_REPO_ROOT/tests/shell/lib/nativebuild.sh"

t_init "data-rollback" "HEAD Settings.qml reads daemon-written files fault-free"

require_tools bash git make python3 tar timeout grep

TMP="$(mktemp -d "${TMPDIR:-/tmp}/vb-data-rollback.XXXXXX")"
trap_add 'rm -rf "$TMP"'

t_section "the daemon binary"
if [[ -n ${VB_TEST_RUN_ID:-} ]]; then
  DAEMON_BIN=""
  if [[ -n ${VB_TEST_ARTIFACT_VIBRANIUM:-} && -x ${VB_TEST_ARTIFACT_VIBRANIUM:-}/bin/vibranium ]]; then
    DAEMON_BIN="$VB_TEST_ARTIFACT_VIBRANIUM/bin/vibranium"
  elif [[ -n ${VIBRANIUM_DAEMON_BACKEND:-} && -x ${VIBRANIUM_DAEMON_BACKEND:-} ]]; then
    DAEMON_BIN="$VIBRANIUM_DAEMON_BACKEND"
  fi
else
  DAEMON_BIN="$VIBRANIUM_DIR/src/services/vibranium/build/bin/vibranium"
  if [[ ! -x "$DAEMON_BIN" ]] &&
    native_build "$VIBRANIUM_DIR/src/services/vibranium" "$TMP/vdbuild" >/dev/null 2>&1 &&
    [[ -x "$TMP/vdbuild/bin/vibranium" ]]; then
    DAEMON_BIN="$TMP/vdbuild/bin/vibranium"
  fi
fi
if [[ -z "$DAEMON_BIN" || ! -x "$DAEMON_BIN" ]]; then
  t_block "vibranium binary unavailable for seeding daemon-written files"
fi
t_ok "vibranium prepared" "$DAEMON_BIN"

# Scratch roots in the conventional layout so both the daemon
# (XDG_CONFIG_HOME) and HEAD Settings (~/.config) see the same files.
ROOT="$TMP/root"
export HOME="$ROOT/home"
export XDG_CONFIG_HOME="$HOME/.config"
export XDG_RUNTIME_DIR="$ROOT/run"
export VIBRANIUM_RUNTIME="$ROOT/run/vibranium"
export VIBRANIUM_STATE="$ROOT/state"
export VIBRANIUM_STATE_FOR_DAEMON="$ROOT/state"
mkdir -p "$XDG_CONFIG_HOME/vibranium" "$VIBRANIUM_RUNTIME" "$VIBRANIUM_STATE"
printf '{}\n' > "$XDG_CONFIG_HOME/vibranium/settings.json"
SETTINGS_FILE="$XDG_CONFIG_HOME/vibranium/settings.json"

daemon_cli() {
  # daemon_cli <expected-rc> <stdin> -- <args...>; LAST_OUT holds the reply.
  local want="$1" input="$2"
  shift 2
  [[ "$1" == "--" ]] && shift
  LAST_OUT="$(printf '%s' "$input" | timeout 30 "$DAEMON_BIN" "$@" 2>"$TMP/daemon-cli.err")"
  LAST_RC=$?
  t_eq "daemon $* exits $want" "$want" "$LAST_RC"
}

jget() {
  # jget <python-expr-on-d> - evaluate against LAST_OUT.
  printf '%s' "$LAST_OUT" | python3 -c "
import json, sys
d = json.load(sys.stdin)
print($1)
" 2>/dev/null || printf 'PARSE_ERROR'
}

t_section "daemon writes the files"
# The daemon resolves its catalog through VIBRANIUM; seed against the
# live tree, then point VIBRANIUM at the HEAD mirror for the probe.
export VIBRANIUM="$VIBRANIUM_DIR"
daemon_cli 0 "60" -- settings set RECORDING_FPS
daemon_cli 0 "" -- settings toggle shell.idle.enabled
daemon_cli 0 "" -- env ensure
daemon_cli 0 "" -- --json settings get RECORDING_FPS
FPS_WANT="$(jget "d['result']['value']")"
daemon_cli 0 "" -- --json settings get shell.idle.enabled
IDLE_WANT="$(jget "str(d['result']['value']).lower()")"
t_eq "daemon recorded RECORDING_FPS" "60" "$FPS_WANT"
t_file "daemon wrote settings.json" "$SETTINGS_FILE"
t_file "daemon rendered settings.env" "$VIBRANIUM_RUNTIME/settings.env"
t_file "daemon published settings.pub.json" "$VIBRANIUM_RUNTIME/pub/settings.pub.json"
t_file "daemon published the manifest" "$VIBRANIUM_RUNTIME/pub/manifest.json"
SETTINGS_SHA_BEFORE="$(sha256sum "$SETTINGS_FILE" | cut -d' ' -f1)"

t_section "the HEAD tree mirror"
HEAD_SHA="$(git -C "$VIBRANIUM_DIR" rev-parse HEAD)"
mkdir -p "$TMP/head"
if git -C "$VIBRANIUM_DIR" archive HEAD | tar -x -C "$TMP/head" 2>"$TMP/archive.err"; then
  t_ok "HEAD tree extracted" "$HEAD_SHA"
else
  t_no "HEAD tree extracted" "$(cat "$TMP/archive.err")"
  t_summary
  exit 1
fi
t_file "HEAD Settings.qml present in mirror" "$TMP/head/shell/common/settings/Settings.qml"
MIRROR_SHA="$(sha256sum "$TMP/head/shell/common/settings/Settings.qml" | cut -d' ' -f1)"
HEAD_SHA_FILE="$(git -C "$VIBRANIUM_DIR" show HEAD:shell/common/settings/Settings.qml | sha256sum | cut -d' ' -f1)"
t_eq "mirror Settings.qml is byte-identical to HEAD" "$HEAD_SHA_FILE" "$MIRROR_SHA"
t_file "HEAD catalog present in mirror" "$TMP/head/shell/common/settings/catalog.jsonc"
export VIBRANIUM="$TMP/head"

t_section "HEAD Settings offscreen against daemon files"
if command -v qs >/dev/null 2>&1; then
  CFG="$TMP/head/shell"
  cat > "$CFG/__data_rollback_probe.qml" <<'EOF'
import QtQml
import QtQuick
import Quickshell
import Quickshell.Io
import qs.common

Item {
  id: root
  width: 1
  height: 1

  function kv(k, v) { console.log("##KV## " + k + "=" + v) }

  Timer {
    id: poll
    interval: 200
    repeat: true
    running: true
    onTriggered: {
      if (!Settings.ready || !Settings._pubMode)
        return
      poll.stop()
      kv("ready", String(Settings.ready))
      kv("pubMode", String(Settings._pubMode))
      kv("faulted", String(Settings.faulted))
      kv("fault", String(Settings.fault))
      kv("writeFault", String(Settings.writeFault))
      kv("fps", String(Settings.value("RECORDING_FPS")))
      kv("idle_enabled", String(Settings.value("shell.idle.enabled")))
      console.log("##DONE##")
      Qt.quit()
    }
  }

  Timer {
    interval: 15000
    running: true
    onTriggered: {
      kv("timeout_ready", String(Settings.ready))
      kv("timeout_pubMode", String(Settings._pubMode))
      kv("timeout_faulted", String(Settings.faulted))
      console.log("##ERROR## HEAD Settings never became ready")
      console.log("##DONE##")
    }
  }
}
EOF

  setsid env QT_QPA_PLATFORM=offscreen QML_IMPORT_PATH="$VIBRANIUM_DIR/src/ui-kit" \
    qs --no-color -p "$CFG/__data_rollback_probe.qml" >"$TMP/probe.log" 2>&1 &
  QS_PID=$!
  QS_RC=1
  for _ in $(seq 1 200); do
    if grep -aq '##DONE##' "$TMP/probe.log" 2>/dev/null; then
      QS_RC=0
      break
    fi
    kill -0 "$QS_PID" 2>/dev/null || break
    sleep 0.1
  done
  kill -TERM -"$QS_PID" 2>/dev/null || true
  for _ in $(seq 1 40); do
    kill -0 "$QS_PID" 2>/dev/null || break
    sleep 0.05
  done
  kill -KILL -"$QS_PID" 2>/dev/null || true
  wait "$QS_PID" 2>/dev/null || true

  probe_kv() {
    grep -a "##KV## $1=" "$TMP/probe.log" 2>/dev/null | tail -n 1 | sed "s/.*##KV## $1=//; s/\r$//"
  }

  t_eq "probe reached DONE" "0" "$QS_RC"
  t_eq "HEAD Settings ready" "true" "$(probe_kv ready)"
  t_eq "HEAD Settings not faulted" "false" "$(probe_kv faulted)"
  t_eq "HEAD Settings fault empty" "" "$(probe_kv fault)"
  t_eq "HEAD Settings writeFault empty" "" "$(probe_kv writeFault)"
  t_eq "RECORDING_FPS matches daemon" "$FPS_WANT" "$(probe_kv fps)"
  t_eq "shell.idle.enabled matches daemon" "$IDLE_WANT" "$(probe_kv idle_enabled)"
  t_not_contains "no ERROR record" "##ERROR##" "$(cat "$TMP/probe.log")"
else
  t_skip "HEAD Settings probe" "qs unavailable"
fi

t_section "the read did not rewrite the user's file"
t_eq "settings.json untouched by the HEAD read" "$SETTINGS_SHA_BEFORE" \
  "$(sha256sum "$SETTINGS_FILE" | cut -d' ' -f1)"

t_summary
