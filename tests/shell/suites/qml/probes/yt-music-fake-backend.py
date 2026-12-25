#!/usr/bin/env python3
"""Fake protocol-1 vb-app-yt-music socket backend for the residency probe.

Binds the unix socket path given as argv[1], speaks the ready
handshake + JSON-lines commands the frontend uses, and serves
deterministic paginated browse results:
  search:   8 pages x 100 items, pages overlap by 10 ids (dedupe
            pressure), unique ids search-0..search-729, tokens s2..s8
  playlist: 5 pages x 500 items, unique ids pl-0..pl-2499, tokens p2..p5
Test-only commands: `fakeDisablePlayback` publishes a `changed`
snapshot whose provider capabilities deny playback (as the InnerTube
provider does), and `fakeCounts` reports how many of each command
arrived, so the probe can prove gated intents never reach a backend.
Everything else answers ok with an empty result. No real daemon, no
live session contact: the suite points XDG_RUNTIME_DIR at a private
dir and this server owns that socket.

Wave-2 scripted surfaces, minimal but
contract-shaped so QML probes can drive the real controller:
  downloads: pre-seeded active/queued/failed/done jobs; `download`,
    `downloadCollection`, `downloads`, `downloadCancel`,
    `downloadRemove`; `downloadsChanged` events are emitted after the
    reply that caused them. Per-collection progress mirrors
    the real manager: `downloads{}` and every `downloadsChanged`
    carry `collections` keyed by browse id, computed live from the
    job lists (finished includes already-downloaded tracks).
    Helpers: `fakeDownloadProgress`, `fakeFinishDownload`,
    `fakeFailDownload`, `fakeBeginCollection` (preparing entry),
    `fakeEndCollection` (entry removed, the error path).
  lyrics: `lyrics{}` returns the scripted current-track state,
    `lyrics{title,...}` the on-demand sample, `lyricsSave` succeeds
    once and then answers code "exists" unless forced. Helpers:
    `fakeSetTrack` (snapshot track + loading lyrics), `fakeSetLyrics`
    (status + `lyricsChanged` event).
  errors: `fakeSetError` publishes error snapshot fields;
    `confirmContent`/`retryPlayback` clear a matching error and
    otherwise answer code "not-applicable".
    Wikipedia attribution.
  settingsGet/settingsSet mirror Service::settingsSet: the known
  key whitelist, the same coarse validation/messages, unknown keys
  rejected invalid-argument, success echoing {settings}.
  account: scripted signInAvailable, SAPISID validation with
  the real invalid-cookie message, verifying -> signedIn via the
  `fakeVerifySignIn` helper (plus `fakeInvalidateSignIn` /
  `fakeSetPersistence`), signOut, and library/history browse gated
  authentication-required until verified (`fakeBrowseCounts` logs
  browse kinds for request-suppression assertions).
"""
import base64
import json
import os
import socket
import struct
import sys
import time
import zlib

SNAPSHOT = {
    "state": "idle", "track": {}, "entryId": 0, "positionSec": 0,
    "durationSec": 0, "volume": 1.0, "muted": False,
    "shuffle": False, "repeat": "off",
    "queueRevision": 0, "queueLength": 0, "generation": 0,
    "seekable": False, "providerMode": "fixture", "authenticated": False,
    "lifecycle": "ready",
    "account": {"state": "signedOut", "authenticated": False,
                "persistence": "secret-service"},
    "capabilities": {"providerMode": "fixture", "account": "anonymous",
                     "signInAvailable": True, "authenticatedBrowse": False,
                     "privateLibrary": False, "historySync": False,
                     "libraryModification": False, "playback": True},
}

# scripted account: state machine mirrored into the snapshot
# by sync_account; ACCOUNT_PERSISTENCE is what signIn will report
# (the fakeSetPersistence helper flips it for the session-only UI).
ACCOUNT = {"state": "signedOut"}
ACCOUNT_PERSISTENCE = "secret-service"
LIKED_STATE = False
LIKED_ERROR = False
CREATED_PLAYLISTS = []
LAST_EDIT = {}
OWNED_PLAYLIST = {
    "id": "VLfake-owned", "title": "Fake Owned", "kind": "playlist",
    "description": "Fake owned description", "privacy": "private",
    "artworkUrl": "https://i.ytimg.com/fake-playlist-old.jpg",
}
# Mutable owned-playlist rows + history rows, so remove/move/delete
# writes change what later browses return (the real backend's cache
# invalidation in miniature). Each owned row carries the ids the
# writes target (videoId + setVideoId) and the structural actions a
# real owned playlist annotates its rows with.
OWNED_TRACK_ACTIONS = ["play", "playNext", "addToQueue", "startRadio",
                       "openArtist", "like", "addToPlaylist",
                       "removeFromPlaylist", "copyLink", "download"]
OWNED_TRACKS = [
    {"id": "ownedTrack0", "title": "Owned One", "artist": "Fake Artist",
     "album": "Fake Album", "durationSec": 180, "artworkUrl": "",
     "kind": "track", "setVideoId": "SETowned000000000000000001",
     "actions": list(OWNED_TRACK_ACTIONS)},
    {"id": "ownedTrack1", "title": "Owned Two", "artist": "Fake Artist",
     "album": "Fake Album", "durationSec": 181, "artworkUrl": "",
     "kind": "track", "setVideoId": "SETowned000000000000000002",
     "actions": list(OWNED_TRACK_ACTIONS)},
    {"id": "ownedTrack2", "title": "Owned Three", "artist": "Fake Artist",
     "album": "Fake Album", "durationSec": 182, "artworkUrl": "",
     "kind": "track", "setVideoId": "SETowned000000000000000003",
     "actions": list(OWNED_TRACK_ACTIONS)},
]
OWNED_DELETED = False
# When True, playlistEdit moves fail provider-unavailable (the
# reorder-revert probe) without mutating or broadcasting.
MOVE_ERROR = False
HISTORY_TRACK_ACTIONS = ["play", "playNext", "addToQueue", "startRadio",
                         "openArtist", "like", "addToPlaylist",
                         "removeFromHistory", "copyLink", "download"]
HISTORY_TRACKS = [
    {"id": "histTrack01", "title": "History One", "artist": "Fake Artist",
     "album": "", "durationSec": 188, "artworkUrl": "", "kind": "track",
     "feedbackToken": "histToken0000000000000001",
     "actions": list(HISTORY_TRACK_ACTIONS)},
    {"id": "histTrack02", "title": "History Two", "artist": "Fake Artist",
     "album": "", "durationSec": 188, "artworkUrl": "", "kind": "track",
     "feedbackToken": "histToken0000000000000002",
     "actions": list(HISTORY_TRACK_ACTIONS)},
    {"id": "histTrack03", "title": "History Three",
     "artist": "Fake Artist", "album": "", "durationSec": 188,
     "artworkUrl": "", "kind": "track",
     "feedbackToken": "histToken0000000000000003",
     "actions": list(HISTORY_TRACK_ACTIONS)},
]
LAST_REMOVE = []
LAST_MOVE = {}
LAST_DELETE_PLAYLIST_ID = ""
LAST_HISTORY_TOKENS = []
LAST_FEEDBACK_TOKEN = ""
LAST_ADDED_SET_ID = ""
ADDED_COUNTER = [0]
BROWSE_LOG = []
PAGES_LOG = []
TRACK_LOG = []
QUEUE_ENTRIES = []
EXPLORE_NO_LINKS = False
EXPLORE_LEGACY_RESULTS = False
ARTWORK_256_FAIL = False
ARTWORK_FAIL_ONCE = set()
ARTWORK_EMPTY_ONCE = set()
ARTWORK_DISCONNECT_ONCE = set()
ARTWORK_REQUEST_COUNTS = {}
ARTWORK_VANISHED = False
ARTWORK_VANISH_STALE_ONCE = False
HOME_FAIL_ONCE = False
CROSSFADE_FAIL_ONCE = False
LAST_PLAY = []
LAST_APPEND = {}
# Artificial browse latency (ms) so probes can observe loading
# skeletons; set via fakeSetBrowseDelay, single-threaded sleep.
BROWSE_DELAY_MS = 0

SEARCH_PAGES = [(0, 100), (90, 190), (180, 280), (270, 370),
                (360, 460), (450, 550), (540, 640), (630, 730)]
PLAYLIST_STEP = 500
PLAYLIST_PAGES = 5

SETTINGS = {
    "providerMode": "fixture",
    "qualityPolicy": "default",
    "trayEnabled": True,
    "downloadDir": "/fake/downloads",
    "downloadQuality": "best",
    "downloadLyrics": True,
    "downloadConcurrency": 2,
    "lyricsAuto": True,
    "lyricsSidecar": False,
    "sidebarLocked": False,
    "trayHintShown": False,
    "discordPresence": False,
    "songsOnly": False,
    "trackCacheMiB": 1024,
    "crossfadeSec": 0,
}
ARTWORK_DISK_BYTES = 1310720

LOCAL_ALBUM = "local-album:fixture"
LOCAL_ARTIST = "local-artist:fixture"
LOCAL_REQUESTS = []
LOCAL_TRACKS = [{
    "id": "local:fixture", "kind": "track", "title": "Local Song",
    "artist": "Local Artist", "album": "Local Album", "durationSec": 120,
    "path": "Local Artist/Local Song.opus", "local": True, "offline": True,
    "localAlbumId": LOCAL_ALBUM, "localArtistId": LOCAL_ARTIST,
    "actions": ["play", "openLocalAlbum", "openLocalArtist", "deleteLocal"],
}]
SNAPSHOT["network"] = "online"
# Full snapshot.actions availability map (src/actions.cpp): structural
# (Nothing) actions always available, playback/online/download actions
# available in the fake, account actions follow the verified session
# (sync_account rebuilds this on every account transition).
ACTION_NOTHING = ("open", "openArtist", "openAlbum", "openPodcast",
                  "openEpisode", "viewCredits", "copyLink",
                  "openLocalAlbum", "openLocalArtist", "deleteLocal")
ACTION_PLAYBACK = ("play", "playNext", "addToQueue")
ACTION_ONLINE = ("startRadio", "shuffle", "download")
ACTION_DOWNLOADS = ("removeDownload",)
ACTION_ACCOUNT = ("like", "dislike", "songLibrary", "saveToLibrary",
                  "addToPlaylist", "removeFromPlaylist", "editPlaylist",
                  "deletePlaylist", "createPlaylist", "subscribe",
                  "notInterested", "hideArtist", "saveEpisode",
                  "addSuggestion", "removeFromHistory")


def sync_actions(verified):
    actions = {}
    for name in ACTION_NOTHING + ACTION_PLAYBACK + ACTION_ONLINE \
            + ACTION_DOWNLOADS:
        actions[name] = {"available": True}
    for name in ACTION_ACCOUNT:
        if verified:
            actions[name] = {"available": True}
        else:
            actions[name] = {"available": False,
                             "reason": "sign-in-required"}
    SNAPSHOT["actions"] = actions


