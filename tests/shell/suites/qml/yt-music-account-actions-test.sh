#!/bin/bash

source "$(dirname "${BASH_SOURCE[0]}")/../../lib/lib.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/harness.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/qmlprobe.sh"

t_init "yt-music-account-actions" "owned playlist remove/reorder/delete, history removal, and the search top-result hero against the fake backend"
require_qs
require_tools python3

WORK="$(mktemp -d "${TMPDIR:-/tmp}/vb-yt-acct.XXXXXX")"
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

if qp_run "$TESTS_SHELL_DIR/suites/qml/probes/yt-music-account-actions.qml" 45; then
  qp_assert "probe did not error" probe.error ""
  qp_assert "owned playlist rows loaded" owned.titles "Owned One|Owned Two|Owned Three"
  qp_assert "owned rows render" owned.rowCount 3
  qp_assert "reorder grips show on the owned playlist" owned.gripVisible true
  qp_assert "an item lacking removeFromPlaylist does not show it" owned.lackingRemoveShown false
  qp_assert "the owned row shows Remove from playlist" owned.hasRemoveEntry true
  qp_assert "remove entry label" owned.removeLabel "Remove from playlist"
  qp_assert "the trailing slot is a remove hover button here" owned.removeBtnPresent true
  qp_assert "the row is removed on success" owned.afterRemove "Owned One|Owned Two"
  qp_assert "remove sent videoId and setVideoId" owned.lastRemove "ownedTrack2:SETowned000000000000000003"
  qp_assert "a failed move reverts the local order" owned.afterFailedMove "Owned One|Owned Two"
  qp_assert "a failed move notices" owned.failedMoveNotice "Couldn't move track: Fake move failure."
  qp_assert "a confirmed move reorders locally" owned.afterMove "Owned Two|Owned One"
  qp_assert "move sent the entry setVideoId" owned.lastMoveSet "SETowned000000000000000001"
  qp_assert "move to the end omits beforeSetVideoId" owned.lastMoveBefore ""
  qp_assert "the server order matches the drop" owned.serverOrder "ownedTrack1,ownedTrack0"
  qp_assert "the delete button shows on the owned playlist" delete.visible true
  qp_assert "delete button label" delete.labelBefore "Delete playlist"
  qp_assert "first delete click arms the confirm" delete.armed "Confirm delete"
  qp_assert "arming stays on the page" delete.stillOnPage detail
  qp_assert "a confirmed delete leaves the page" delete.pageAfter home
  qp_assert "the deleted page cache is forgotten" delete.cacheForgotten true
  qp_assert "delete sent the playlist id" delete.lastPlaylistId "VLfake-owned"
  qp_assert "the sidebar listed the playlist before delete" delete.sidebarBeforeHasOwned true
  qp_assert "the sidebar list refreshes without the playlist" delete.sidebarHasOwned false
  qp_assert "history rows loaded" history.before "History One|History Two|History Three"
  qp_assert "an item lacking removeFromHistory does not show it" history.lackingRemoveShown false
  qp_assert "history remove entry shows with the action" history.hasRemoveEntry true
  qp_assert "the history row is removed" history.afterRemove "History One|History Three"
  qp_assert "history removal sent the feedback token" history.lastTokens "histToken0000000000000002"
  qp_assert "the server history matches" history.serverIds "histTrack01,histTrack03"
  qp_assert "the top-result hero is found" hero.found true
  qp_assert "hero title" hero.title "Fake Top Artist"
  qp_assert "hero type line" hero.typeLine "Artist • 65.2M monthly audience"
  qp_assert "hero title text renders" hero.titleTextFound true
  qp_assert "hero type text renders" hero.typeTextFound true
  qp_assert "hero primary action opens a collection" hero.actionLabel "Open"
  qp_assert "the hero is not repeated as a card" hero.cardRepeats 0
  qp_assert "the top songs stay below the hero" hero.topSongsBelow 2
  qp_assert "a top song hero primary action plays" hero.songActionLabel "Play"
  qp_assert "top song type line" hero.songTypeLine "Song • Fake Top Artist"
  qp_assert "the hero song plays first" hero.songPlayedFirst topSong0001
  qp_assert "the hero opens the exact artist" hero.openedArtist "UCfakeTopArtist000000001"
else
  t_no "account-actions probe completed" "$(qp_out | tail -40)"
fi

t_summary
