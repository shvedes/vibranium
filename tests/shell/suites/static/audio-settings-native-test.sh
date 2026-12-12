#!/bin/bash
# Suite: audio-settings-native - the Audio Settings C++ backend.
#
# The backend is compiled into a temporary BUILD_DIR and driven over
# stdin/stdout with isolated state/runtime dirs and no PipeWire daemon, so
# this suite exercises the real protocol (handshake, equalizer persistence
# and presets, refusal shapes, clean shutdown) without touching any live
# audio session. The static half pins the wiring the runtime cannot: the
# component contract, the QML client, and the absence of the external audio
# commands the backend replaced. Graph behaviour against a daemon was
# verified in isolated PipeWire/WirePlumber instances with virtual
# devices (see native/apps/audio-settings/ARCHITECTURE.md).

source "$(dirname "${BASH_SOURCE[0]}")/../../lib/lib.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/harness.sh"

t_init "audio-settings-native" "Audio Settings backend: build, protocol, client wiring, no shell commands"

require_tools make pkg-config python3 grep find

APP_DIR="$SHELL_DIR/features/apps/audioSettings"
AUDIO_SVC="$SHELL_DIR/services/audio"
AUDIO_COMMON="$SHELL_DIR/common/audio"
NATIVE="$VIBRANIUM_DIR/native/apps/audio-settings"
FIXTURE="$TESTS_SHELL_DIR/suites/static/fixtures/audio-settings-native.py"

TMP="$(mktemp -d)"
trap_add 'rm -rf "$TMP"'

t_section "the component contract"
t_file "the component Makefile exists" "$NATIVE/Makefile"
t_file "the service has a main" "$NATIVE/src/main.cpp"
t_file "the graph client exists" "$NATIVE/src/graph.cpp"
t_file "the equalizer core exists" "$NATIVE/src/equalizer.cpp"
t_contains "it declares the audio-settings component" "COMPONENT_ID := apps/audio-settings" "$(<"$NATIVE/Makefile")"
t_contains "it builds one executable" "COMPONENT_EXECUTABLES := vb-audio-settings" "$(<"$NATIVE/Makefile")"
t_contains "the component speaks protocol 1" "COMPONENT_PROTOCOL := 1" "$(<"$NATIVE/Makefile")"
t_contains "the probe validates a ready handshake" "COMPONENT_PROBE := 1" "$(<"$NATIVE/Makefile")"
t_contains "libpipewire is a package dependency" "PKG_DEPS := Qt6Core Qt6DBus libpipewire-0.3 libspa-0.2" "$(grep -E '^PKG_DEPS :=' "$NATIVE/Makefile")"
t_not_contains "libpulse is not linked" "-lpulse" "$(<"$NATIVE/Makefile")"
t_not_contains "libwireplumber is not linked directly" "-lwireplumber" "$(<"$NATIVE/Makefile")"
t_contains "the IPC archive is linked statically" "VB_NATIVE_IPC_LIBRARY" "$(<"$NATIVE/Makefile")"

t_section "the service builds cleanly"
if make -C "$NATIVE" -s BUILD_DIR="$TMP/build" >"$TMP/build.log" 2>&1; then
  t_ok "the service compiles" "make BUILD_DIR=$TMP/build"
else
  t_no "the service compiles" "$(cat "$TMP/build.log")"
  t_summary
  exit 1
fi
BIN="$TMP/build/bin/vb-audio-settings"
t_file "the executable is produced" "$BIN"
t_eq "the build produces one executable" "$BIN" "$(find "$TMP/build/bin" -type f)"
t_empty "the component installs no library payload" "$(find "$TMP/build/lib" -type f 2>/dev/null)"
if readelf -d "$BIN" | grep -Eq 'NEEDED.*libpipewire'; then
  t_ok "the service links libpipewire dynamically" "$(readelf -d "$BIN" | grep NEEDED | paste -sd' ' -)"
else
  t_no "the service links libpipewire dynamically" "$(readelf -d "$BIN")"
fi

t_section "native unit tests (pairing + equalizer)"
if make -C "$NATIVE" -s BUILD_DIR="$TMP/build" test >"$TMP/unit.log" 2>&1; then
  t_ok "pairing and equalizer unit tests pass" "$(tail -1 "$TMP/unit.log")"
else
  t_no "pairing and equalizer unit tests pass" "$(tail -20 "$TMP/unit.log")"
fi

t_section "the protocol against isolated state"
if timeout 60s python3 "$FIXTURE" "$BIN" >"$TMP/protocol.log" 2>&1; then
  t_ok "handshake, eq persistence, presets, refusals, shutdown" "protocol fixture passed"
else
  t_no "handshake, eq persistence, presets, refusals, shutdown" "$(tail -30 "$TMP/protocol.log")"
fi

t_section "the QML client wiring"
BACKEND_QML="$APP_DIR/AudioSettingsBackend.qml"
t_file "the backend client exists" "$BACKEND_QML"
t_contains "the client resolves the installed binary" "current/bin/vb-audio-settings" "$(<"$BACKEND_QML")"
t_contains "the client honours the dev override" "VIBRANIUM_AUDIO_SETTINGS_BACKEND" "$(<"$BACKEND_QML")"
t_contains "the client requires protocol 1" "requiredProtocol: 1" "$(<"$BACKEND_QML")"
t_contains "the backend type is registered" "AudioSettingsBackend 1.0 AudioSettingsBackend.qml" "$(<"$APP_DIR/qmldir")"
t_contains "the facade owns the backend" "property AudioSettingsBackend backend" "$(<"$APP_DIR/AudioSettings.qml")"
t_contains "the controller mirrors backend events" "function _onBackendEvent" "$(<"$APP_DIR/AudioSettingsController.qml")"
t_contains "the controller routes through the backend" '"routeStream"' "$(<"$APP_DIR/AudioSettingsController.qml")"
t_contains "profiles go through the backend" '"setProfile"' "$(<"$APP_DIR/AudioSettingsController.qml")"
t_contains "graph connects go through the backend" '"connectPorts"' "$(<"$APP_DIR/AudioSettingsController.qml")"
t_contains "the monitor goes through the backend" '"monitorStart"' "$(<"$APP_DIR/AudioSettingsController.qml")"
t_contains "the shared loopback delegates to the backend" "loopbackSet" "$(<"$AUDIO_SVC/Audio.qml")"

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
