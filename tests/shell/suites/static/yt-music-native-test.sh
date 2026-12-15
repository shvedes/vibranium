#!/bin/bash
# Suite: yt-music-native - the YouTube Music C++ backend as an
# independent service: prepared artifact driven over its private
# socket in isolated state/runtime dirs (daemonize/single-instance/
# shell-death/reconnect/stale-socket/quit, fixture playback through
# explicit diagnostic sinks only, output-unavailable honesty, local
# provider HTTP fixtures with continuation, corrupt-DB degradation).
# The static half pins the lifecycle and audio-path invariants.

source "$(dirname "${BASH_SOURCE[0]}")/../../lib/lib.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/harness.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/nativebuild.sh"

t_init "yt-music-native" "YouTube Music backend: independent service lifecycle, fixture playback, provider fixtures"

require_tools python3 grep

NATIVE="$VIBRANIUM_DIR/native/apps/yt-music"
APP="$SHELL_DIR/features/apps/ytMusic"
FIXTURE="$TESTS_SHELL_DIR/suites/static/fixtures/yt-music-native.py"

TMP="$(mktemp -d)"
trap_add 'rm -rf "$TMP"'

t_section "the independent-service invariants (static)"
t_contains "the backend can daemonize into its own session" "--daemonize" "$(<"$NATIVE/src/main.cpp")"
t_contains "daemon ignores SIGHUP (shell death cannot kill playback)" "SIGHUP, SIG_IGN" "$(<"$NATIVE/src/main.cpp")"
t_contains "the service owns a private socket path" "yt-music.sock" "$(<"$NATIVE/src/service.cpp")"
t_not_contains "pipewire mode never silently falls back to a null sink" "null(fallback)" "$(<"$NATIVE/src/pipewireout.cpp")"
t_contains "the browse cache has a byte budget, not only a row cap" "kMaxCacheBytes" "$(<"$NATIVE/src/store.cpp")"
t_contains "MPRIS uses the stable single-instance bus name" "org.mpris.MediaPlayer2.VibraniumYtMusic\"" "$(<"$NATIVE/src/mpris.cpp")"
t_not_contains "no pid-suffixed MPRIS name for the singleton service" "VibraniumYtMusic.instance" "$(<"$NATIVE/src/mpris.cpp")"
t_not_contains "MPRIS property changes are never emitted on a misspelled interface" "org.desktop.DBus" "$(<"$NATIVE/src/mpris.cpp")"
t_contains "MPRIS transport capabilities follow the provider playback capability" 'value(QStringLiteral("playback"), true)' "$(<"$NATIVE/src/mpris.cpp")"
PLAYBACK_SRC="$(cat "$NATIVE/src/provider.cpp" "$NATIVE/src/innertube_player.cpp" "$NATIVE/src/innertube_client.h")"
for forbidden in poToken serviceIntegrityDimensions botguard BotGuard signatureTimestamp "Cookie" SAPISID; do
  t_not_contains "the playback path never uses $forbidden (access-control boundary)" "$forbidden" \
    "$(grep -v '^\s*//' <<<"$PLAYBACK_SRC")"
done
# WP-5: the content-confirmation flags are legitimate only in the pure
# player body builder's confirmed branch (explicit user confirmation
# for one track, never by default -- the default body is asserted by
# the unit tests and the provider-contract driver). They must never
# appear in provider orchestration or the client profile.
CONFIRM_SRC="$(cat "$NATIVE/src/provider.cpp" "$NATIVE/src/innertube_client.h")"
for flag in contentCheckOk racyCheckOk; do
  t_contains "the WP-5 flag $flag exists in innertube_player.cpp (confirmed branch only)" "$flag" \
    "$(<"$NATIVE/src/innertube_player.cpp")"
  t_not_contains "the WP-5 flag $flag never appears in provider.cpp or innertube_client.h" "$flag" \
    "$CONFIRM_SRC"
done
t_contains "exactly one client profile is defined for playback" "inline ClientProfile playbackProfile()" "$(<"$NATIVE/src/innertube_client.h")"
t_contains "the frontend launches the daemon, not a shell-owned child" "--daemonize" "$(<"$APP/YtMusicBackend.qml")"
t_contains "the frontend speaks socket JSON lines" "SplitParser" "$(<"$APP/YtMusicBackend.qml")"
t_not_contains "facade destruction never quits the service" "backendObj.shutdownBackend" "$(grep -A8 "Component.onDestruction" "$APP/YtMusicApp.qml")"

t_section "the prepared artifact against isolated state"
BIN=""
if [[ -x "${VIBRANIUM_YT_MUSIC_BACKEND:-}" ]]; then
  BIN="$VIBRANIUM_YT_MUSIC_BACKEND"
  t_ok "the runner supplied the prepared binary" "$BIN"
elif native_build "$NATIVE" "$TMP/build" >"$TMP/build.log" 2>&1; then
  BIN="$TMP/build/bin/vb-yt-music"
  t_ok "the service artifact is prepared" "native_build into $TMP/build"
else
  t_no "the service artifact is prepared" "$(tail -20 "$TMP/build.log")"
fi

if [[ -n "$BIN" && -x "$BIN" ]]; then
  export VB_YT_MUSIC_BACKEND="$BIN"
  export YT_MUSIC_TEST_ROOT="$TMP/root"
  mkdir -p "$YT_MUSIC_TEST_ROOT"
  timeout 240s python3 "$FIXTURE" >"$TMP/driver.log" 2>&1
  driver_rc=$?
  while IFS=$'\t' read -r status section label detail; do
    case "$status" in
      PASS) t_ok "[$section] $label" "$detail" ;;
      FAIL) t_no "[$section] $label" "$detail" ;;
      SKIP) t_skip "[$section] $label" "$detail" ;;
    esac
  done <"$TMP/driver.log"
  if [[ $driver_rc -ne 0 ]] && ! grep -q $'^FAIL\t' "$TMP/driver.log"; then
    t_no "the driver completed" "$(tail -20 "$TMP/driver.log")"
  fi
else
  t_skip "the protocol driver" "no prepared binary"
fi

t_summary