sync_actions(False)


def local_summary(scanning=False):
    count = len(LOCAL_TRACKS)
    return {"tracks": count, "albums": int(bool(count)), "bytes": count * 1024**2,
            "scanning": scanning}


def local_page(req):
    view = req.get("view", "tracks")
    target = req.get("target")
    path = req.get("path", "")
    info = local_summary()
    title = "Songs"
    items = list(LOCAL_TRACKS)
    if view == "albums" or view == "artists":
        kind = view[:-1]
        title = view.capitalize()
        items = [{"kind": kind, "id": LOCAL_ALBUM if kind == "album" else LOCAL_ARTIST,
                  "title": "Local " + kind.capitalize(), "local": True, "actions": ["open"]}]
    elif view == "album" or view == "artist":
        expected = LOCAL_ALBUM if view == "album" else LOCAL_ARTIST
        if target != expected:
            return None
        title = "Local " + view.capitalize()
    elif view == "folder":
        title = path or "Downloads"
        info["path"] = path
        if path:
            info["parent"] = ""
        else:
            items = [{"kind": "folder", "id": "Local Artist", "title": "Local Artist", "actions": ["open"]}]
    elif view == "search":
        query = req.get("query", "")
        title = query
        items = [item for item in items if query.casefold() in item["title"].casefold()]
    offset = req.get("offset", 0)
    limit = req.get("limit", 100)
    if view == "home":
        # Dynamic landing: album/artist cards plus the songs preview
        # (pagination rides the songs section, like the real backend).
        info["total"] = len(LOCAL_TRACKS)
        if offset + limit < len(LOCAL_TRACKS):
            info["nextOffset"] = offset + limit
        return {"kind": "local", "view": view, "title": "Local", "info": info,
                "sections": [
                    {"title": "Albums", "items": [
                        {"kind": "album", "id": LOCAL_ALBUM, "title": "Local Album",
                         "local": True, "actions": ["open"]}]},
                    {"title": "Artists", "items": [
                        {"kind": "artist", "id": LOCAL_ARTIST, "title": "Local Artist",
                         "local": True, "actions": ["open"]}]},
                    {"title": "Songs", "items": items[offset:offset + limit]},
                ]}
    info["total"] = len(items)
    if offset + limit < len(items):
        info["nextOffset"] = offset + limit
    return {"kind": "local", "view": view, "title": title, "info": info,
            "sections": [{"title": title, "items": items[offset:offset + limit]}]}

SAMPLE_LINES = [{"t": 0, "x": "Fake first line"},
                {"t": 4, "x": "Fake second line"}]
SAMPLE_LYRICS = {"source": "lrclib", "synced": True, "lines": SAMPLE_LINES,
                 "text": "Fake first line\nFake second line"}
LYRICS_CURRENT = {"trackId": "", "status": "idle"}
LYRICS_SAVED = False


def job(track_id, title, artist, state, progress, error=None, path=None):
    out = {"id": f"{track_id}-job", "trackId": track_id, "title": title,
           "artist": artist, "state": state, "progress": progress}
    if error is not None:
        out["error"] = error
    if path is not None:
        out["path"] = path
    return out


DL_ACTIVE = [job("fake-active-1", "Active Song", "Fake Artist",
                 "transferring", 0.4)]
DL_QUEUED = [job("fake-queued-1", "Queued Song", "Fake Artist",
                 "queued", 0)]
DL_FAILED = [job("fake-failed-1", "Failed Song", "Fake Artist", "failed", 0.25,
                 error={"code": "network-unavailable",
                        "message": "Fake transport failure",
                        "scope": "request", "retryable": True})]
DL_DONE = [job("fake-done-1", "Done Song", "Fake Artist", "done", 1,
               path="/fake/downloads/Fake Artist/Singles/Done Song.opus"),
           job("fake-done-2", "Done Song Two", "Fake Artist", "done", 1,
               path="/fake/downloads/Fake Artist/Singles/Done Song Two.opus")]


def dl_counts():
    return {"queued": len(DL_QUEUED), "active": len(DL_ACTIVE),
            "done": len(DL_DONE), "failed": len(DL_FAILED)}


def dl_find(track_id):
    for name, lst in (("active", DL_ACTIVE), ("queued", DL_QUEUED),
                      ("failed", DL_FAILED), ("done", DL_DONE)):
        for item in lst:
            if item["trackId"] == track_id:
                return name, lst, item
    return None, None, None


def dl_move(item, src, dst, state, progress=None):
    src.remove(item)
    item["state"] = state
    if progress is not None:
        item["progress"] = progress
    dst.append(item)


# collections: browseId -> {"trackIds": [...], "preparing": bool}.
COLLECTIONS = {}


def dl_collections():
    out = {}
    for browse_id, coll in COLLECTIONS.items():
        finished = failed = active = 0
        units = 0.0
        for track_id in coll["trackIds"]:
            name, _lst, item = dl_find(track_id)
            if name == "done":
                finished += 1
                units += 1
            elif name == "failed":
                failed += 1
                units += 1
            elif name in ("active", "queued"):
                active += 1
                units += item["progress"]
        total = len(coll["trackIds"])
        out[browse_id] = {"total": total, "finished": finished,
                          "failed": failed,
                          "preparing": coll["preparing"],
                          "running": coll["preparing"] or active > 0,
                          "progress": units / total if total else 0}
    return out


def emit_downloads(events, changed):
    events.append({"event": "downloadsChanged", "counts": dl_counts(),
                   "batch": dl_batch(), "collections": dl_collections(),
                   "changed": changed})


def dl_batch():
    counts = dl_counts()
    total = sum(counts.values())
    finished = counts["done"]
    failed = counts["failed"]
    units = finished + failed + sum(item["progress"] for item in DL_ACTIVE)
    return {"total": total, "finished": finished, "failed": failed,
            "running": finished + failed < total, "progress": units / total if total else 0}


def track(i, prefix):
    return {"id": f"{prefix}-{i}", "title": f"{prefix} {i}",
            "artist": "Fake", "album": "", "durationSec": 100,
            "artworkUrl": "", "kind": "track"}


def sync_account():
    state = ACCOUNT["state"]
    verified = state == "signedIn"
    SNAPSHOT["account"] = {"state": state, "authenticated": verified,
                           "persistence": ACCOUNT_PERSISTENCE}
    SNAPSHOT["authenticated"] = verified
    caps = SNAPSHOT.setdefault("capabilities", {})
    caps["account"] = "signed-in" if state in ("verifying", "signedIn") \
        else "anonymous"
    caps["authenticatedBrowse"] = verified
    caps["privateLibrary"] = verified
    caps["historySync"] = verified
    caps["libraryModification"] = verified
    caps["accountWrites"] = verified
    sync_actions(verified)
    if verified:
        SNAPSHOT["liked"] = LIKED_STATE
    else:
        SNAPSHOT.pop("liked", None)


def card(i, prefix, kind, label):
    return {"id": f"{prefix}-{i}", "title": f"{label} {i}",
            "artist": "Fake Artist", "album": "", "durationSec": 0,
            "artworkUrl": "", "kind": kind}


