#!/bin/bash
_HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [[ -z ${VB_REPO_ROOT:-} ]]; then
  VB_REPO_ROOT="$(cd "$_HERE"/../../../../.. && pwd)"
  export VB_REPO_ROOT
fi
# Suite: audio-settings-native - the Audio Settings C++ backend.
#
# The backend comes from the declared `audio-settings` artifact (the
# same prepared build whose unit binary the
# `native/audio-settings-unit` target runs; under the runner this
# suite never compiles anything itself, and a preparation failure
# BLOCKs it before it starts). Clean compilation is verified by the
# clean-build profile (see ARCHITECTURE.md: --profile clean-build
# --cache-mode cold), which forces artifact preparation to build from
# source. The pairing/equalizer unit tests are asserted by
# `native/audio-settings-unit`, not recompiled here.
# The prepared binary is driven over stdin/stdout with isolated
# state/runtime dirs and no PipeWire daemon, so this suite exercises
# the real protocol (handshake, equalizer persistence and presets,
# refusal shapes, clean shutdown) without touching any live audio
# session. The static half pins the wiring the runtime cannot: the
# component contract, the QML client, and the absence of the external
# audio commands the backend replaced. Graph behaviour against a
# daemon was verified in isolated PipeWire/WirePlumber instances with
# virtual devices (see src/apps/audio-settings/ARCHITECTURE.md).

source "$VB_REPO_ROOT/tests/shell/lib/lib.sh"
source "$VB_REPO_ROOT/tests/shell/lib/harness.sh"
source "$VB_REPO_ROOT/tests/shell/lib/nativebuild.sh"

t_init "audio-settings-native" "Audio Settings backend: prepared artifact, protocol, client wiring, no shell commands"

require_tools python3 grep find readelf

APP_DIR="$VIBRANIUM_DIR/src/apps/audio-settings/qml/AudioSettings"
AUDIO_SVC="$SHELL_DIR/services/audio"
AUDIO_COMMON="$SHELL_DIR/common/audio"
NATIVE="$VIBRANIUM_DIR/src/apps/audio-settings"
FIXTURE="$TESTS_SHELL_DIR/fixtures/static/fixtures/audio-settings-native.py"

TMP="$(mktemp -d)"
trap_add 'rm -rf "$TMP"'

t_section "the component contract"
t_file "the component Makefile exists" "$NATIVE/Makefile"
t_file "the headless backend tool source exists" "$NATIVE/src/main.cpp"
t_file "the shipped app entry exists" "$NATIVE/app/main.cpp"
t_contains "the shipped app keeps the headless --vb-backend tool mode" "--vb-backend" "$(<"$NATIVE/app/main.cpp")"
t_contains "the GUI hosts the backend in-process" "AudioBackendBridge backend" "$(<"$NATIVE/app/main.cpp")"
t_file_not_contains "the GUI entry resolves no backend executable" "resolveBackendPath" "$NATIVE/app/main.cpp"
t_file_not_contains "the GUI entry has no generic vbBackendMain mode dispatch" "--daemonize" "$NATIVE/app/main.cpp"
t_file "the graph client exists" "$NATIVE/src/graph.cpp"
t_file "the equalizer core exists" "$NATIVE/src/equalizer.cpp"
t_contains "it declares the audio-settings component" "COMPONENT_ID := apps/audio-settings" "$(<"$NATIVE/Makefile")"
t_contains "it builds the app and coordinator separately" "COMPONENT_EXECUTABLES := vb-app-audio-settings vb-audio-coordinator" "$(<"$NATIVE/Makefile")"
t_contains "the component speaks protocol 1" "COMPONENT_PROTOCOL := 1" "$(<"$NATIVE/Makefile")"
t_contains "the probe validates a ready handshake" "COMPONENT_PROBE := 1" "$(<"$NATIVE/Makefile")"
t_contains "libpipewire is a package dependency" "libpipewire-0.3 libspa-0.2" "$(grep -E '^PKG_DEPS :=' "$NATIVE/Makefile")"
t_not_contains "libpulse is not linked" "-lpulse" "$(<"$NATIVE/Makefile")"
t_not_contains "libwireplumber is not linked directly" "-lwireplumber" "$(<"$NATIVE/Makefile")"
t_contains "the IPC archive is linked statically" "VB_NATIVE_IPC_LIBRARY" "$(<"$NATIVE/Makefile")"

