#!/bin/bash

source "$(dirname "${BASH_SOURCE[0]}")/../../lib/lib.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/harness.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/qmlprobe.sh"

t_init "yt-music-browse-shelves" "Explore and Search All render headings and sortable track shelves"
require_qs

if qp_run "$TESTS_SHELL_DIR/suites/qml/probes/yt-music-browse-shelves.qml" 15; then
  qp_assert "Explore labels every group and keeps the backend title" explore.headings     "Browse|Albums|Moods & genres|Songs|Videos|Artists|Playlists|New albums & singles"
  qp_assert "Search All keeps derived and backend titles" search.headings "Songs|New albums & singles"
  qp_assert "both pages render Year and keep sort and selection local to the track shelf" details.ok true
  qp_assert "idle rows carry no live tooltips" list.rowToolTips 0
  qp_assert "rows carry the fading active background" list.activeBgPresent true
  qp_assert "hover play fills the order slot at entry height" list.hoverPlayRect true
  qp_assert "hover play rests faded out and inert" list.hoverPlayFadedOut true
  qp_assert "hover play carries the pointer cursor" list.hoverPlayCursor true
  qp_assert "feat artist segments carry their ids when linked" feat.segments "A One:linked|B Two:plain"
  qp_assert "unlinked feat segments stay clickable" feat.plainClickable true
  qp_assert "the artist row scrolls left to reveal later artists" feat.segRowShiftedLeft true
  qp_assert "clicking a feat artist opens their page" feat.pageAfterFeatClick detail
  qp_assert "the Home pill re-browses plain home" chips.homeParams "[]"
  qp_assert "tapping a mood chip re-browses home with its params" chips.selectParams chipchill
  qp_assert "tapping the selected chip leaves via deselectParams" chips.deselectParams chipfocusoff
  qp_assert "the clicked pill stays selected during the load" chips.selAfterSelect "true|false"
  qp_assert "deselecting clears every pill to Home" chips.selAfterDeselect "false|false"
  qp_assert "mood pills widen with the window" chips.scaledWider true
  qp_assert "mood pill labels are bold" chips.boldLabels true
  qp_assert "mood pill text grows with the window" chips.textScales true
  qp_assert "mood pill labels use black weight" chips.blackWeight true
  qp_assert "mood pill vertical padding is trimmed to match horizontal" chips.evenPadding true
  qp_assert "recent searches group into typed sections" recents.sections "Songs|Videos|Artists|Albums|Playlists|All"
  qp_assert "list sections render rows and collection sections render tiles" recents.rows 4
  qp_assert "collection-type recents render as tiles" recents.tiles 3
  qp_assert "the x removes its recent entry" recents.afterRemove "dababy|khruangbin|discovery|mix|live set|everything"
  qp_assert "tile submit restores its query" recents.submittedQuery khruangbin
  qp_assert "tile submit restores its recorded type" recents.submittedType artists
  qp_assert "recent searches checks pass" recents.ok true
  qp_assert "the long card title overflows its strip" card.longOverflow true
  qp_assert "the long card title rests at x=0 (hover scrolls it)" card.longX 0
  qp_assert "the short card title fits its strip" card.shortFits true
  qp_assert "the marquee holds, eases, cruises linear, eases, holds, and returns" card.marqueeProfileOk true
  qp_assert "opening a menu publishes its openness" menu.contextPublished true
  qp_assert "track menu carries the universal entries" menu.track "Play|Play next|Add to queue|Overwrite queue||Start radio|Go to artist||Like|Add to playlist||Copy link|Download"
  qp_assert "track menu entries carry shared-library icons" menu.trackIcons "play|skip-forward|list-music|replace||radio-tower|user-artist||heart|plus||link|download"
  qp_assert "share copies the item link" menu.sharedUrl "https://music.youtube.com/watch?v=fixtureZul1"
  qp_assert "album card menu carries collection entries" menu.album "Open|Play|Add to queue|Overwrite queue||Start radio|Go to artist||Add to library||Copy link|Download"
  qp_assert "artist card menu carries subscribe" menu.artist "Open||Subscribe||Copy link"
  qp_assert "signed-out library entry stays disabled" menu.saveDisabled true
  qp_assert "signed-out library entry explains why" menu.saveTip "Sign in in Settings to use this"
  qp_assert "track Start radio goes through the radio browse" menu.radioStarted true
  qp_assert "album Start radio resolves RDAMPL seed" menu.albumRadio true
  qp_assert "WP-37 menu entries ride along" menu.fancy "Play|Play next|Add to queue|Overwrite queue|Shuffle||Start radio|Go to artist|View credits|Go to podcast|Open episode||Like|Save for later|Add to playlist||Copy link|Download||Not interested|Hide artist recommendations"
  qp_assert "viewCredits opens the credits dialog state" menu.creditsOpened true
  qp_assert "credits groups carry their titles" menu.creditsGroup Vocals
  qp_assert "the credits dialog presents" menu.creditsDialogVisible true
  qp_assert "the credits dialog shows its heading" menu.creditsHeadingShown true
  qp_assert "the credits dialog takes explicit focus" credits.focused true
  qp_assert "closing credits returns focus to the page" credits.focusReturned true
  qp_assert "an open credits dialog blocks hover behind it" credits.hoverBlocked true
  qp_assert "closing credits releases the hover block" credits.hoverReleased true
  qp_assert "saveEpisode sends the episode save" menu.savedEpisode true
  qp_assert "notInterested sends its token" menu.notInterestedSent true
  qp_assert "notInterested removes the item locally" menu.itemRemoved true
  qp_assert "the toast offers Undo" menu.undoOffered true
  qp_assert "Undo replays the undo token" menu.undoCalled true
  qp_assert "hideArtist sends the hide token" menu.hideArtistSent true
  qp_assert "a deleted playlist hides in the library list" delete.hiddenInLibrary true
  qp_assert "an open library reloads past a deleted playlist" delete.segmentReloaded true
  qp_assert "a suggestion added to an empty playlist appears live" suggestAppendedToEmpty true
  qp_assert "the added suggestion row leaves the batch" suggestRowDropped true
  qp_assert "a just-added track offers remove-from-playlist" suggestAppendedRemovable true
  qp_assert "overwrite queue disables on an empty queue" menu.overwriteDisabledEmpty true
  qp_assert "overwrite queue explains the empty queue" menu.overwriteEmptyTip "Queue is empty"
  qp_assert "like from the menu flips the track state" menu.likedFromMenu true
  qp_assert "the cascade skips auto playlists" menu.cascadeSkipsAuto true
  qp_assert "a created playlist appears in the cascade live" menu.createdAppearsLive true
  qp_assert "a created playlist survives a raced segment reload" seg.liveAfterReload true
  qp_assert "a playlist menu offers delete" deleteMenu.hasEntry true
  qp_assert "delete opens the confirmation popup" deleteMenu.confirming true
  qp_assert "the confirmation dialog is visible" deleteMenu.dialogVisible true
  qp_assert "confirming sends the delete" deleteMenu.sent true
  qp_assert "the deleted playlist hides in place" deleteMenu.hiddenAfter true
  qp_assert "an own playlist offers no add-to-library entry" menu.ownNoSaveEntry true
  qp_assert "a saved playlist offers remove-from-library" menu.savedRemoveEntry true
  qp_assert "a saved playlist offers no delete entry" menu.savedNoDelete true
  qp_assert "a just-created playlist offers delete at once" menu.freshHasDelete true
  qp_assert "podcast page lists its episodes" podcast.episodes 2
  qp_assert "an MPSP id opens the podcast page however it was carried" podcast.routedFromArtist true
  qp_assert "podcast placeholder tracks artwork readiness" podcast.artFallbackMatches true
  qp_assert "episode rows render on the podcast page" podcast.rows 2
  qp_assert "partial episode shows remaining time" podcast.remaining "17 min left"
  qp_assert "finished episode shows Played" podcast.playedShown true
  qp_assert "finished episode hides the bar" podcast.playedBarHidden true
  qp_assert "episode progress bar renders on its row" podcast.progressBar true
  qp_assert "episode toggle starts unsaved" episode.saveLabelBefore "Save for later"
  qp_assert "episode toggle flips after save" episode.savedAfterClick "Saved for later"
  qp_assert "episodeSave sends the toggle" episode.saveSent true
  qp_assert "opening search focuses the field" search.focusedAtOpen true
  qp_assert "the searchbar matches the chip strip width" search.widthMatchesChips true
  qp_assert "a tap outside the field releases its focus" search.releasedOutside true
  qp_assert "a tap inside the field keeps its focus" search.keptInside true
  qp_assert "suggest lists history first, then queries" suggest.labels "ninajirachi|ninajirachi live|ninajirachi songs"
  qp_assert "history remove sends its token" suggest.removed true
  qp_assert "wheel boost targets the All flickable" wheel.targetIsAllFlick true
  qp_assert "wheel actually moves the All flickable" wheel.scrolledY 300
  qp_assert "the suggest panel falls wheel travel through to the page" wheel.fallthrough true
  qp_assert "recents follow the artists chip" recents.artistsOnly Artists
  qp_assert "per-chip empty state names the type" recents.emptyPodcasts true
  qp_assert "the remove button stacks above the row activation area" recents.removeOnTop true
  qp_assert "recent rows are compact" recents.rowCompact true
  qp_assert "recent list rows wrap into columns" recents.rowsWrap true
  qp_assert "scoped clear removes only that type" recents.afterScopedClear "dababy|discovery|mix|live set|everything"
  qp_assert "typing previews do not enter recents" recents.previewRecorded false
  qp_assert "a committed submit enters recents" recents.committedRecorded true
  qp_assert "opening a result commits its query" recents.openedRecorded true
  qp_assert "sign-in settling drops a stale explore landing" explore.clearedOnSignIn true
  qp_assert "context menu checks pass" menu.ok true
  qp_assert "search activation plays only the selected track" search.playedSingle true
  qp_assert "search activation appends the deduped radio continuation" search.radioAppended "fixtureZul1|fixtureRad2"
  qp_assert "non-search activation still queues the shown list" context.playedList "fixtureZul1|fixtureAlp1"
  qp_assert "a track without structural actions still gets universal entries" menu.bareTrack "Play|Play next|Add to queue|Overwrite queue||Start radio|Go to artist||Like|Add to playlist||Copy link|Download"
  qp_assert "queue rows drop Add and Overwrite queue" menu.queuedTrack "Play|Play next|Remove from queue||Start radio|Go to artist||Like|Add to playlist||Copy link|Download"
  qp_assert "Go to artist is suppressed on that artist's page" menu.onArtistPage "Play|Play next|Add to queue|Overwrite queue||Start radio||Like|Add to playlist||Copy link|Download"
  qp_assert "mix menu has no artist jump or download" menu.mix "Open|Play|Add to queue|Overwrite queue||Copy link"
  qp_assert "mix add-to-queue appends radio tracks" menu.mixQueued true
  qp_assert "downloaded track offers delete-from-device not Download" menu.downloadedTrack "Play|Play next|Add to queue|Overwrite queue||Start radio|Go to artist||Like|Add to playlist||Copy link|Delete from device"
  qp_assert "delete-from-device removes with file" menu.deletedFromDevice true
  qp_assert "add-to-playlist cascade lists the playlists" menu.cascade "Chill|Workout"
  qp_assert "cascade pick adds the track to that playlist" menu.addedToPlaylist true
else
  t_no "browse shelf probe completed" "$(qp_out | tail -15)"
fi

t_summary
