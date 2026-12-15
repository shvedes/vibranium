#!/bin/bash

source "$(dirname "${BASH_SOURCE[0]}")/../../lib/lib.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/harness.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/qmlprobe.sh"

t_init "yt-music-settings" "YT Music settings arrive as the shared SettingsCard; every backend key round-trips, invalid values revert inline, developer controls stay in the diagnostics sub-view"
require_qs
require_tools python3

WORK="$(mktemp -d "${TMPDIR:-/tmp}/vb-yt-settings.XXXXXX")"
export XDG_RUNTIME_DIR="$WORK/run"
export VIBRANIUM_YT_MUSIC_BACKEND=/bin/true
mkdir -p "$XDG_RUNTIME_DIR/vibranium"
SOCKET="$XDG_RUNTIME_DIR/vibranium/yt-music.sock"

python3 "$TESTS_SHELL_DIR/suites/qml/probes/yt-music-fake-backend.py" "$SOCKET" &
FAKE_PID=$!
cleanup() {
  kill "$FAKE_PID" 2>/dev/null || true
  wait "$FAKE_PID" 2>/dev/null || true
  qp_teardown
  rm -rf "$WORK"
}
trap_add cleanup

for _ in $(seq 1 50); do
  [[ -S $SOCKET ]] && break
  sleep 0.1
done

if qp_run "$TESTS_SHELL_DIR/suites/qml/probes/yt-music-settings.qml" 60; then
  qp_assert "probe did not error" probe.error ""
  qp_assert "sections run in spec order" settings.sections "ACCOUNT,PLAYBACK,DOWNLOADS,LYRICS,INTEGRATIONS,STORAGE"
  qp_assert "footer names the backend state" settings.footerBackend "Backend ready"
  qp_assert "the card reveal runs to completion" settings.revealCompleted true
  qp_assert "the card widens beyond the file manager cap" settings.cardWidth 720
  qp_assert "the page underneath stays current while open" settings.underlyingPageWhileOpen home
  qp_assert "the underlying page item is kept, not swapped" settings.underlyingItemKept true
  qp_assert "the card takes focus for Escape" settings.cardActiveFocus true
  qp_assert "no developer controls on the main view" settings.devAbsentMain true
  qp_assert "streaming quality starts at the backend default" settings.qualityInitial true
  qp_assert "songs only starts off" settings.songsInitial true
  qp_assert "track cache starts at its confirmed size" settings.trackCacheInitial 1024
  qp_assert "track cache usage comes from diagnostics" settings.trackCacheUsage true
  qp_assert "download folder starts at its confirmed path" settings.downloadDirInitial /fake/downloads
  qp_assert "download quality starts best" settings.downloadQualityInitial true
  qp_assert "parallel downloads start at two" settings.concurrencyInitial true
  qp_assert "download lyrics start on" settings.downloadLyricsInitial true
  qp_assert "sidecar files start off" settings.sidecarInitial true
  qp_assert "automatic lyrics start on" settings.lyricsAutoInitial true
  qp_assert "discord presence starts off" settings.discordInitial true
  qp_assert "tray icon starts on" settings.trayInitial true
  qp_assert "keep playing on shell restart starts on" settings.keepPlayingInitial true
  qp_assert "keepPlayingOnShellRestart write is in flight synchronously" settings.keepPlayingBusy true
  qp_assert "clear cache shows the artwork disk usage" settings.clearCacheSize "(1.3 MiB)"
  qp_assert "account starts signed out" settings.accountInitial "Signed out"
  qp_assert "sign out stays visible signed out" settings.signOutVisibleSignedOut true
  qp_assert "sign out is inert signed out" settings.signOutLiveSignedOut false
  qp_assert "sign out tip carries the sign-in reason" settings.signOutTipSignedOut "Sign in in Settings to use this"
  qp_assert "qualityPolicy write is in flight synchronously" settings.qualityPolicyBusy true
  qp_assert "songsOnly write is in flight synchronously" settings.songsOnlyBusy true
  qp_assert "trackCacheMiB write is in flight synchronously" settings.trackCacheBusy true
  qp_assert "downloadDir write is in flight synchronously" settings.downloadDirBusy true
  qp_assert "downloadQuality write is in flight synchronously" settings.downloadQualityBusy true
  qp_assert "downloadConcurrency write is in flight synchronously" settings.concurrencyBusy true
  qp_assert "lyricsSidecar write is in flight synchronously" settings.sidecarBusy true
  qp_assert "sidecar toggle writes nothing while download lyrics are off" settings.sidecarToggleWhileOffNoWrite true
  qp_assert "the download folder picker opens in folder mode" settings.pickerMode true
  qp_assert "local settings stay stale until re-read" settings.staleBeforeReread true
  qp_assert "account signs in" settings.accountSignedIn "Signed in"
  qp_assert "persistence reports the keyring" settings.persistenceKeyring "Saved in your keyring"
  qp_assert "diagnostics sub-view title" settings.diagTitle true
  qp_assert "diagnostics summary comes from the backend" settings.diagSummary true
  qp_assert "fixture fields do not overlap" diag.fixtureFieldSpacing true
  qp_assert "quit backend row shows while ready" settings.quitRowVisible true
  qp_assert "start backend row hides while ready" settings.startRowHidden true
  qp_assert "providerMode write is in flight synchronously" settings.providerModeBusy true
  qp_assert "the rail does not expand on hover behind the popup" settings.railCollapsedWhilePopupOpen true
  qp_assert "the scrim click lands on the scrim" settings.scrimFound true
else
  t_no "settings probe completed" "$(qp_out | tail -30)"
fi

t_summary