t_section "the prepared service artifact"
# Under the runner the artifact plan owns compilation (fail-closed:
# VB_TEST_ARTIFACT_AUDIO_SETTINGS is set only for the declared
# artifact). Standalone, native_build prepares/copies through the
# same artifact manager - still no suite-local compilation.
if [[ -n ${VB_TEST_RUN_ID:-} ]]; then
  BUILD_ROOT="${VB_TEST_ARTIFACT_AUDIO_SETTINGS:-}"
  if [[ -z $BUILD_ROOT || ! -d $BUILD_ROOT/bin ]]; then
    t_block "vb-app-audio-settings: declared audio-settings artifact unset under runner"
  fi
  t_ok "the service artifact is prepared" "$BUILD_ROOT"
  t_eq "the artifact env resolves to the prepared executable" \
    "$BUILD_ROOT/bin/vb-app-audio-settings" "${VIBRANIUM_AUDIO_SETTINGS_BACKEND:-}"
else
  if native_build "$NATIVE" "$TMP/build" >"$TMP/build.log" 2>&1; then
    BUILD_ROOT="$TMP/build"
    t_ok "the service artifact is prepared" "native_build into $TMP/build"
  else
    t_no "the service artifact is prepared" "$(cat "$TMP/build.log")"
    t_summary
    exit 1
  fi
fi
BIN="$BUILD_ROOT/bin/vb-app-audio-settings"
t_file "the executable is produced" "$BIN"
t_file "the coordinator executable is produced" "$BUILD_ROOT/bin/vb-audio-coordinator"
t_file_not_contains "the GUI entry has no coordinator option" "--coordinator" "$NATIVE/app/main.cpp"
t_not_contains "the coordinator does not link Qt QML" "libQt6Qml" "$(readelf -d "$BUILD_ROOT/bin/vb-audio-coordinator")"
t_not_contains "the coordinator does not link Qt GUI" "libQt6Gui" "$(readelf -d "$BUILD_ROOT/bin/vb-audio-coordinator")"
t_empty "the component installs no library payload" "$(find "$BUILD_ROOT/lib" -type f 2>/dev/null)"
if readelf -d "$BIN" | grep -Eq 'NEEDED.*libpipewire'; then
  t_ok "the service links libpipewire dynamically" "$(readelf -d "$BIN" | grep NEEDED | paste -sd' ' -)"
else
  t_no "the service links libpipewire dynamically" "$(readelf -d "$BIN")"
fi

# The pairing/equalizer unit tests run as the prepared artifact's
# unit binary under `native/audio-settings-unit`; they are not
# recompiled or re-run here (that duplication was the redundant
# compilation this suite used to carry).

t_section "the protocol against isolated state"
if timeout 60s python3 "$FIXTURE" "$BIN" >"$TMP/protocol.log" 2>&1; then
  t_ok "handshake, eq persistence, presets, refusals, shutdown" "protocol fixture passed"
else
  t_no "handshake, eq persistence, presets, refusals, shutdown" "$(tail -30 "$TMP/protocol.log")"
fi

