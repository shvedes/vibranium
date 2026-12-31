#!/bin/bash
_HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [[ -z ${VB_REPO_ROOT:-} ]]; then
  VB_REPO_ROOT="$(cd "$_HERE"/../../../../.. && pwd)"
  export VB_REPO_ROOT
fi
# Suite: yt-music-native - the YouTube Music in-process backend and
# its test-only stdio protocol harness in isolated state/runtime dirs
# (embedded lifecycle/startup/quit, fixture playback through explicit
# diagnostic sinks only, output-unavailable honesty, local provider
# HTTP fixtures with continuation, corrupt-DB degradation).
# The static half pins the no-spawn and audio-path invariants.

source "$VB_REPO_ROOT/tests/shell/lib/lib.sh"
source "$VB_REPO_ROOT/tests/shell/lib/harness.sh"
source "$VB_REPO_ROOT/tests/shell/lib/nativebuild.sh"

t_init "yt-music-native" "YouTube Music backend: independent service lifecycle, fixture playback, provider fixtures"

require_tools python3 grep

NATIVE="$VIBRANIUM_DIR/src/apps/yt-music"
APP="$VIBRANIUM_DIR/src/apps/yt-music/qml/YtMusic"
FIXTURE="$TESTS_SHELL_DIR/fixtures/static/fixtures/yt-music-native.py"

TMP="$(mktemp -d)"
trap_add 'rm -rf "$TMP"'

t_section "the single-process invariants (static)"
t_not_contains "the shipped app has no backend daemon entry point" "vbBackendMain" "$(<"$NATIVE/app/main.cpp")"
t_not_contains "the app resolves no external backend executable" "resolveBackendPath" "$(<"$NATIVE/app/main.cpp")"
t_not_contains "the backend has no socket server" "QLocalServer" "$(cat $(find "$NATIVE/src" -maxdepth 1 -name 'service*.cpp' | sort))"
t_not_contains "the backend has no daemon or socket-only flags" "--daemonize" "$(cat $(find "$NATIVE/src" -maxdepth 1 -name 'service*.cpp' | sort))"
t_not_contains "the QML facade never starts a process" "VbProcess" "$(<"$APP/YtMusicBackend.qml")"
t_not_contains "the QML facade uses no socket parser" "SplitParser" "$(<"$APP/YtMusicBackend.qml")"
t_contains "the QML facade talks to the in-process bridge" "vbYtMusicBackend" "$(<"$APP/YtMusicBackend.qml")"
t_contains "the owner embeds the service in owner mode" "setOwnerMode(true)" "$(<"$NATIVE/app/ytmusicowner.cpp")"
t_file "the stdio protocol harness source exists" "$NATIVE/tests/backend_harness.cpp"
t_not_contains "the shipped app main makes no daemonize request" "--daemon-context" "$(<"$NATIVE/app/main.cpp")"
t_not_contains "the shipped app main uses no systemd-run launcher" "systemd-run" "$(<"$NATIVE/app/main.cpp")"
t_not_contains "pipewire mode never silently falls back to a null sink" "null(fallback)" "$(<"$NATIVE/src/pipewireout.cpp")"
t_contains "the browse cache has a byte budget, not only a row cap" "kMaxCacheBytes" "$(<"$NATIVE/src/store.cpp")"
t_contains "MPRIS uses the stable single-instance bus name" "org.mpris.MediaPlayer2.VibraniumYtMusic\"" "$(<"$NATIVE/src/mpris.cpp")"
t_not_contains "no pid-suffixed MPRIS name for the singleton service" "VibraniumYtMusic.instance" "$(<"$NATIVE/src/mpris.cpp")"
t_not_contains "MPRIS property changes are never emitted on a misspelled interface" "org.desktop.DBus" "$(<"$NATIVE/src/mpris.cpp")"
t_contains "MPRIS transport capabilities follow the provider playback capability" 'value(QStringLiteral("playback"), true)' "$(<"$NATIVE/src/mpris.cpp")"
PLAYBACK_SRC="$(cat "$NATIVE/src/provider.cpp" "$NATIVE/src/innertube_player.cpp" "$NATIVE/src/innertube_client.h")"
# signatureTimestamp is used only by the pure signed-retry body
# builder (the setting-gated age-restricted playback path).
for forbidden in poToken serviceIntegrityDimensions botguard BotGuard "Cookie" SAPISID; do
  t_not_contains "the playback path never uses $forbidden (access-control boundary)" "$forbidden" \
    "$(grep -v '^\s*//' <<<"$PLAYBACK_SRC")"
done
# the content-confirmation flags are legitimate only in the pure
# player body builder's confirmed branch (explicit user confirmation
# for one track, never by default -- the default body is asserted by
# the unit tests and the provider-contract driver). They must never
# appear in provider orchestration or the client profile.
CONFIRM_SRC="$(cat "$NATIVE/src/provider.cpp" "$NATIVE/src/innertube_client.h")"
for flag in contentCheckOk racyCheckOk; do
  t_contains "the flag $flag exists in innertube_player.cpp (confirmed branch only)" "$flag" \
    "$(<"$NATIVE/src/innertube_player.cpp")"
  t_not_contains "the flag $flag never appears in provider.cpp or innertube_client.h" "$flag" \
    "$CONFIRM_SRC"
done
t_contains "exactly one client profile is defined for playback" "inline ClientProfile playbackProfile()" "$(<"$NATIVE/src/innertube_client.h")"
t_contains "the signed playback profile is defined" "inline ClientProfile signedPlaybackProfile()" "$(<"$NATIVE/src/innertube_client.h")"
t_not_contains "facade destruction never quits the backend" "backendObj.shutdownBackend" "$(grep -A8 "Component.onDestruction" "$APP/YtMusicApp.qml")"

t_section "the prepared artifact against isolated state"
BIN=""
if [[ -x "${VB_YT_MUSIC_BACKEND:-}" ]]; then
  BIN="$VB_YT_MUSIC_BACKEND"
  t_ok "the runner supplied the prepared backend harness" "$BIN"
elif [[ -n ${VB_YT_MUSIC_BACKEND:-} ]]; then
  t_no "the prepared backend harness is executable" "VB_YT_MUSIC_BACKEND=$VB_YT_MUSIC_BACKEND"
else
  make -s -C "$NATIVE" BUILD_DIR="$TMP/build" backend-harness >"$TMP/build.log" 2>&1
  if [[ -x "$TMP/build/tests/yt-music-backend-harness" ]]; then
    BIN="$TMP/build/tests/yt-music-backend-harness"
    t_ok "the backend harness artifact is prepared" "make backend-harness into $TMP/build"
  else
    t_no "the backend harness artifact is prepared" "$(tail -20 "$TMP/build.log")"
  fi
fi

if [[ -n "$BIN" && -x "$BIN" ]]; then
  parity_out="$("$BIN" --browse-parity 2>&1)"
  parity_rc=$?
  if [[ $parity_rc -eq 0 && "$parity_out" == *"BROWSE_PARITY cases=7 mismatches=0"* ]]; then
    t_ok "browse parity replays fixture replies through both adapters" "$parity_out"
  else
    t_no "browse parity replays fixture replies through both adapters" "$parity_out"
  fi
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