def browse(req):
    kind = req.get("kind", "home")
    cont = req.get("continuation", "") or ""
    if kind == "search":
        stype = str(req.get("searchType", "songs") or "songs")
        if stype == "videos":
            items = []
            for i in range(3):
                item = track(i, "vid")
                item["itemType"] = "video"
                items.append(item)
            return {"kind": "search", "title": "Search",
                    "sections": [{"title": "Videos", "items": items}],
                    "continuation": "", "source": "remote"}
        if stype == "episodes":
            items = []
            for i, prog in enumerate((45, 100, 0)):
                item = track(i, "searchep")
                item.update({
                    "id": f"searchep{i:05d}",
                    "title": f"Search Episode {i}",
                    "artist": "Fake Author", "durationSec": 1800,
                    "itemType": "episode", "videoType": "episode",
                    "date": "Dec 2, 2026", "podcast": "Fake Show",
                    "podcastId": "MPSPfakeShow00000001",
                    "episodeId": f"MPEDfakeEp{i:08d}",
                    "progress": prog,
                    "description": ("Search episode description "
                                    + str(i) + " with enough text "
                                    + "to elide at row width"),
                    "actions": ["play", "playNext", "addToQueue",
                                "openPodcast", "openEpisode", "like",
                                "addToPlaylist", "copyLink", "download"]})
                items.append(item)
            return {"kind": "search", "title": "Search",
                    "sections": [{"title": "Episodes", "items": items}],
                    "continuation": "", "source": "remote"}
        if stype in ("artists", "albums", "playlists"):
            label = {"artists": "Artist", "albums": "Album",
                     "playlists": "Playlist"}[stype]
            items = [card(i, f"fake-{stype}", stype[:-1], label)
                     for i in range(3)]
            return {"kind": "search", "title": "Search",
                    "sections": [{"title": label + "s", "items": items}],
                    "continuation": "", "source": "remote"}
        if stype == "all":
            # Real shape: the top-result card's section first (the
            # exact-match artist marked topResult, then its top
            # songs), then the typed shelves without repeating it.
            top_artist = {"kind": "artist",
                          "id": "UCfakeTopArtist000000001",
                          "title": "Fake Top Artist",
                          "subtitle": "Artist • 65.2M monthly audience",
                          "artist": "Fake Top Artist", "album": "",
                          "durationSec": 0,
                          "artworkUrl": "http://fake/top-artist.jpg",
                          "topResult": True,
                          "actions": ["open", "copyLink"]}
            top_songs = [track(0, "searchall"), track(1, "searchall")]
            for song in top_songs:
                song["artist"] = "Fake Top Artist"
                song["actions"] = ["play", "playNext", "addToQueue",
                                    "startRadio", "openArtist", "like",
                                    "addToPlaylist", "copyLink", "download"]
            return {"kind": "search", "title": "Search",
                    "sections": [
                        {"title": "",
                         "items": [top_artist] + top_songs},
                        {"title": "Artists",
                         "items": [card(0, "UCfake-artist", "artist", "Fake Artist")]},
                        {"title": "Albums",
                         "items": [card(0, "MPREfake-album", "album", "Fake Album")]}],
                    "continuation": "", "source": "remote"}
        page = 0 if not cont else int(cont[1:]) - 1
        if page >= len(SEARCH_PAGES):
            return {"sections": [], "continuation": ""}
        lo, hi = SEARCH_PAGES[page]
        items = [track(i, "search") for i in range(lo, hi)]
        if page == 0 and items:
            items[0]["playable"] = False
            items[0]["unavailableReason"] = "No playable media for this entry"
            items[0]["durationSec"] = 188
        nxt = f"s{page + 2}" if page + 1 < len(SEARCH_PAGES) else ""
        return {"kind": "search", "title": "Search",
                "sections": [{"title": "Results", "items": items}],
                "continuation": nxt, "source": "remote"}
    if kind == "home":
        # Paginated shelves, continuations scoped to the params
        # they were minted with (plain vs the chill chip).
        params = str(req.get("params", "") or "")
        chips = [{"title": "Chill", "params": "chipchill",
                  "selected": params == "chipchill",
                  "deselectParams": "chipoff"}]
        info = {"chips": chips}
        def shelf(title, lo):
            items = [track(i, "home") for i in range(lo, lo + 12)]
            # Recommendation-feedback fixtures for the in-place
            # probe: home-5 (first shelf) carries both tokens with
            # a unique artist; home-17 (second shelf) is the
            # hide-artist target with its own artist identity.
            for item in items:
                if item["id"] == "home-5":
                    item.update({
                        "artist": "Home Five Artist",
                        "artistId": "UChomeFiveArtist000000005",
                        "notInterestedToken": "tokNIhome5",
                        "notInterestedUndoToken": "tokNIhome5undo",
                        "hideArtistToken": "tokHideHome5",
                        "unhideArtistToken": "tokUnhideHome5",
                        "hideArtistLabel":
                            "Hide artist recommendations",
                        "actions": ["play", "playNext", "addToQueue",
                                    "startRadio", "openArtist", "like",
                                    "addToPlaylist", "copyLink",
                                    "download", "notInterested",
                                    "hideArtist"]})
                elif item["id"] == "home-17":
                    item.update({
                        "artist": "Hideable Artist",
                        "artistId": "UChomeHideArtist000000017",
                        "hideArtistToken": "tokHideHome17",
                        "unhideArtistToken": "tokUnhideHome17",
                        "hideArtistLabel":
                            "Hide artist recommendations",
                        "actions": ["play", "playNext", "addToQueue",
                                    "startRadio", "openArtist", "like",
                                    "addToPlaylist", "copyLink",
                                    "download", "hideArtist"]})
            return {"title": title, "items": items}
        if params == "chipchill":
            if not cont:
                return {"kind": "home", "title": "Home", "info": info,
                        "sections": [shelf("Chill shelf", 100)],
                        "continuation": "home-chill-2", "source": "remote"}
            if cont == "home-chill-2":
                return {"kind": "home", "title": "Home", "info": info,
                        "sections": [shelf("Chill more", 112)],
                        "continuation": "", "source": "remote"}
            return {"kind": "home", "title": "Home", "info": info,
                    "sections": [], "continuation": "", "source": "remote"}
        if not cont:
            return {"kind": "home", "title": "Home", "info": info,
                    "sections": [shelf("Home shelf", 0),
                                 shelf("Listen again", 12)],
                    "continuation": "home-plain-2", "source": "remote"}
        if cont == "home-plain-2":
            return {"kind": "home", "title": "Home", "info": info,
                    "sections": [shelf("Quick picks", 24)],
                    "continuation": "home-plain-3", "source": "remote"}
        if cont == "home-plain-3":
            return {"kind": "home", "title": "Home", "info": info,
                    "sections": [shelf("Forgotten favorites", 36)],
                    "continuation": "", "source": "remote"}
        return {"kind": "home", "title": "Home", "info": info,
                "sections": [], "continuation": "", "source": "remote"}
    if kind == "playlistSuggestions":
        cont = str(req.get("continuation", "") or "")
        bid = str(req.get("browseId", "") or "")
        bare = bid[2:] if bid.startswith("VL") else bid
        if cont:
            items = [track(3, "sug")]
            nxt = "sug-refresh-2"
        else:
            items = [track(0, "sug"), track(1, "sug")]
            nxt = "sug-refresh-1"
        return {"kind": "playlistSuggestions", "title": "Suggestions",
                "info": {"playlistId": bare},
                "sections": [{"title": "", "items": items}],
                "continuation": nxt, "source": "remote"}
    if kind == "playlist":
        if "empty" in str(req.get("browseId", "") or ""):
            return {"kind": "playlist", "title": "Fake Empty Playlist",
                    "info": {"editable": True, "privacy": "PRIVATE",
                             "description": "Fake empty description",
                             "actions": ["play", "download", "editPlaylist",
                                         "deletePlaylist", "copyLink"]},
                    "sections": [{"title": "Tracks", "items": []}],
                    "continuation": "", "source": "remote"}
        if "owned" in str(req.get("browseId", "") or ""):
            return {"kind": "playlist", "title": OWNED_PLAYLIST["title"],
                    "info": {"editable": True,
                             "privacy": OWNED_PLAYLIST["privacy"],
                             "description": OWNED_PLAYLIST["description"],
                             "artworkUrl": OWNED_PLAYLIST["artworkUrl"],
                             "libraryTarget": "VLfake-owned",
                             "trackCount": len(OWNED_TRACKS),
                             "inLibrary": True,
                             "actions": ["play", "download", "editPlaylist",
                                         "deletePlaylist", "copyLink"]},
                    "sections": [{"title": "Tracks",
                                  "items": [dict(t) for t in OWNED_TRACKS]}],
                    "continuation": "", "source": "remote"}
        page = 0 if not cont else int(cont[1:]) - 1
        lo = page * PLAYLIST_STEP
        items = [track(i, "pl") for i in range(lo, min(lo + PLAYLIST_STEP, 2500))]
        nxt = f"p{page + 2}" if page + 1 < PLAYLIST_PAGES else ""
        return {"kind": "playlist", "title": "Fake Playlist",
                "sections": [{"title": "Tracks", "items": items}],
                "continuation": nxt, "source": "remote"}
    if kind == "library":
        sub = req.get("sub", "liked")
        if sub == "liked":
            items = [track(i, "lik") for i in range(3)]
            # Distinct sortable fields for the details-mode probes.
            items[0].update({"artist": "Zed Artist", "album": "Zeta Album",
                             "durationSec": 300, "liked": False})
            items[1].update({"artist": "Amy Artist", "album": "Alpha Album",
                             "durationSec": 100, "liked": True,
                             "plays": 345000})
            items[2].update({"artist": "Bob Artist", "album": "Mid Album",
                             "durationSec": 200, "liked": False,
                             "plays": 9000000, "playsText": "9M plays"})
            title = "Liked songs"
        elif sub == "playlists":
            items = [card(i, "VLfake-playlist", "playlist", "Fake Playlist")
                     for i in range(2)]
            if not OWNED_DELETED:
                items.append({"id": "VLfake-owned", "kind": "playlist",
                              "title": OWNED_PLAYLIST["title"],
                              "artist": "Fake Artist", "album": "",
                              "durationSec": 0, "artworkUrl": ""})
            items.extend(CREATED_PLAYLISTS)

            title = "Playlists"
        elif sub == "albums":
            items = [card(i, "MPREfake-album", "album", "Fake Album")
                     for i in range(2)]
            title = "Albums"
        else:
            items = [card(i, "UCfake-artist", "artist", "Fake Artist")
                     for i in range(2)]
            title = "Artists"
        return {"kind": "library", "title": title,
                "info": {"actions": ["createPlaylist"]},
                "sections": [{"title": title, "items": items}],
                "continuation": "", "source": "remote"}
    if kind == "page":
        page_id = str(req.get("browseId", "") or req.get("id", ""))
        params = str(req.get("params", "") or "")
        if page_id == "FEmusic_explore":
            if EXPLORE_NO_LINKS:
                return {"kind": "page", "title": "Explore",
                        "sections": [{"title": "Trending",
                                      "items": [track(0, "trend"),
                                                track(1, "trend")]}],
                        "continuation": "", "source": "remote"}
            return {"kind": "page", "title": "Explore",
                    "sections": [
                        {"title": "Results" if EXPLORE_LEGACY_RESULTS else "Charts",
                         "more": {"kind": "page", "id": "FEmusic_charts"},
                         "items": [track(0, "chart"), track(1, "chart")]},
                        {"title": "New releases",
                         "more": {"kind": "page",
                                  "id": "FEmusic_new_releases"},
                         "items": [card(0, "MPREnew-album", "album",
                                        "New Album"),
                                   card(1, "MPREnew-album", "album",
                                        "New Album")]},
                        {"title": "Moods & genres",
                         "more": {"kind": "page",
                                  "id": "FEmusic_moods_and_genres"},
                         "items": [
                             {"id": "FEmusic_moods_and_genres_category",
                              "title": "Chill", "artist": "Fake Artist",
                              "album": "", "durationSec": 0, "artworkUrl": "",
                              "kind": "page", "params": "FAKECHILLPARAM"},
                             {"id": "FEmusic_moods_and_genres_category",
                              "title": "Focus", "artist": "Fake Artist",
                              "album": "", "durationSec": 0, "artworkUrl": "",
                              "kind": "page", "params": "FAKEFOCUSPARAM"}]}],
                    "continuation": "", "source": "remote"}
        if page_id == "FEmusic_charts":
            if cont == "charts2":
                items = []
                for rank in (4, 5):
                    item = track(rank, "chart")
                    item["rank"] = rank
                    items.append(item)
                return {"kind": "page", "title": "Charts",
                        "sections": [{"title": "Top songs", "items": items}],
                        "continuation": "", "source": "remote"}
            items = []
            for rank in (1, 2, 3):
                item = track(rank, "chart")
                item["rank"] = rank
                items.append(item)
            return {"kind": "page", "title": "Charts",
                    "sections": [{"title": "Top songs", "items": items}],
                    "continuation": "charts2", "source": "remote"}
        if page_id == "FEmusic_new_releases":
            return {"kind": "page", "title": "New releases",
                    "sections": [{"title": "Fresh albums",
                                  "items": [card(0, "MPREnew-album", "album",
                                                 "New Album"),
                                            card(1, "MPREnew-album", "album",
                                                 "New Album")]}],
                    "continuation": "", "source": "remote"}
        if page_id == "FEmusic_moods_and_genres":
            tiles = []
            for name, prm in (("Chill", "FAKECHILLPARAM"),
                              ("Focus", "FAKEFOCUSPARAM")):
                tiles.append({"id": "FEmusic_moods_and_genres_category",
                              "title": name, "artist": "Fake Artist",
                              "album": "", "durationSec": 0, "artworkUrl": "",
                              "kind": "page", "params": prm})
            return {"kind": "page", "title": "Moods & genres",
                    "sections": [{"title": "Moods", "items": tiles}],
                    "continuation": "", "source": "remote"}
        if page_id == "FEmusic_moods_and_genres_category":
            return {"kind": "page", "title": "Chill",
                    "sections": [
                        {"title": "Playlists",
                         "items": [card(0, "VLfake-playlist", "playlist",
                                        "Chill Playlist")]},
                        {"title": "Songs",
                         "items": [track(0, "chill"), track(1, "chill")]}],
                    "continuation": "", "source": "remote"}
        return {"kind": "page", "title": page_id, "sections": [],
                "continuation": "", "source": "remote"}
    if kind == "track":
        # track page: Up next rows + Related shelves, with a
        # one-step continuation so load-more reuse is probeable.
        vid = str(req.get("browseId", "") or "")
        if cont:
            return {"kind": "track", "title": "Fake Song",
                    "info": {"track": {"id": vid, "title": "Fake Song",
                                       "artworkUrl": "http://fake/art.jpg"}},
                    "sections": [{"title": "Up next",
                                  "items": [track(9, "next")]}],
                    "continuation": "", "source": "remote"}
        return {"kind": "track", "title": "Fake Song",
                "info": {"track": {"id": vid, "title": "Fake Song",
                                   "artist": "Fake Artist",
                                   "artworkUrl": "http://fake/art.jpg"}},
                "sections": [
                    {"title": "Up next",
                     "items": [track(7, "next"), track(8, "next")]},
                    {"title": "Related",
                     "items": [card(3, "MPRErel-album", "album",
                                    "Related Album"),
                               card(4, "UCrel-artist", "artist",
                                    "Related ArtistDTO")]}],
                "continuation": "trackp2", "source": "remote"}
    if kind == "artist":
        browse_id = str(req.get("browseId", "") or "")
        if "widebanner" in browse_id or "tallbanner" in browse_id:
            art = ("http://fake/banner-wide.jpg"
                   if "widebanner" in browse_id
                   else "http://fake/banner-tall.jpg")
            return {"kind": "artist", "title": "Fake Banner Artist",
                    "info": {"artworkUrl": art},
                    "sections": [
                        {"title": "Songs",
                         "items": [track(1, "alb"), track(2, "alb")]}],
                    "continuation": "", "source": "remote"}
        if "wiki" in browse_id:
            info = {"description": "Fake wiki biography.",
                    "descriptionSource": "wikipedia",
                    "descriptionUrl": "https://en.wikipedia.org/wiki/Fake_Artist",
                    "descriptionLicense": "CC BY-SA 4.0",
                    "monthlyListenersText": "1.2M monthly listeners",
                    "artworkUrl": "http://fake/banner.jpg"}
            return {"kind": "artist", "title": "Fake Wiki Artist",
                    "info": info,
                    "sections": [
                        {"title": "Songs",
                         "items": [track(1, "alb"), track(2, "alb")]}],
                    "continuation": "", "source": "remote"}
        if "nodesc" in browse_id:
            info = {"monthlyListenersText": "1.2M monthly listeners",
                    "artworkUrl": "http://fake/banner.jpg"}
        else:
            info = {"description": "Fake artist biography.\nSecond paragraph here.",
                    "descriptionSource": "youtube",
                    "monthlyListenersText": "1.2M monthly listeners",
                    "channelId": "UCfake-artist", "subscribed": False,
                    "artworkUrl": "http://fake/banner.jpg"}
        top_items = [track(1, "alb"), track(2, "alb")]
        top_items[0]["rank"] = 1
        top_items[1]["rank"] = 2
        return {"kind": "artist", "title": "Fake Artist", "info": info,
                "sections": [
                    {"title": "Songs", "items": top_items}],
                "continuation": "", "source": "remote"}
    if kind == "album" and str(req.get("browseId", "") or req.get("id", "")) == "MPREfake-discs":
        # Multi-disc album: YouTube numbers 1..5 across both discs;
        # albumDiscs below supplies the 3+2 layout.
        disc_items = [track(i, "disc") for i in range(5)]
        for i, item in enumerate(disc_items):
            item.update({"title": f"Disc Song {i + 1}", "artist": "Disc Artist",
                         "album": "Two Disc Album", "trackNumber": i + 1})
        return {"kind": "album", "title": "Two Disc Album",
                "info": {"artist": "Disc Artist", "artworkUrl": "", "trackCount": 5},
                "sections": [{"title": "", "items": disc_items}],
                "continuation": "", "source": "remote"}
    if kind == "album":
        # Backend order: the (untitled) track shelf first, then the
        # titled related-albums carousel — the frontend must keep
        # that order instead of flattening cards into the header.
        album_items = [track(1, "alb"), track(2, "alb")]
        album_items[0].update({"artist": "Zeta Artist",
                               "album": "Beta Album",
                               "durationSec": 200, "liked": False,
                               "trackNumber": 7, "plays": 2500000,
                               "playsText": "2.5M plays"})
        album_items[1].update({"artist": "Alpha Artist",
                               "album": "Alpha Album",
                               "durationSec": 50, "liked": True,
                               "trackNumber": 9, "plays": 1200000})
        return {"kind": "album", "title": "Fake Album",
                "info": {"artworkUrl": "http://fake/art.jpg",
                         "libraryTarget": "VLfake-album",
                         "inLibrary": False},
                "sections": [
                    {"title": "",
                     "items": album_items},
                    {"title": "Releases for you",
                     "items": [card(1, "MPRErel-album", "album", "Related Album"),
                               card(2, "MPRErel-album", "album", "Related Album")]}],
                "continuation": "", "source": "remote"}
    if kind == "podcast":
        def ep(i, prog):
            return {"id": f"podep{i:05d}", "kind": "track",
                    "title": f"Episode {i}", "artist": "Fake Author",
                    "album": "", "durationSec": 1800, "artworkUrl": "",
                    "itemType": "episode", "videoType": "episode",
                    "date": "Dec 1, 2026", "podcast": "Fake Show",
                    "podcastId": "MPSPfakeShow00000001",
                    "episodeId": f"MPEDfakeEp{i:08d}",
                    "progress": prog,
                    "description": ("Podcast episode description "
                                    + str(i) + " with enough text "
                                    + "to elide at row width"),
                    "actions": ["play", "playNext", "addToQueue",
                                "openEpisode", "like", "addToPlaylist",
                                "copyLink", "download"]}
        if cont:
            items = [ep(3, 0)]
            nxt = ""
        else:
            items = [ep(1, 45), ep(2, 100)]
            nxt = "podcast-cont-2"
        return {"kind": "podcast", "title": "Fake Show",
                "info": {"author": "Fake Author",
                         "description": "A fake show",
                         "artworkUrl": "",
                         "libraryTarget": "MPSPfakeShow00000001",
                         "inLibrary": False},
                "sections": [{"title": "Episodes", "items": items}],
                "continuation": nxt, "source": "remote"}
    if kind == "history":
        hist = [dict(t) for t in HISTORY_TRACKS]
        return {"kind": "history", "title": "History",
                "sections": [
                    {"title": "Today", "items": hist[:2]},
                    {"title": "Earlier", "items": hist[2:]}],
                "continuation": "", "source": "remote"}
    return {"kind": kind, "title": kind, "sections": [], "continuation": ""}