t_section "the QML client wiring"
BACKEND_QML="$APP_DIR/AudioSettingsBackend.qml"
t_file "the backend client exists" "$BACKEND_QML"
t_contains "the client talks to the in-process bridge" "vbAudioBackend" "$(<"$BACKEND_QML")"
t_not_contains "the client spawns no backend process" "VbProcess" "$(<"$BACKEND_QML")"
t_not_contains "the client resolves no backend executable" "VIBRANIUM_AUDIO_SETTINGS_BACKEND" "$(<"$BACKEND_QML")"
t_not_contains "the client starts no backend command" "backendPath" "$(<"$BACKEND_QML")"
t_contains "the bridge runs the service on a worker thread" "moveToThread" "$(<"$NATIVE/app/audiobackendbridge.cpp")"
t_contains "the backend type is registered" "AudioSettingsBackend 1.0 AudioSettingsBackend.qml" "$(<"$APP_DIR/qmldir")"
t_contains "the facade owns the backend" "property AudioSettingsBackend backend" "$(<"$APP_DIR/AudioSettings.qml")"
t_contains "the controller mirrors backend events" "function _onBackendEvent" "$(<"$APP_DIR/AudioSettingsController.qml")"
t_contains "the controller routes through the backend" '"routeStream"' "$(<"$APP_DIR/AudioSettingsController.qml")"
t_contains "profiles go through the backend" '"setProfile"' "$(<"$APP_DIR/AudioSettingsController.qml")"
t_contains "graph connects go through the backend" '"connectPorts"' "$(<"$APP_DIR/AudioSettingsController.qml")"
t_contains "the monitor goes through the backend" '"monitorStart"' "$(<"$APP_DIR/AudioSettingsController.qml")"
t_not_contains "the mixer facade no longer sends loopbackSet" "loopbackSet" "$(<"$APP_DIR/AudioSettings.qml")"
t_not_contains "the mixer facade no longer reads the loopback publication" "loopbackPubView" "$(cat "$APP_DIR"/*.qml)"
t_not_contains "the mixer command list omits loopbackSet" '"loopbackSet"' "$(<"$NATIVE/app/audiobackendbridge.cpp") $(<"$NATIVE/src/main.cpp")"
t_not_contains "the shell Audio.qml does not reconcile loopback itself" "_scheduleLoopback" "$(<"$AUDIO_SVC/Audio.qml")"
t_not_contains "the shell Audio.qml does not run busctl for loopback" '"busctl"' "$(<"$AUDIO_SVC/Audio.qml")"
t_contains "the coordinator service owns loopback reconciliation" "reconcileLoopback" "$(<"$NATIVE/src/service.h")"
t_contains "the coordinator adaptor forwards Reconcile" "_reconcile" "$(<"$NATIVE/src/coordinatoradaptor.cpp")"
t_contains "the bridge routes EQ commands to Audio1" "org.vibranium.Audio1" "$(<"$NATIVE/app/audiobackendbridge.cpp")"
t_contains "the bridge calls SetEq" '"SetEq"' "$(<"$NATIVE/app/audiobackendbridge.cpp")"
t_contains "the bridge calls SetEqEnabled" '"SetEqEnabled"' "$(<"$NATIVE/app/audiobackendbridge.cpp")"
t_contains "the bridge calls SetEqOutput" '"SetEqOutput"' "$(<"$NATIVE/app/audiobackendbridge.cpp")"
t_contains "the bridge calls RestartEq" '"RestartEq"' "$(<"$NATIVE/app/audiobackendbridge.cpp")"
t_contains "the bridge calls PresetList" '"PresetList"' "$(<"$NATIVE/app/audiobackendbridge.cpp")"
t_contains "the bridge calls PresetImport" '"PresetImport"' "$(<"$NATIVE/app/audiobackendbridge.cpp")"
t_contains "the bridge subscribes to StateChanged" "StateChanged" "$(<"$NATIVE/app/audiobackendbridge.cpp")"
t_contains "the bridge attaches to the coordinator" '"Attach"' "$(<"$NATIVE/app/audiobackendbridge.cpp")"
t_contains "the bridge detaches from the coordinator" '"Detach"' "$(<"$NATIVE/app/audiobackendbridge.cpp")"
t_contains "the worker Service is EQ client-only" "setEqClientOnly(true)" "$(<"$NATIVE/app/audiobackendbridge.cpp")"
t_contains "the coordinator takes the writer lock" "acquireWriterLock" "$(<"$NATIVE/src/coordinator.cpp")"
t_contains "the service uses the writer lock file" ".writer.lock" "$(<"$NATIVE/src/service.cpp")"
t_contains "the adaptor exports SetEq" "SetEq" "$(<"$NATIVE/src/coordinatoradaptor.h")"
t_contains "the adaptor exports Attach and Detach" "Attach" "$(<"$NATIVE/src/coordinatoradaptor.h")"
t_not_contains "the coordinator unit has no ExecCondition" "ExecCondition" "$(<"$VIBRANIUM_DIR/data/system/systemd/user/vibranium-audio.service")"

