#!/bin/bash

source "$(dirname "${BASH_SOURCE[0]}")/../../lib/lib.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/harness.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/qmlprobe.sh"

t_init "yt-music-inplace-episodes" "account writes update in place (no reload, scroll and delegates kept) and episode rows get consistent three-line layout"
require_qs
require_tools python3

WORK="$(mktemp -d "${TMPDIR:-/tmp}/vb-yt-inplace.XXXXXX")"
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

if qp_run "$TESTS_SHELL_DIR/suites/qml/probes/yt-music-inplace-episodes.qml" 60; then
  qp_assert "probe did not error" probe.error ""
  qp_assert "home cards captured" home.cardCount 48
  qp_assert "the mid-page target tile exists" home.targetFound true
  qp_assert "scroll captured mid-page" home.scrollBefore 100
  qp_assert "the tile menu offers Not interested" home.hasNotInterested true
  qp_assert "the tile collapses in place" home.targetCollapsed true
  qp_assert "the target delegate itself is kept" home.targetSameDelegate true
  qp_assert "every other delegate instance is kept" home.identityKept true
  qp_assert "scrollY is kept after the hide" home.scrollAfterHide 100
  qp_assert "the hidden key is set" home.hiddenKey true
  qp_assert "no home browse for the own write" home.browseUnchangedAfterHide true
  qp_assert "feedback sent the tile token" home.feedbackToken tokNIhome5
  qp_assert "undo is offered" home.undoOffered true
  qp_assert "undo restores the tile in place" home.targetRestored true
  qp_assert "delegates kept after undo" home.identityKeptAfterUndo true
  qp_assert "scrollY kept after undo" home.scrollAfterUndo 100
  qp_assert "no home browse for the undo" home.browseUnchangedAfterUndo true
  qp_assert "the tile menu offers Hide artist" home.hasHideArtist true
  qp_assert "hide-artist collapses its target" home.artistTargetCollapsed true
  qp_assert "other artists stay visible" home.artistOtherVisible true
  qp_assert "hide-artist undo restores the tile" home.artistTargetRestored true
  qp_assert "owned playlist trackCount before" pl.trackCountBefore 12
  qp_assert "playlist scroll captured" pl.scrollBefore 208
  qp_assert "the owned row offers Remove from playlist" pl.hasRemoveEntry true
  qp_assert "one visible row removed" pl.visibleCount 11
  qp_assert "trackCount decremented" pl.trackCountAfterRemove 11
  qp_assert "playlist scrollY kept after remove" pl.scrollAfterRemove 208
  qp_assert "the removed title is gone" pl.removedTitleGone true
  qp_assert "remove sent video and set ids" pl.lastRemove "ownedTrack5:SETowned000000000000000006"
  qp_assert "no detail browse for the own remove" pl.browseUnchangedAfterRemove true
  qp_assert "suggestion add buttons render" pl.suggestionButtons 2
  qp_assert "the suggestion appends to the open playlist" pl.appendedId sug-0
  qp_assert "the appended row carries the reply setVideoId" pl.appendedSetId SETadded000000000000000001
  qp_assert "trackCount incremented on add" pl.trackCountAfterAdd 12
  qp_assert "visible rows back to twelve" pl.visibleCountAfterAdd 12
  qp_assert "playlist scrollY kept after add" pl.scrollAfterAdd 208
  qp_assert "the suggestion row drops in place" pl.visibleSuggestions 1
  qp_assert "no detail browse for the own add" pl.browseUnchangedAfterAdd true
  qp_assert "browse delta after add" pl.browseDeltaAfterAdd 0
  qp_assert "applied marks consumed" pl.appliedLeft 0
  qp_assert "last browse after add" pl.lastBrowse "playlistSuggestions::"
  qp_assert "suggestions loaded for the playlist" pl.suggestionsForId "VLfake-owned"
  qp_assert "suggestions for id at open" pl.suggestionsForIdAtOpen "VLfake-owned"
  qp_assert "suggestions at open" pl.suggestionsAtOpen 2
  qp_assert "fake recorded the added set id" pl.lastAddedSetId SETadded000000000000000001
  qp_assert "podcast rows share one height" podcast.wrapHeights "84|84|84"
  qp_assert "podcast row implicit heights match" podcast.heights "84|84|84"
  qp_assert "no artist line repeats on episode rows" podcast.artistLinesHidden true
  qp_assert "show page line 2 is the date only" podcast.line2DateOnly true
  qp_assert "the show name never repeats on the show page" podcast.line2NoShow true
  qp_assert "partial progress bar shows" podcast.barVisible true
  qp_assert "progress bar is 3px" podcast.barHeight 3
  qp_assert "remaining time reads 17 min left" podcast.remaining true
  qp_assert "played row reads Played" podcast.playedText true
  qp_assert "played row hides the bar" podcast.playedBarHidden true
  qp_assert "unstarted row shows its description" podcast.descSnippet true
  qp_assert "search episode rows share one height" searchEp.heights "84|84|84"
  qp_assert "no artist line repeats in search episodes" searchEp.artistLinesHidden true
  qp_assert "search line 2 is date and show" searchEp.line2 true
  qp_assert "search partial bar shows" searchEp.barVisible true
  qp_assert "search remaining reads 17 min left" searchEp.remaining true
  qp_assert "search played row reads Played" searchEp.playedText true
  qp_assert "search unstarted row shows its description" searchEp.descSnippet true
else
  t_no "inplace-episodes probe completed" "$(qp_out | tail -40)"
fi

t_summary