COUNTS = {}


def clear_error_fields():
    for key in ("error", "errorCode", "errorScope", "errorRetryable"):
        SNAPSHOT.pop(key, None)


def handle(conn):
    global LYRICS_SAVED, ACCOUNT_PERSISTENCE, BROWSE_DELAY_MS
    global LIKED_STATE, LIKED_ERROR, EXPLORE_NO_LINKS, EXPLORE_LEGACY_RESULTS
    global ARTWORK_256_FAIL, ARTWORK_VANISHED, ARTWORK_VANISH_STALE_ONCE
    global CROSSFADE_FAIL_ONCE, HOME_FAIL_ONCE, LAST_PLAY, LAST_APPEND
    global OWNED_DELETED, MOVE_ERROR, LAST_DELETE_PLAYLIST_ID
    global LAST_HISTORY_TOKENS, ARTWORK_DISK_BYTES
    global LAST_FEEDBACK_TOKEN, LAST_ADDED_SET_ID
    f = conn.makefile("rb")
    hello = {"event": "ready", "protocol": 1, "snapshot": SNAPSHOT}
    conn.sendall((json.dumps(hello) + "\n").encode())
    for line in f:
        try:
            req = json.loads(line)
        except Exception:
            continue
        cmd = req.get("cmd", "")
        rid = req.get("id")
        COUNTS[cmd] = COUNTS.get(cmd, 0) + 1
        if cmd == "browse":
            BROWSE_LOG.append((str(req.get("kind", "")), str(req.get("sub", "")),
                               str(req.get("searchType", ""))))
            if str(req.get("kind", "")) == "page":
                PAGES_LOG.append((str(req.get("browseId", "") or req.get("id", "")),
                                  str(req.get("params", "") or "")))
            if str(req.get("kind", "")) == "track":
                TRACK_LOG.append(str(req.get("browseId", "") or req.get("id", "")))
        events = []
        error = None
        disconnect_now = False
        if cmd == "signIn":
            cookie = str(req.get("cookie", "") or "")
            if "SAPISID" not in cookie and "__Secure-3PAPISID" not in cookie:
                error = {"code": "invalid-cookie",
                         "message": ("The cookie is not a valid session header "
                                     "(a SAPISID cookie is required).")}
                result = {}
            else:
                ACCOUNT["state"] = "verifying"
                sync_account()
                result = {"state": "verifying",
                          "persistence": ACCOUNT_PERSISTENCE}
                events.append({"event": "changed", "snapshot": SNAPSHOT})
        elif cmd == "signOut":
            ACCOUNT["state"] = "signedOut"
            sync_account()
            result = {"state": "signedOut"}
            events.append({"event": "changed", "snapshot": SNAPSHOT})
        elif cmd == "playlistCreate":
            if ACCOUNT["state"] != "signedIn":
                error = {"code": "authentication-required",
                         "message": "Sign in to modify your library."}
                result = {}
            elif not str(req.get("title", "")).strip():
                error = {"code": "invalid-argument",
                         "message": "playlistCreate needs a title."}
                result = {}
            else:
                n = len(CREATED_PLAYLISTS) + 1
                pid = "VLfake-created" if n == 1 else f"VLfake-created-{n}"
                CREATED_PLAYLISTS.append(
                    {"id": pid, "kind": "playlist",
                     "title": str(req.get("title")), "artist": "Fake Artist",
                     "album": "", "durationSec": 0, "artworkUrl": ""})
                events.append({"event": "libraryChanged",
                               "command": "playlistCreate",
                               "scopes": ["library:playlists"]})
                result = {"playlistId": pid,
                          "title": str(req.get("title"))}
        elif cmd == "setLiked":
            track_id = str(req.get("trackId", "") or "")
            liked_val = req.get("liked")
            if ACCOUNT["state"] != "signedIn":
                error = {"code": "authentication-required",
                         "message": "Sign in to modify your library."}
                result = {}
            elif track_id == "" or not isinstance(liked_val, bool):
                error = {"code": "invalid-argument",
                         "message": "setLiked needs a trackId and a boolean liked."}
                result = {}
            elif LIKED_ERROR:
                error = {"code": "provider-unavailable",
                         "message": "Liked songs are unavailable right now."}
                result = {}
            else:
                LIKED_STATE = liked_val
                SNAPSHOT["liked"] = liked_val
                result = {"trackId": track_id, "liked": liked_val}
                events.append({"event": "changed", "snapshot": SNAPSHOT})
        elif cmd == "fakeSetLiked":
            LIKED_STATE = req.get("value") is True
            if ACCOUNT["state"] == "signedIn":
                if req.get("value") is None:
                    SNAPSHOT.pop("liked", None)
                else:
                    SNAPSHOT["liked"] = LIKED_STATE
                events.append({"event": "changed", "snapshot": SNAPSHOT})
            result = {}
        elif cmd == "fakeSetLikedError":
            LIKED_ERROR = req.get("value") is True
            result = {}
        elif cmd == "fakeSetAccount":
            ACCOUNT["state"] = str(req.get("state", "signedOut"))
            sync_account()
            events.append({"event": "changed", "snapshot": SNAPSHOT})
            result = {}
        elif cmd == "fakeVerifySignIn":
            ACCOUNT["state"] = "signedIn"
            sync_account()
            events.append({"event": "changed", "snapshot": SNAPSHOT})
            result = {}
        elif cmd == "fakeInvalidateSignIn":
            ACCOUNT["state"] = "invalid"
            sync_account()
            events.append({"event": "changed", "snapshot": SNAPSHOT})
            result = {}
        elif cmd == "fakeSetPersistence":
            ACCOUNT_PERSISTENCE = str(req.get("value", "secret-service"))
            sync_account()
            events.append({"event": "changed", "snapshot": SNAPSHOT})
            result = {}
        elif cmd == "fakeSetBrowseDelay":
            BROWSE_DELAY_MS = int(req.get("value", 0) or 0)
            result = {}
        elif cmd == "fakeExploreNoLinks":
            EXPLORE_NO_LINKS = req.get("value") is True
            result = {}
        elif cmd == "fakeExploreLegacyResults":
            EXPLORE_LEGACY_RESULTS = req.get("value") is True
            result = {}
        elif cmd == "fakeBrowseCounts":
            result = {
                "library": sum(1 for k, _s, _t in BROWSE_LOG if k == "library"),
                "history": sum(1 for k, _s, _t in BROWSE_LOG if k == "history"),
                "artist": sum(1 for k, _s, _t in BROWSE_LOG if k == "artist"),
                "searchTypes": {
                    t: sum(1 for k, _s, st in BROWSE_LOG
                           if k == "search" and st == t)
                    for t in ("all", "songs", "videos", "artists", "albums",
                              "playlists")
                },
                "librarySubs": {
                    s: sum(1 for k, sb, _t in BROWSE_LOG
                           if k == "library" and sb == s)
                    for s in ("liked", "playlists", "albums", "artists",
                              "subscriptions")
                },
                "total": len(BROWSE_LOG),
                "track": len(TRACK_LOG),
                "lastTrackId": TRACK_LOG[-1] if TRACK_LOG else "",
                "delayMs": BROWSE_DELAY_MS,
                "pageRequests": len(PAGES_LOG),
                "lastPageParams": PAGES_LOG[-1][1] if PAGES_LOG else "",
                "lastPageId": PAGES_LOG[-1][0] if PAGES_LOG else "",
            }
        elif cmd == "fakeDisablePlayback":
            SNAPSHOT["capabilities"] = {
                "providerMode": "innertube", "anonymousBrowse": True, "search": True,
                "playback": False, "playbackReason": "no-authorized-source"}
            SNAPSHOT["providerMode"] = "innertube"
            events.append({"event": "changed", "snapshot": SNAPSHOT})
            result = {}
        elif cmd == "forceFetch":
            scopes = ["library:playlists", "library:albums", "library:artists",
                      "library:subscriptions", "library:podcasts",
                      "library:episodes", "library:newEpisodes",
                      "library:songs", "library:liked", "history", "home"]
            events.append({"event": "libraryChanged", "command": "forceFetch",
                           "scopes": scopes})
            result = {"cleared": True, "scopes": scopes}
        elif cmd == "libraryPlaylists":
            if ACCOUNT["state"] == "signedIn":
                items = [
                    {"kind": "playlist", "id": "VLPLlistOne00000001",
                     "title": "Chill", "artworkUrl": ""},
                    {"kind": "playlist", "id": "VLPLlistTwo00000001",
                     "title": "Workout", "artworkUrl": ""}]
                if not OWNED_DELETED:
                    items.append({"kind": "playlist",
                                  "id": OWNED_PLAYLIST["id"],
                                  "title": OWNED_PLAYLIST["title"],
                                  "artworkUrl": ""})
                result = {"state": "ready", "source": "network",
                          "items": items}
            else:
                result = {"state": "signedOut", "source": "none", "items": []}
        elif cmd == "albumDiscs":
            # Layout only for the exact album facts the page owns.
            ok = (req.get("browseId") == "MPREfake-discs" and req.get("title") == "Two Disc Album"
                  and req.get("artist") == "Disc Artist" and req.get("trackCount") == 5)
            result = {"browseId": req.get("browseId", ""), "discs": [3, 2] if ok else [],
                      "source": "musicbrainz"}
        elif cmd == "suggest":
            result = {"queries": ["ninajirachi live", "ninajirachi songs"],
                      "history": [{"query": "ninajirachi",
                                   "feedbackToken": "tokHist1"}],
                      "items": []}
        elif cmd == "suggestionRemove":
            result = {"processed": 1}
        elif cmd == "playlistEdit":
            if ACCOUNT["state"] != "signedIn":
                error = {"code": "authentication-required",
                         "message": "Sign in to modify your library."}
                result = {}
            elif MOVE_ERROR and isinstance(req.get("move"), dict):
                error = {"code": "provider-unavailable",
                         "message": "Fake move failure."}
                result = {}
            else:
                LAST_EDIT.clear()
                LAST_EDIT.update({
                    "playlistId": str(req.get("playlistId", "")),
                    "title": str(req.get("title", "")),
                    "description": str(req.get("description", "")),
                    "thumbnailPath": str(req.get("thumbnailPath", "")),
                    "privacy": str(req.get("privacy", "")),
                    "add": list(req.get("add") or []),
                })
                pid = str(req.get("playlistId", ""))
                remove = req.get("remove") or []
                if remove:
                    LAST_REMOVE.clear()
                    for entry in remove:
                        if isinstance(entry, dict):
                            LAST_REMOVE.append({
                                "videoId": str(entry.get("videoId", "")),
                                "setVideoId": str(
                                    entry.get("setVideoId", ""))})
                    gone = {e["setVideoId"] for e in LAST_REMOVE}
                    OWNED_TRACKS[:] = [t for t in OWNED_TRACKS
                                       if t["setVideoId"] not in gone]
                move = req.get("move") or {}
                if isinstance(move, dict) and move.get("setVideoId"):
                    LAST_MOVE.clear()
                    LAST_MOVE.update({
                        "setVideoId": str(move.get("setVideoId", "")),
                        "beforeSetVideoId": str(
                            move.get("beforeSetVideoId", ""))})
                    src = next((i for i, t in enumerate(OWNED_TRACKS)
                                if t["setVideoId"]
                                == LAST_MOVE["setVideoId"]), -1)
                    if src >= 0:
                        moved = OWNED_TRACKS.pop(src)
                        before = LAST_MOVE["beforeSetVideoId"]
                        dst = next((i for i, t in enumerate(OWNED_TRACKS)
                                    if t["setVideoId"] == before),
                                   len(OWNED_TRACKS))
                        OWNED_TRACKS.insert(dst, moved)
                if pid == OWNED_PLAYLIST["id"]:
                    for field in ("title", "description", "privacy"):
                        if field in req:
                            OWNED_PLAYLIST[field] = req[field]
                    if req.get("thumbnailPath"):
                        OWNED_PLAYLIST["artworkUrl"] = "https://i.ytimg.com/fake-banner-wide.jpg"
                bare = pid[2:] if pid.startswith("VL") else pid
                events.append({"event": "libraryChanged",
                               "command": "playlistEdit",
                               "scopes": [f"playlist:VL{bare}",
                                          "library:playlists"]})
                result = {"status": "STATUS_SUCCEEDED"}
                adds = req.get("add") or []
                if adds:
                    added = []
                    for vid in adds:
                        ADDED_COUNTER[0] += 1
                        set_id = ("SETadded"
                                  + f"{ADDED_COUNTER[0]:018d}")
                        added.append({"videoId": str(vid),
                                      "setVideoId": set_id})
                        LAST_ADDED_SET_ID = set_id
                        if bare in ("fake-owned", "ownedFixture01"):
                            OWNED_TRACKS.append({
                                "id": str(vid), "title": str(vid),
                                "artist": "Fake Artist",
                                "album": "Fake Album",
                                "durationSec": 180, "artworkUrl": "",
                                "kind": "track", "setVideoId": set_id,
                                "actions": list(OWNED_TRACK_ACTIONS)})
                    result["added"] = added
        elif cmd == "playlistDelete":
            if ACCOUNT["state"] != "signedIn":
                error = {"code": "authentication-required",
                         "message": "Sign in to modify your library."}
                result = {}
            else:
                LAST_DELETE_PLAYLIST_ID = str(req.get("playlistId", ""))
                pid = LAST_DELETE_PLAYLIST_ID
                if pid in (OWNED_PLAYLIST["id"],
                           OWNED_PLAYLIST["id"][2:]):
                    OWNED_DELETED = True
                bare = pid[2:] if pid.startswith("VL") else pid
                events.append({"event": "libraryChanged",
                               "command": "playlistDelete",
                               "scopes": [f"playlist:VL{bare}",
                                          "library:playlists"]})
                result = {}
        elif cmd == "historyRemove":
            if ACCOUNT["state"] != "signedIn":
                error = {"code": "authentication-required",
                         "message": "Sign in to modify your library."}
                result = {}
            else:
                LAST_HISTORY_TOKENS = [str(t) for t in
                                       (req.get("feedbackTokens") or [])]
                gone = set(LAST_HISTORY_TOKENS)
                before_count = len(HISTORY_TRACKS)
                HISTORY_TRACKS[:] = [t for t in HISTORY_TRACKS
                                     if t["feedbackToken"] not in gone]
                events.append({"event": "libraryChanged",
                               "command": "historyRemove",
                               "scopes": ["history"]})
                result = {"processed": before_count - len(HISTORY_TRACKS)}
        elif cmd == "fakeMoveError":
            MOVE_ERROR = req.get("value") is True
            result = {}
        elif cmd == "recommendationFeedback":
            if ACCOUNT["state"] != "signedIn":
                error = {"code": "authentication-required",
                         "message": "Sign in to modify your library."}
                result = {}
            else:
                LAST_FEEDBACK_TOKEN = str(req.get("feedbackToken", ""))
                events.append({"event": "libraryChanged",
                               "command": "recommendationFeedback",
                               "scopes": ["home"]})
                result = {"processed": 1}
        elif cmd == "fakeSeedOwned":
            count = int(req.get("count", 3) or 3)
            seeded = [dict(t) for t in OWNED_TRACKS[:3]]
            # Regenerate from the pristine first three shapes when
            # the list was mutated by an earlier phase in-process.
            base = [
                {"id": "ownedTrack0", "title": "Owned One",
                 "artist": "Fake Artist", "album": "Fake Album",
                 "durationSec": 180, "artworkUrl": "", "kind": "track",
                 "setVideoId": "SETowned000000000000000001",
                 "actions": list(OWNED_TRACK_ACTIONS)},
                {"id": "ownedTrack1", "title": "Owned Two",
                 "artist": "Fake Artist", "album": "Fake Album",
                 "durationSec": 181, "artworkUrl": "", "kind": "track",
                 "setVideoId": "SETowned000000000000000002",
                 "actions": list(OWNED_TRACK_ACTIONS)},
                {"id": "ownedTrack2", "title": "Owned Three",
                 "artist": "Fake Artist", "album": "Fake Album",
                 "durationSec": 182, "artworkUrl": "", "kind": "track",
                 "setVideoId": "SETowned000000000000000003",
                 "actions": list(OWNED_TRACK_ACTIONS)},
            ]
            seeded = base[:count] if count <= 3 else list(base)
            for i in range(3, count):
                seeded.append({
                    "id": f"ownedTrack{i}", "title": f"Owned {i + 1:02d}",
                    "artist": "Fake Artist", "album": "Fake Album",
                    "durationSec": 180 + i, "artworkUrl": "",
                    "kind": "track",
                    "setVideoId": f"SETowned{i + 1:018d}",
                    "actions": list(OWNED_TRACK_ACTIONS)})
            OWNED_TRACKS[:] = seeded
            OWNED_DELETED = False
            result = {}
        elif cmd == "fakeCounts":
            result = dict(COUNTS)
            result["lastEditTitle"] = LAST_EDIT.get("title", "")
            result["lastEditDescription"] = LAST_EDIT.get("description", "")
            result["lastEditThumbnailPath"] = LAST_EDIT.get("thumbnailPath", "")
            result["lastEditPlaylistId"] = LAST_EDIT.get("playlistId", "")
            result["lastEditAdd"] = ",".join(LAST_EDIT.get("add") or [])
            result["lastEditPrivacy"] = LAST_EDIT.get("privacy", "")
            result["lastRemove"] = ",".join(
                e["videoId"] + ":" + e["setVideoId"] for e in LAST_REMOVE)
            result["lastMoveSet"] = LAST_MOVE.get("setVideoId", "")
            result["lastMoveBefore"] = LAST_MOVE.get("beforeSetVideoId", "")
            result["lastDeletePlaylistId"] = LAST_DELETE_PLAYLIST_ID
            result["lastHistoryTokens"] = ",".join(LAST_HISTORY_TOKENS)
            result["ownedTrackIds"] = ",".join(
                t["id"] for t in OWNED_TRACKS)
            result["historyTrackIds"] = ",".join(
                t["id"] for t in HISTORY_TRACKS)
            result["lastFeedbackToken"] = LAST_FEEDBACK_TOKEN
            result["lastAddedSetId"] = LAST_ADDED_SET_ID
            result["browseCount"] = COUNTS.get("browse", 0)
            result["lastBrowse"] = ":".join(BROWSE_LOG[-1]) if BROWSE_LOG else ""
            result["artworkUrlRequests"] = dict(ARTWORK_REQUEST_COUNTS)
        elif cmd == "fakeSetError":
            SNAPSHOT["state"] = "error"
            SNAPSHOT["error"] = req.get("message", "Fake playback error")
            SNAPSHOT["errorCode"] = req.get("code", "provider-unavailable")
            SNAPSHOT["errorScope"] = req.get("scope", "provider")
            SNAPSHOT["errorRetryable"] = req.get("retryable", False) is True
            events.append({"event": "changed", "snapshot": SNAPSHOT})
            result = {}
        elif cmd == "fakeSetTrack":
            # Not "id": the transport's own request id owns that key.
            track_id = str(req.get("trackId", ""))
            SNAPSHOT["track"] = {
                "id": track_id, "title": req.get("title", "Fake Title"),
                "artist": req.get("artist", "Fake Artist"),
                "album": req.get("album", ""),
                "artistId": req.get("artistId", ""),
                "albumId": req.get("albumId", ""),
                "durationSec": req.get("durationSec", 100),
                "artworkUrl": req.get("artworkUrl", ""), "kind": "track"}
            if isinstance(req.get("artists"), list):
                SNAPSHOT["track"]["artists"] = req.get("artists")
            SNAPSHOT["state"] = "playing"
            SNAPSHOT["entryId"] = 1
            SNAPSHOT["durationSec"] = req.get("durationSec", 100)
            clear_error_fields()
            LYRICS_CURRENT["trackId"] = track_id
            LYRICS_CURRENT["status"] = "loading"
            LYRICS_CURRENT.pop("lyrics", None)
            events.append({"event": "changed", "snapshot": SNAPSHOT})
            events.append({"event": "lyricsChanged",
                           "trackId": track_id, "status": "loading"})
            result = {}
        elif cmd == "fakeSetLyrics":
            status = req.get("status", "ready")
            LYRICS_CURRENT["trackId"] = req.get(
                "trackId", LYRICS_CURRENT.get("trackId", ""))
            LYRICS_CURRENT["status"] = status
            event = {"event": "lyricsChanged",
                     "trackId": LYRICS_CURRENT["trackId"], "status": status}
            if status == "ready":
                if req.get("synced") is False:
                    sample = {"source": "lrclib", "synced": False,
                              "lines": [{"t": 0, "x": "Plain first line"},
                                        {"t": 0, "x": "Plain second line"}],
                              "text": "Plain first line\nPlain second line"}
                else:
                    sample = dict(SAMPLE_LYRICS)
                LYRICS_CURRENT["lyrics"] = sample
                event["lyrics"] = sample
            else:
                LYRICS_CURRENT.pop("lyrics", None)
            events.append(event)
            result = {}
        elif cmd == "fakeSetPosition":
            SNAPSHOT["positionSec"] = req.get("positionSec", 0)
            SNAPSHOT["state"] = "playing"
            events.append({"event": "changed", "snapshot": SNAPSHOT})
            result = {}
        elif cmd in ("fakeDownloadProgress", "fakeFinishDownload",
                     "fakeFailDownload"):
            track_id = str(req.get("trackId", ""))
            _name, lst, item = dl_find(track_id)
            result = {}
            if item is not None:
                if cmd == "fakeDownloadProgress":
                    progress = req.get("progress", item["progress"])
                    if lst is DL_QUEUED:
                        dl_move(item, DL_QUEUED, DL_ACTIVE, "transferring",
                                progress)
                    else:
                        item["state"] = "transferring"
                        item["progress"] = progress
                    emit_downloads(events, [{"trackId": track_id,
                                             "state": "transferring",
                                             "progress": progress}])
                elif cmd == "fakeFinishDownload":
                    if lst in (DL_ACTIVE, DL_QUEUED):
                        item["error"] = None
                        item.pop("error", None)
                        item["path"] = ("/fake/downloads/Fake Artist/Singles/"
                                        + item["title"] + ".opus")
                        dl_move(item, lst, DL_DONE, "done", 1)
                        emit_downloads(events, [{"trackId": track_id,
                                                 "state": "done",
                                                 "progress": 1}])
                else:
                    if lst in (DL_ACTIVE, DL_QUEUED):
                        item["error"] = {"code": "network-unavailable",
                                         "message": "Fake transport failure",
                                         "scope": "request",
                                         "retryable": True}
                        dl_move(item, lst, DL_FAILED, "failed",
                                item["progress"])
                        emit_downloads(events, [{"trackId": track_id,
                                                 "state": "failed",
                                                 "progress": item["progress"]}])
        elif cmd == "browse":
            if BROWSE_DELAY_MS > 0:
                time.sleep(BROWSE_DELAY_MS / 1000.0)
            bkind = str(req.get("kind", "home"))
            bsub = str(req.get("sub", ""))
            # Real order (service.cpp): invalid sub first, then the
            # verified-session gate, both before any cache/network.
            if bkind == "library" and bsub not in (
                    "liked", "playlists", "albums", "artists"):
                error = {"code": "invalid-argument",
                         "message": "Invalid read arguments."}
                result = {}
            elif bkind in ("library", "history") \
                    and ACCOUNT["state"] != "signedIn":
                error = {"code": "authentication-required",
                         "message": "Sign in to view your library and history."}
                result = {}
            elif bkind == "home" and HOME_FAIL_ONCE \
                    and str(req.get("continuation", "") or "") != "":
                HOME_FAIL_ONCE = False
                error = {"code": "provider-unavailable",
                         "message": "Fake home page failure"}
                result = {}
            else:
                result = browse(req)
        elif cmd == "snapshot":
            result = {"snapshot": SNAPSHOT}
        elif cmd == "fakeSeedQueue":
            QUEUE_ENTRIES.clear()
            for i, entry_track in enumerate(req.get("entries") or []):
                QUEUE_ENTRIES.append({"entryId": f"qe{i}", "queueIndex": i,
                                      "track": entry_track})
            result = {}
        elif cmd == "queueWindow":
            result = {"entries": QUEUE_ENTRIES, "revision": 1,
                      "length": len(QUEUE_ENTRIES),
                      "offset": req.get("offset", 0),
                      "currentEntryId": QUEUE_ENTRIES[0]["entryId"]
                      if QUEUE_ENTRIES else 0}
        elif cmd == "diagnostics":
            result = {"diagnostics": {
                "lifecycle": "ready", "state": SNAPSHOT.get("state", "idle"),
                "audioBackend": "pipewire",
                "artworkDiskBytes": ARTWORK_DISK_BYTES,
                "httpActive": 0, "httpQueued": 0,
                "trackCache": {"tracks": 3, "bytes": 5242880,
                               "budgetBytes": 1073741824, "fetching": False},
                "capabilities": SNAPSHOT.get("capabilities", {}),
                "categories": {"backend": "ok", "provider": "fixture",
                               "artwork": "ok", "ipc": "ok"}}}
        elif cmd == "cacheClear":
            ARTWORK_DISK_BYTES = 0
            result = {"cleared": True}
        elif cmd == "fakeClearTrack":
            SNAPSHOT.pop("track", None)
            SNAPSHOT["state"] = "idle"
            SNAPSHOT["positionSec"] = 0
            SNAPSHOT["durationSec"] = 0
            SNAPSHOT["queueLength"] = 0
            clear_error_fields()
            LYRICS_CURRENT["trackId"] = ""
            LYRICS_CURRENT["status"] = "idle"
            LYRICS_CURRENT.pop("lyrics", None)
            events.append({"event": "changed", "snapshot": SNAPSHOT})
            result = {}
        elif cmd == "fakeSetSnapshotDuration":
            SNAPSHOT["durationSec"] = req.get("value", 0)
            events.append({"event": "changed", "snapshot": SNAPSHOT})
            result = {}
        elif cmd == "setVolume":
            try:
                level = float(req.get("volume", req.get("value", 1.0)))
            except (TypeError, ValueError):
                level = 0.0
            SNAPSHOT["volume"] = max(0.0, min(1.0, level))
            if SNAPSHOT["volume"] > 0:
                SNAPSHOT["muted"] = False
            events.append({"event": "changed", "snapshot": SNAPSHOT})
            result = {}
        elif cmd == "setMuted":
            SNAPSHOT["muted"] = req.get("muted") is True
            events.append({"event": "changed", "snapshot": SNAPSHOT})
            result = {}
        elif cmd == "togglePlay":
            SNAPSHOT["state"] = ("paused" if SNAPSHOT.get("state") == "playing"
                                 else "playing")
            events.append({"event": "changed", "snapshot": SNAPSHOT})
            result = {}
        elif cmd == "playTracks":
            LAST_PLAY = req.get("tracks") or []
            start = int(req.get("startIndex", 0) or 0)
            if 0 <= start < len(LAST_PLAY):
                SNAPSHOT["track"] = LAST_PLAY[start]
                SNAPSHOT["state"] = "playing"
                SNAPSHOT["durationSec"] = LAST_PLAY[start].get("durationSec", 0)
                events.append({"event": "changed", "snapshot": SNAPSHOT})
            result = {}
        elif cmd == "queueAppend":
            LAST_APPEND = req.get("track") or {}
            result = {}
        elif cmd == "fakeLastPayload":
            result = {"play": LAST_PLAY, "append": LAST_APPEND}
        elif cmd == "fakeArtwork256Fail":
            ARTWORK_256_FAIL = req.get("value") is True
            result = {}
        elif cmd == "fakeHomeFailOnce":
            HOME_FAIL_ONCE = True
            result = {}
        elif cmd == "fakeCrossfadeFailOnce":
            CROSSFADE_FAIL_ONCE = True
            result = {}
        elif cmd == "fakeSetCrossfading":
            SNAPSHOT["crossfading"] = req.get("value") is True
            events.append({"event": "changed", "snapshot": SNAPSHOT})
            result = {}
        elif cmd == "fakeSetBuffering":
            SNAPSHOT["state"] = ("buffering" if req.get("value") is True
                                 else "paused")
            events.append({"event": "changed", "snapshot": SNAPSHOT})
            result = {}
        elif cmd == "fakeSetPlaybackState":
            SNAPSHOT["state"] = str(req.get("state", "paused") or "paused")
            events.append({"event": "changed", "snapshot": SNAPSHOT})
            result = {}
        elif cmd == "fakeArtworkFailOnce":
            ARTWORK_FAIL_ONCE.add(str(req.get("url", "") or ""))
            result = {}
        elif cmd == "fakeArtworkEmptyOnce":
            ARTWORK_EMPTY_ONCE.add(str(req.get("url", "") or ""))
            result = {}
        elif cmd == "fakeArtworkDisconnectOnce":
            ARTWORK_DISCONNECT_ONCE.add(str(req.get("url", "") or ""))
            result = {}
        elif cmd == "fakeDeleteArtwork":
            ARTWORK_VANISHED = True
            ARTWORK_VANISH_STALE_ONCE = True
            for path in (FAKE_ARTWORK_PATH, FAKE_ARTWORK_RESTORED_PATH,
                         FAKE_ARTWORK_STALE_PATH):
                try:
                    os.unlink(path)
                except OSError:
                    pass
            result = {}
        elif cmd == "artwork":
            url = str(req.get("url", "") or "")
            ARTWORK_REQUEST_COUNTS[url] = ARTWORK_REQUEST_COUNTS.get(url, 0) + 1
            if url in ARTWORK_DISCONNECT_ONCE:
                ARTWORK_DISCONNECT_ONCE.discard(url)
                disconnect_now = True
                result = {}
            elif url in ARTWORK_FAIL_ONCE:
                ARTWORK_FAIL_ONCE.discard(url)
                error = {"code": "artwork-unavailable",
                         "message": "Fake artwork failure"}
                result = {}
            elif url in ARTWORK_EMPTY_ONCE:
                ARTWORK_EMPTY_ONCE.discard(url)
                result = {}
            elif ARTWORK_256_FAIL and int(req.get("size", 0) or 0) >= 256:
                result = {}
            elif "vanish" in url and ARTWORK_VANISH_STALE_ONCE:
                ARTWORK_VANISH_STALE_ONCE = False
                result = {"path": FAKE_ARTWORK_STALE_PATH, "url": url,
                          "size": req.get("size", 0)}
            elif "vanish" in url and ARTWORK_VANISHED:
                try:
                    with open(FAKE_ARTWORK_RESTORED_PATH, "wb") as fh:
                        fh.write(_JPEG_1PX)
                    ARTWORK_VANISHED = False
                    result = {"path": FAKE_ARTWORK_RESTORED_PATH, "url": url,
                              "size": req.get("size", 0)}
                except OSError:
                    result = {}
            elif "vanish" in url and FAKE_ARTWORK_RESTORED_PATH \
                    and os.path.exists(FAKE_ARTWORK_RESTORED_PATH):
                result = {"path": FAKE_ARTWORK_RESTORED_PATH, "url": url,
                          "size": req.get("size", 0)}
            elif "banner-wide" in url:
                result = {"path": FAKE_BANNER_WIDE_PATH, "url": url,
                          "size": req.get("size", 0)}
            elif "banner-tall" in url:
                result = {"path": FAKE_BANNER_TALL_PATH, "url": url,
                          "size": req.get("size", 0)}
            elif "fake" in url:
                result = {"path": FAKE_ARTWORK_PATH, "url": url,
                          "size": req.get("size", 0)}
            else:
                result = {}
        elif cmd == "settingsGet":
            result = dict(SETTINGS)
        elif cmd == "settingsSet":
            # Whitelist + coarse validation mirroring the real
            # Service::settingsSet (service.cpp): known keys only,
            # same invalid-argument messages, {settings} echo on ok.
            skey = str(req.get("key", ""))
            sval = req.get("value")
            def reject(message):
                return {"code": "invalid-argument", "message": message}
            if skey == "providerMode":
                if sval not in ("fixture", "innertube"):
                    error = reject("providerMode must be fixture or innertube.")
                else:
                    SETTINGS[skey] = sval
            elif skey == "audioMode":
                if sval not in ("pipewire", "null", "null-fast"):
                    error = reject("unknown audioMode.")
                else:
                    SETTINGS[skey] = sval
            elif skey == "qualityPolicy":
                if sval not in ("default", "bandwidth-conscious"):
                    error = reject(
                        "qualityPolicy must be default or bandwidth-conscious.")
                else:
                    SETTINGS[skey] = sval
            elif skey == "trayEnabled":
                SETTINGS[skey] = sval if isinstance(sval, bool) else False
            elif skey in ("discordPresence", "songsOnly", "lyricsSidecar"):
                if not isinstance(sval, bool):
                    error = reject(f"{skey} must be a boolean.")
                else:
                    SETTINGS[skey] = sval
            elif skey == "crossfadeSec":
                if CROSSFADE_FAIL_ONCE:
                    CROSSFADE_FAIL_ONCE = False
                    error = reject(
                        "crossfadeSec must be a number of seconds from 0 (off) to 12.")
                elif isinstance(sval, bool) \
                        or not isinstance(sval, (int, float)) \
                        or not 0 <= sval <= 12:
                    error = reject(
                        "crossfadeSec must be a number of seconds from 0 (off) to 12.")
                else:
                    SETTINGS[skey] = round(float(sval) * 10) / 10
            elif skey == "trackCacheMiB":
                if type(sval) is not int or not 0 <= sval <= 16384:
                    error = reject("trackCacheMiB must be an integer from 0 (off) to 16384.")
                else:
                    SETTINGS[skey] = sval
            elif skey == "downloadDir":
                if (not isinstance(sval, str) or sval == ""
                        or not sval.startswith("/")):
                    error = reject("downloadDir must be an absolute path.")
                else:
                    SETTINGS[skey] = sval
            elif skey == "downloadQuality":
                if sval not in ("best", "bandwidth-conscious"):
                    error = reject(
                        "downloadQuality must be best or bandwidth-conscious.")
                else:
                    SETTINGS[skey] = sval
            elif skey == "recentSearches":
                if not isinstance(sval, list):
                    error = reject("recentSearches must be an array.")
                else:
                    clean = []
                    for entry in sval:
                        if len(clean) >= 24:
                            break
                        if isinstance(entry, str):
                            q = entry.strip()
                            if q:
                                clean.append(q[:200])
                        elif isinstance(entry, dict):
                            q = str(entry.get("q", "")).strip()
                            if not q:
                                continue
                            t = entry.get("t")
                            if t not in ("all", "songs", "videos", "artists",
                                         "albums", "playlists"):
                                t = "all"
                            clean.append({"q": q[:200], "t": t})
                    SETTINGS[skey] = clean
            elif skey == "playedEpisodes":
                if not isinstance(sval, list):
                    error = reject("playedEpisodes must be an array.")
                else:
                    clean = []
                    seen = set()
                    for entry in sval:
                        if len(clean) >= 500:
                            break
                        if not isinstance(entry, str):
                            continue
                        eid = entry.strip()
                        if not eid or len(eid) > 64 or eid in seen:
                            continue
                        seen.add(eid)
                        clean.append(eid)
                    SETTINGS[skey] = clean
            elif skey == "queuePanelShown":
                if not isinstance(sval, bool):
                    error = reject("queuePanelShown must be a boolean.")
                else:
                    SETTINGS[skey] = sval
            elif skey == "queuePanelWidth":
                if type(sval) is not int or not 360 <= sval <= 560:
                    error = reject("queuePanelWidth must be an integer from 360 to 560.")
                else:
                    SETTINGS[skey] = sval
            elif skey in ("downloadLyrics", "lyricsAuto", "sidebarLocked",
                          "trayHintShown"):
                if not isinstance(sval, bool):
                    error = reject(f"{skey} must be a boolean.")
                else:
                    SETTINGS[skey] = sval
            elif skey == "downloadConcurrency":
                if (isinstance(sval, bool) or not isinstance(sval, (int, float))
                        or sval < 1 or sval > 4 or sval != int(sval)):
                    error = reject(
                        "downloadConcurrency must be an integer from 1 to 4.")
                else:
                    SETTINGS[skey] = int(sval)
            else:
                error = reject("Unknown settings key.")
            result = {} if error is not None else {"settings": dict(SETTINGS)}
        elif cmd == "download":
            queued = 0
            skipped = []
            for item in req.get("tracks", []) or []:
                track_id = str(item.get("id", ""))
                if track_id == "":
                    skipped.append({"id": track_id,
                                    "reason": "missing-track-id"})
                    continue
                _name, _lst, existing = dl_find(track_id)
                if existing is not None:
                    reason = ("already-downloaded" if _name == "done"
                              else "already-queued")
                    skipped.append({"id": track_id, "reason": reason})
                    continue
                DL_QUEUED.append(job(track_id, item.get("title", track_id),
                                     item.get("artist", ""), "queued", 0))
                queued += 1
            result = {"queued": queued, "skipped": skipped}
            if queued > 0:
                changed = [{"trackId": entry["trackId"], "state": "queued",
                            "progress": 0}
                           for entry in DL_QUEUED[-queued:]]
                emit_downloads(events, changed)
        elif cmd == "fakeBeginCollection":
            COLLECTIONS[str(req.get("browseId", ""))] = {
                "trackIds": [], "preparing": True}
            emit_downloads(events, [])
            result = {}
        elif cmd == "fakeEndCollection":
            COLLECTIONS.pop(str(req.get("browseId", "")), None)
            emit_downloads(events, [])
            result = {}
        elif cmd == "downloadCollection":
            browse_id = str(req.get("browseId", ""))
            if browse_id == "":
                result = {"queued": 0,
                          "skipped": [{"id": "", "reason": "missing-browse-id"}]}
            else:
                # Real order: preparing while the list is gathered,
                # then the known tracks with their jobs queued.
                track_ids = [f"{browse_id}-track-{i}" for i in (1, 2)]
                COLLECTIONS[browse_id] = {"trackIds": [], "preparing": True}
                emit_downloads(events, [])
                queued = 0
                for i, track_id in enumerate(track_ids, 1):
                    _name, _lst, existing = dl_find(track_id)
                    if existing is None:
                        DL_QUEUED.append(job(track_id,
                                             f"Collection Song {i}",
                                             "Fake Artist", "queued", 0))
                        queued += 1
                COLLECTIONS[browse_id] = {"trackIds": track_ids,
                                          "preparing": False}
                result = {"queued": queued, "skipped": []}
                emit_downloads(events,
                               [{"trackId": track_id,
                                 "state": "queued", "progress": 0}
                                for track_id in track_ids])
        elif cmd == "downloads":
            offset = int(req.get("offset", 0) or 0)
            limit = int(req.get("limit", 100) or 100)
            result = {"counts": dl_counts(), "batch": dl_batch(),
                      "collections": dl_collections(),
                      "active": list(DL_ACTIVE), "queued": list(DL_QUEUED),
                      "failed": list(DL_FAILED),
                      "done": {"total": len(DL_DONE),
                               "items": DL_DONE[offset:offset + limit]}}
        elif cmd == "downloadCancel":
            track_id = req.get("trackId")
            changed = []
            if track_id:
                _name, lst, item = dl_find(str(track_id))
                if item is not None and lst in (DL_ACTIVE, DL_QUEUED):
                    lst.remove(item)
                    changed.append({"trackId": str(track_id),
                                    "state": "cancelled", "progress": 0})
            else:
                for item in list(DL_ACTIVE) + list(DL_QUEUED):
                    changed.append({"trackId": item["trackId"],
                                    "state": "cancelled", "progress": 0})
                DL_ACTIVE.clear()
                DL_QUEUED.clear()
            result = {}
            if changed:
                emit_downloads(events, changed)
        elif cmd == "downloadRemove":
            track_id = str(req.get("trackId", ""))
            _name, lst, item = dl_find(track_id)
            result = {}
            if item is not None:
                lst.remove(item)
                emit_downloads(events, [{"trackId": track_id,
                                         "state": "removed", "progress": 0}])
        elif cmd == "downloadRetry":
            target = req.get("trackId", "")
            retrying = [item for item in DL_FAILED if not target or target == item["trackId"]]
            for item in retrying:
                dl_move(item, DL_FAILED, DL_QUEUED, "queued", 0)
            result = {"queued": len(retrying)}
            emit_downloads(events, [{"trackId": item["trackId"], "state": "queued", "progress": 0}
                                    for item in retrying])
        elif cmd == "downloadsClear":
            removed = list(DL_DONE)
            DL_DONE.clear()
            if req.get("what") == "all":
                removed.extend(DL_FAILED)
                DL_FAILED.clear()
            result = {"cleared": len(removed)}
            emit_downloads(events, [{"trackId": item["trackId"], "state": "removed", "progress": 0}
                                    for item in removed])
        elif cmd == "localLibrary":
            LOCAL_REQUESTS.append({"view": req.get("view"), "target": req.get("target"),
                                   "id": rid, "path": req.get("path")})
            result = local_page(req)
            if result is None:
                error = {"code": "invalid-argument", "message": "Missing local collection target"}
        elif cmd == "fakeLocalRequests":
            result = {"requests": LOCAL_REQUESTS}
        elif cmd == "localRescan":
            result = local_summary(True)
            events.append({"event": "localLibraryChanged", "summary": local_summary()})
        elif cmd == "localDelete":
            LOCAL_TRACKS[:] = [item for item in LOCAL_TRACKS if item["id"] != req.get("trackId")]
            result = {}
            events.append({"event": "localLibraryChanged", "summary": local_summary()})
        elif cmd == "lyrics":
            if "title" in req:
                result = {"lyrics": dict(SAMPLE_LYRICS)}
            else:
                result = {"trackId": LYRICS_CURRENT.get("trackId", ""),
                          "status": LYRICS_CURRENT.get("status", "idle")}
                if result["status"] == "ready":
                    result["lyrics"] = dict(
                        LYRICS_CURRENT.get("lyrics", SAMPLE_LYRICS))
        elif cmd == "lyricsSave":
            if LYRICS_SAVED and req.get("force") is not True:
                error = {"code": "exists",
                         "message": "A lyrics file already exists"}
                result = {}
            else:
                LYRICS_SAVED = True
                result = {"path": ("/fake/downloads/Fake Artist/Singles/"
                                  "Fake Title.lrc")}
        elif cmd == "confirmContent":
            if SNAPSHOT.get("errorCode") == "content-confirmation-required":
                clear_error_fields()
                SNAPSHOT["state"] = "paused"
                events.append({"event": "changed", "snapshot": SNAPSHOT})
                result = {}
            else:
                error = {"code": "not-applicable",
                         "message": "No content confirmation is pending"}
                result = {}
        elif cmd == "retryPlayback":
            if SNAPSHOT.get("errorRetryable") is True:
                clear_error_fields()
                SNAPSHOT["state"] = "paused"
                events.append({"event": "changed", "snapshot": SNAPSHOT})
                result = {}
            else:
                error = {"code": "not-applicable",
                         "message": "This playback error cannot be retried"}
                result = {}
        else:
            result = {}
        if disconnect_now:
            try:
                conn.shutdown(socket.SHUT_RDWR)
            except OSError:
                pass
            return
        if error is not None:
            reply = {"id": rid, "ok": False, "error": error}
        else:
            reply = {"id": rid, "ok": True, "result": result}
        conn.sendall((json.dumps(reply) + "\n").encode())
        for event in events:
            conn.sendall((json.dumps(event) + "\n").encode())