t_section "no external audio commands remain in the audio QML"
for f in "$APP_DIR"/*.qml "$APP_DIR"/*.js "$AUDIO_SVC"/*.qml "$AUDIO_SVC"/*.js "$AUDIO_COMMON"/*.qml "$AUDIO_COMMON"/*.js; do
  [ -f "$f" ] || continue
  case "$(basename "$f")" in
    AudioSettingsBackend.qml) continue ;;  # launches the native binary itself, by design
  esac
  if grep -Eq 'Exec\.runJob|Exec\.rmCmd' "$f"; then
    t_no "no subprocess jobs in $(basename "$f")" "$(grep -n 'Exec\.runJob\|Exec\.rmCmd' "$f" | head -3)"
  else
    t_ok "no subprocess jobs in $(basename "$f")" ""
  fi
done
t_eq "Audio.qml has no coordinator start-policy jobs" \
  "$(grep -c '"audio:coordinator"' "$AUDIO_SVC/Audio.qml")" "0"
t_not_contains "no audio unit start remains in Audio.qml" "vibranium-audio.service" "$(<"$AUDIO_SVC/Audio.qml")"
for cmd in pactl pw-link pw-cli pw-dump pw-metadata wpctl systemctl; do
  hits="$(grep -rln "\"$cmd\"" "$APP_DIR" "$AUDIO_SVC" "$AUDIO_COMMON" 2>/dev/null | grep -v AudioSettingsBackend || true)"
  if [ -n "$hits" ]; then
    t_no "no $cmd argv anywhere in the audio QML" "$hits"
  else
    t_ok "no $cmd argv anywhere in the audio QML" ""
  fi
done
t_not_contains "the old loopback planner is gone" "connectionSteps" "$(cat "$APP_DIR"/*.qml "$APP_DIR"/*.js "$AUDIO_SVC"/*.qml "$AUDIO_SVC"/*.js "$AUDIO_COMMON"/*.qml "$AUDIO_COMMON"/*.js 2>/dev/null | head -c 200000)"
if [ -e "$SHELL_DIR/common/audio/AudioLoopback.js" ]; then
  t_no "AudioLoopback.js was removed with its command generation" "file still exists"
else
  t_ok "AudioLoopback.js was removed with its command generation" ""
fi

t_section "QML syntax"
QMLLINT=""
for cand in /usr/lib/qt6/bin/qmllint qmllint; do
  if command -v "$cand" >/dev/null 2>&1; then QMLLINT="$cand"; break; fi
done
if [ -n "$QMLLINT" ]; then
  for f in AudioSettings.qml AudioSettingsController.qml AudioSettingsBackend.qml StreamRow.qml DeviceRow.qml; do
    if "$QMLLINT" -I "$SHELL_DIR" "$APP_DIR/$f" 2>&1 | grep -qi 'syntax'; then
      t_no "qmllint finds no syntax error in $f" "$("$QMLLINT" -I "$SHELL_DIR" "$APP_DIR/$f" 2>&1 | grep -i syntax | head -3)"
    else
      t_ok "qmllint finds no syntax error in $f" ""
    fi
  done
  if "$QMLLINT" -I "$SHELL_DIR" "$AUDIO_SVC/Audio.qml" 2>&1 | grep -qi 'syntax'; then
    t_no "qmllint finds no syntax error in Audio.qml" ""
  else
    t_ok "qmllint finds no syntax error in Audio.qml" ""
  fi
else
  t_block "qmllint not available for syntax checks"
fi

t_summary
