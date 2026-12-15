#!/bin/bash

source "$(dirname "${BASH_SOURCE[0]}")/../../lib/lib.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/harness.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/qmlprobe.sh"

t_init "yt-music-auth-gates" "login-gated controls stay visible but inert signed out, with the sign-in reason as their tip; the lyrics button glyph takes the accent while its panel is open"
require_qs
require_tools python3

WORK="$(mktemp -d "${TMPDIR:-/tmp}/vb-yt-auth.XXXXXX")"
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

if qp_run "$TESTS_SHELL_DIR/suites/qml/probes/yt-music-auth-gates.qml" 30; then
  qp_assert "probe did not error" probe.error ""
  qp_assert "the Liked tab is in the rail signed out" auth.tabs "home,search,library,explore,downloads,local,liked"
  qp_assert "the Liked tab is present" auth.likedTabPresent true
  qp_assert "the Liked tab is disabled signed out" auth.likedDisabled true
  qp_assert "the Liked tab tip states the sign-in reason" auth.likedTip "Sign in in Settings to use this"
  qp_assert "signed-out reason wording" auth.reasonSignedOut "Sign in in Settings to use this"
  qp_assert "playback-bar Like stays visible signed out" auth.likeVisible true
  qp_assert "playback-bar Dislike stays visible signed out" auth.dislikeVisible true
  qp_assert "Dislike tip states the sign-in reason" auth.dislikeTipSignedOut "Sign in in Settings to use this"
  qp_assert "playback-bar Like is inert signed out" auth.likeLive false
  qp_assert "playback-bar Like tip states the reason" auth.likeDisabledTip "Sign in in Settings to use this"
  qp_assert "setPage(liked) is refused signed out" auth.pageAfterSetPageLiked home
  qp_assert "rail activation of Liked is refused signed out" auth.pageAfterNavLiked home
  qp_assert "the tab walk skips the disabled Liked tab" auth.walkPastLocal local
  qp_assert "detail save heart stays visible signed out" auth.saveVisible true
  qp_assert "detail save heart is inert signed out" auth.saveLive false
  qp_assert "detail save heart tip states the reason" auth.saveDisabledTip "Sign in in Settings to use this"
  qp_assert "track-row heart exists on the detail list" auth.trackHeartFound true
  qp_assert "track-row heart tip states the reason" auth.trackHeartDisabledTip "Sign in in Settings to use this"
  qp_assert "Subscribe stays visible signed out" auth.subscribeVisible true
  qp_assert "Subscribe is inert signed out" auth.subscribeLive false
  qp_assert "Subscribe tip states the reason" auth.subscribeDisabledTip "Sign in in Settings to use this"
  qp_assert "expired-session reason wording" auth.reasonInvalid "Session expired — sign in again in Settings"
  qp_assert "Liked tip follows the expired session" auth.likedTipInvalid "Session expired — sign in again in Settings"
  qp_assert "verifying reason wording" auth.reasonVerifying "Checking sign-in…"
  qp_assert "the Liked tab enables once signed in" auth.likedEnabledSignedIn true
  qp_assert "the Liked tab tip clears signed in" auth.likedTipSignedIn ""
  qp_assert "no sign-in reason remains signed in" auth.reasonSignedIn ""
  qp_assert "the Liked page opens signed in" auth.pageLikedSignedIn liked
  qp_assert "playback-bar Like goes live signed in" auth.likeLiveSignedIn true
  qp_assert "playback-bar Like tip clears signed in" auth.likeTipSignedIn ""
  qp_assert "like flips instantly" like.optimisticLiked true
  qp_assert "no spinner glyph while the write is in flight" like.glyphWhileBusy heart-filled
  qp_assert "the like icon is not spinning" like.spinningWhileBusy false
  qp_assert "a refused like reverts" like.revertedAfterRefusal true
  qp_assert "a refused like surfaces an error" like.errorAfterRefusal true
  qp_assert "track-row hearts render on the Liked page signed in" auth.trackHeartSignedInFound true
  qp_assert "lyrics button starts in the idle ink" auth.lyricsColorIdle foreground_0
  qp_assert "lyrics tooltip shows its shortcut" auth.lyricsTip "Lyrics (Ctrl+L)"
  qp_assert "the lyrics panel opens from the toggle" auth.lyricsVisibleOpen true
  qp_assert "lyrics button glyph takes the accent while open" auth.lyricsColorOpen accent
  qp_assert "lyrics button glyph returns to idle ink on close" auth.lyricsColorClosed foreground_0
  qp_assert "queue button starts in the idle ink" auth.queueColorIdle foreground_0
  qp_assert "queue button uses the list-music glyph" auth.queueIcon list-music
  qp_assert "queue button glyph takes the accent while its panel is on" auth.queueColorOpen accent
  qp_assert "queue button glyph returns to idle ink on close" auth.queueColorClosed foreground_0
  qp_assert "the Create Playlist tile is in the Playlists flow" lib.tileFound true
  qp_assert "the tile is available signed in" lib.tileAvailable true
  qp_assert "the Library page title is gone" lib.titleAbsent true
  qp_assert "the tile opens the create popup" lib.popupOpened true
  qp_assert "submitting closes the popup" lib.popupClosed true
  qp_assert "the Playlists segment refreshes in place after create" lib.playlistsRefreshed true
  qp_assert "a second create also surfaces without re-entering" lib.secondCreateRefreshed true
  qp_assert "the create write settles" lib.busyCleared true
  qp_assert "collection headers scale cover and text by 1.3" detail.coverScaleAlbum 1.3
  qp_assert "the collection title grows with the cover" detail.titleSizeAlbum 52
  qp_assert "no separator line crosses the hero at rest" detail.borderHeroHidden true
  qp_assert "artist buttons run Play, Subscribe, Download" detail.artistOrder true
  qp_assert "artist buttons are larger (36px)" detail.artistPlayHeight 36
  qp_assert "artist buttons carry the 1.3 scale" detail.artistButtonScale 1.3
  qp_assert "the lock row tip names the unlocked state" lock.tipUnlocked "Sidebar unlocked; click to lock"
  qp_assert "the lock row tip names the locked state" lock.tipLocked "Sidebar locked; click to unlock"
  qp_assert "the Edit button shows on an owned playlist" edit.visible true
  qp_assert "the Edit button is live for the owner" edit.live true
  qp_assert "owned playlist buttons run Play, Edit, Download" edit.playlistOrder true
  qp_assert "Edit opens the popup" edit.popupOpened true
  qp_assert "the popup prefills the current name" edit.prefilledName "Fake Owned"
  qp_assert "the popup prefills the current description" edit.prefilledDesc "Fake owned description"
  qp_assert "the artwork tile rides beside the fields" edit.artworkTileFound true
  qp_assert "Save is disabled before any change" edit.canSubmitClean false
  qp_assert "all visibility options render and Private is selected" edit.privacyChoices true
  qp_assert "visibility alone can be saved" edit.canSubmitPrivacyOnly true
  qp_assert "Save enables once a field changes" edit.canSubmitDirty true
  qp_assert "submitting the edit closes the popup" edit.popupClosed true
  qp_assert "the backend received the new title" edit.lastTitle "Renamed Probe"
  qp_assert "the backend received the new description" edit.lastDesc "New desc"
  qp_assert "the backend received the artwork path" edit.lastThumb "/tmp/fake-cover.jpg"
  qp_assert "the backend received Unlisted visibility" edit.lastPrivacy unlisted
  qp_assert "the open detail displays the refreshed cover" edit.coverUpdated true
  qp_assert "reopening the editor shows the confirmed visibility and cover" edit.reopenedFacts true
  qp_assert "the empty playlist loaded with no tracks" empty.loaded true
  qp_assert "Download is inert on an empty playlist" empty.dlLive false
  qp_assert "Play is inert on an empty playlist too" empty.playLive false
  qp_assert "Download stays enabled-but-inert (soft gate)" empty.dlEnabled true
  qp_assert "Download actionable follows Play availability" empty.dlActionable false
  qp_assert "the error banner is found in error state" banner.found true
  qp_assert "the error banner background is opaque" banner.opaque 1
  qp_assert "the error banner stacks above page surfaces" banner.zValue 2
  qp_assert "suggestions batch loads on the owned playlist" sug.rowsBefore 2
  qp_assert "adding a suggestion drops its row" sug.afterAdd 1
  qp_assert "the added suggestion appears in the playlist" sug.appendedToDetail true
  qp_assert "the suggestions refresh button exists" sug.refreshFound true
  qp_assert "refresh replaces the batch" sug.refreshedTitle "sug 3"
  qp_assert "addSuggestion targets the bare playlist id" sug.lastEditPlaylistId "ownedFixture01"
  qp_assert "addSuggestion sends the track id" sug.lastEditAdd "sug-0"
  qp_assert "the Artists segment browses subscriptions" lib.subscriptionsBrowsed true
  qp_assert "rail Home tap clears the mood params" home.paramsAfterRailHome ""
  qp_assert "rail Home tap keeps sections while fading" home.sectionsKeptAfterRailHome true
  qp_assert "home reloads after the rail tap" home.reloaded true
  qp_assert "lyrics are open before the rail tap" home.lyricsOpenBeforeRailHome true
  qp_assert "rail Home closes the lyrics" home.lyricsClosedByRailHome true
  qp_assert "closing lyrics keeps the mood" home.paramsAfterLyricsClose chipx
  qp_assert "closing lyrics keeps the loaded sections" home.sectionsKeptAfterLyricsClose true
  qp_assert "home reloads after the teleport tap" home.reloadedAfterTeleport true
  qp_assert "page down pages the open page" keys.pageDownHandled true
  qp_assert "end jumps to the page bottom" keys.endHandled true
  qp_assert "home jumps to the page top" keys.homeHandled true
  qp_assert "the queue hide strip stays hidden at rest" queue.hideStripHiddenAtRest true
  qp_assert "the hide strip hover wash fades right" queue.hideWashFadesRight true
  qp_assert "the page is inert while a context menu is open" menu.pageInertWhileOpen true
  qp_assert "menu openness is published for hover gating" menu.openPublished true
  qp_assert "an unliked song leaves the liked list at once" liked.unlikedLeavesList true
  qp_assert "the unlike survives its broadcast until reload" liked.overrideKeptOnBroadcast true
  qp_assert "the lyrics pad is disabled for podcast playback" lyrics.disabledForPodcast true
  qp_assert "an empty queue auto-hides the expanded panel" queue.autoHiddenEmpty true
  qp_assert "the queue button is disabled while empty and hidden" queue.buttonDisabledWhenEmpty true
  qp_assert "tracks arriving revive the auto-hidden panel" queue.autoShownBack true
  qp_assert "a late-arriving pref still honors the empty queue" queue.autoHiddenOnLatePref true
  qp_assert "an in-place swap arms the refresh fade" fade.refreshArmed true
else
  t_no "auth-gates probe completed" "$(qp_out | tail -30)"
fi

t_summary