def _png_bytes(width, height):
    # Minimal valid RGB PNG (solid rows compress to almost nothing):
    # decodable banner fixtures with known natural sizes.
    def chunk(tag, data):
        return (struct.pack(">I", len(data)) + tag + data
                + struct.pack(">I", zlib.crc32(tag + data) & 0xFFFFFFFF))
    ihdr = struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0)
    raw = b"".join(b"\x00" + b"\x40\x70\xa0" * width for _ in range(height))
    return (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", ihdr)
            + chunk(b"IDAT", zlib.compress(raw)) + chunk(b"IEND", b""))


# A real decodable 1x1 JPEG so Image.status reaches Ready in probes
# (placeholder-icon gating asserts against it). Written next to the
# socket at startup; the path is what artwork replies hand back.
FAKE_ARTWORK_PATH = ""
FAKE_ARTWORK_RESTORED_PATH = ""
FAKE_ARTWORK_STALE_PATH = ""
FAKE_BANNER_WIDE_PATH = ""
FAKE_BANNER_TALL_PATH = ""
_JPEG_1PX = base64.b64decode(
    "/9j/4AAQSkZJRgABAQEASABIAAD/2wBDAP//////////////////////////////////////////////////////////////////////////////////////2wBDAf//////////////////////////////////////////////////////////////////////////////////////wAARCAABAAEDASIAAhEBAxEB/8QAFAABAAAAAAAAAAAAAAAAAAAACf/EABQQAQAAAAAAAAAAAAAAAAAAAAD/xAAUAQEAAAAAAAAAAAAAAAAAAAAA/8QAFBEBAAAAAAAAAAAAAAAAAAAAAP/aAAwDAQACEQMRAD8AvwH/2Q==")


def main():
    global FAKE_ARTWORK_PATH, FAKE_ARTWORK_RESTORED_PATH, FAKE_ARTWORK_STALE_PATH
    global FAKE_BANNER_WIDE_PATH, FAKE_BANNER_TALL_PATH
    path = sys.argv[1]
    FAKE_ARTWORK_PATH = os.path.join(os.path.dirname(path), "fake-artwork.jpg")
    FAKE_ARTWORK_RESTORED_PATH = os.path.join(
        os.path.dirname(path), "fake-artwork-restored.jpg")
    FAKE_ARTWORK_STALE_PATH = os.path.join(
        os.path.dirname(path), "fake-artwork-stale.jpg")
    FAKE_BANNER_WIDE_PATH = os.path.join(os.path.dirname(path),
                                         "fake-banner-wide.png")
    FAKE_BANNER_TALL_PATH = os.path.join(os.path.dirname(path),
                                         "fake-banner-tall.png")
    try:
        with open(FAKE_ARTWORK_PATH, "wb") as fh:
            fh.write(_JPEG_1PX)
        with open(FAKE_ARTWORK_STALE_PATH, "wb") as fh:
            fh.write(_JPEG_1PX)
        with open(FAKE_BANNER_WIDE_PATH, "wb") as fh:
            fh.write(_png_bytes(1200, 800))
        with open(FAKE_BANNER_TALL_PATH, "wb") as fh:
            fh.write(_png_bytes(2000, 500))
    except OSError:
        FAKE_ARTWORK_PATH = "/fake/artwork.jpg"
        FAKE_ARTWORK_RESTORED_PATH = "/fake/artwork-restored.jpg"
        FAKE_ARTWORK_STALE_PATH = "/fake/artwork-stale.jpg"
        FAKE_BANNER_WIDE_PATH = "/fake/banner-wide.png"
        FAKE_BANNER_TALL_PATH = "/fake/banner-tall.png"
    os.makedirs(os.path.dirname(path), exist_ok=True)
    if os.path.exists(path):
        os.unlink(path)
    srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    srv.bind(path)
    srv.listen(4)
    while True:
        conn, _ = srv.accept()
        try:
            handle(conn)
        except Exception:
            pass
        finally:
            conn.close()


if __name__ == "__main__":
    main()
