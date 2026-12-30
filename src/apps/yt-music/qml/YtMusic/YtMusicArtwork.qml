pragma ComponentBehavior: Bound

import QtQml
import QtQuick
import "../Vibranium/Common/Core/collections/BoundedCache.js" as BoundedCache

// Artwork demand cache and enlarged-artwork overlay for YtMusicController.
//
// Ownership: this object is the single writer of the bounded LRU artwork
// path map, per-tier index, demand refs, failure backoff, retry timer,
// expanded overlay state and the coalesced flush queue. The controller
// aliases these properties so every card, header and panel binds to the
// same facts through one owner; the backend `artworkReady` event and
// `artwork{}` replies are the only external inputs, forwarded from the
// controller. Reads inside Image.source bindings stay pure (no writes,
// no touches), and arriving paths publish once per event-loop turn.
//
// Lifecycle: IPC goes through controller._call; backend reconnect
// re-requests wanted keys through _reRequestWantedArtwork. Cache clear
// calls _resetForCacheClear (on destruction, QtObject releases its timer
// automatically and retires pending callback effects on controller).
QtObject {
  id: artwork

  required property var controller

  // Enlarged artwork overlay (window-hosted, opened from the
  // playback bar's artwork): opening demands the large tier so the
  // enlarged view never waits on the bar's 128px thumbnail.
  property bool artworkExpanded: false
  // Which artwork the overlay shows (player bar vs a detail cover);
  // empty falls back to the current track's artwork.
  property string artworkExpandedUrl: ""

  property string _expandedArtUrl: ""

  function _setExpandedArtwork(url) {
    const u = String(url ?? "")
    if (u === artwork._expandedArtUrl) return
    if (artwork._expandedArtUrl !== "")
      artwork.releaseArtworkDemand(artwork._expandedArtUrl, 640)
    artwork._expandedArtUrl = u
    if (u !== "") artwork.ensureArtwork(u, 640)
  }

  function openArtwork() {
    if (controller.currentArtworkUrl === "") return
    artwork.artworkExpandedUrl = controller.currentArtworkUrl
    artwork._setExpandedArtwork(controller.currentArtworkUrl)
    artwork.artworkExpanded = true
  }

  function openArtworkUrl(url) {
    const u = String(url ?? "")
    if (u === "") return
    artwork.artworkExpandedUrl = u
    artwork._setExpandedArtwork(u)
    artwork.artworkExpanded = true
  }

  function closeArtwork() {
    artwork._setExpandedArtwork("")
    artwork.artworkExpanded = false
    artwork.artworkExpandedUrl = ""
  }
  // --- artwork demand cache (bounded LRU, retrying) --------------------------
  //
  // Demand-tracked: cards register want on ensureArtwork and
  // release on destruction/model change; a wanted key is never
  // evicted. Failures (error/empty reply, disconnect) schedule a
  // backoff retry (1s/4s/15s/60s cap) driven by ONE timer for the
  // earliest due key; reconnects re-request every wanted key;
  // artworkReady events fill wanted keys as a fallback. The cap is
  // 512 entries, least-recently-DEMANDED first (ensureArtwork and
  // stores touch; reads never do).
  //
  // artworkSourceForUrl is a read evaluated inside every card's
  // Image.source binding: it must not write anything. A read that
  // touched _artworkOrder made every card's binding depend on, and
  // then rewrite, the same list, so each arriving image re-ran every
  // other card's binding in a ping-pong that never settled (offscreen
  // repro: 60 cards x 60 replies, >25 s, versus instant without the
  // write); that was the multi-second whole-shell hang on page load.
  //
  // _artworkPaths is the one observable fact (card bindings depend on
  // it). Arriving paths are coalesced and published once per event
  // loop turn (_flushArtwork), so a burst of replies re-runs each card
  // binding once, not once per image. _artworkTiers (url -> cached
  // keys) is private bookkeeping updated in lockstep with every
  // _artworkPaths publication; reads go through it instead of
  // scanning every cached key.

  property var _artworkPaths: ({})
  property var _artworkTiers: ({})
  property var _artworkIncoming: ({})
  property bool _artworkFlushQueued: false
  property var _artworkPending: ({})
  property string _barArtUrl: ""
  property var _artworkOrder: []
  property var _artworkWanted: ({})
  property var _artworkFailed: ({})
  property var _artworkInvalidated: BoundedCache.create(512)
  readonly property int artworkCacheLimit: 512

  property Timer artworkRetryTimer: Timer {
    repeat: false
    onTriggered: artwork._artworkRetryDue()
  }

  function _artKey(url, size) {
    return String(Math.round(Number(size) || 96)) + ":" + String(url ?? "")
  }

  function _artUrlOfKey(key) {
    const text = String(key ?? "")
    const cut = text.indexOf(":")
    return cut >= 0 ? text.slice(cut + 1) : text
  }

  function _artTouch(key) {
    const order = artwork._artworkOrder.filter(function(k) { return k !== key })
    order.push(key)
    artwork._artworkOrder = order
  }

  // Pure read (see the block comment above): no writes, no touches.
  function artworkSourceForUrl(url, size) {
    const u = String(url ?? "")
    if (u === "") return ""
    const paths = artwork._artworkPaths
    const hit = paths[artwork._artKey(u, size)]
    if (hit !== undefined) return hit
    const bare = paths[u]
    if (bare !== undefined) return bare
    // Any cached tier for this URL beats a blank: a failed or
    // pruned exact-tier demand must not leave a header placeholder
    // sitting next to the same artwork already decoded at 80/128.
    const tiers = artwork._artworkTiers[u]
    if (tiers !== undefined) {
      for (let i = 0; i < tiers.length; i++) {
        const p = paths[tiers[i]]
        if (p !== undefined) return p
      }
    }
    return ""
  }

  // Publishes a new path map and keeps the url -> keys index in step.
  function _publishArtworkPaths(paths) {
    const tiers = {}
    for (const key of Object.keys(paths)) {
      const u = artwork._artUrlOfKey(key)
      if (tiers[u] === undefined) tiers[u] = []
      tiers[u].push(key)
    }
    artwork._artworkTiers = tiers
    artwork._artworkPaths = paths
  }

  function artworkSourceForTrack(track, size) {
    return track !== null && track !== undefined
      ? artwork.artworkSourceForUrl(track.artworkUrl, size) : ""
  }

  // Shared-kit artwork surface (qs.common.music): {key, url} reads
  // and demand registration keyed by "<edge>:<url>", matching the
  // cache keys _artKey already builds. Inputs are normalized
  // tracks, browse items, or {artworkUrl} wrappers — all carry the
  // URL the same way.
  function _artUrlOfInput(input) {
    if (input === null || input === undefined) return ""
    if (typeof input === "string") return input
    return String(input.artworkUrl ?? "")
  }

  function artworkFor(input, edge) {
    const u = artwork._artUrlOfInput(input)
    if (u === "") return { key: "", url: "" }
    const sz = Math.round(Number(edge) || 96)
    return { key: artwork._artKey(u, sz), url: artwork.artworkSourceForUrl(u, sz) }
  }

  function ensureArtworkFor(input, edge) {
    const u = artwork._artUrlOfInput(input)
    if (u === "") return ""
    const sz = Math.round(Number(edge) || 96)
    artwork.ensureArtwork(u, sz)
    return artwork._artKey(u, sz)
  }

  function _artParseKey(key, edge) {
    const text = String(key ?? "")
    const cut = text.indexOf(":")
    if (cut > 0) {
      const sz = Number(text.slice(0, cut))
      if (sz > 0) return { url: text.slice(cut + 1), size: Math.round(sz) }
    }
    return { url: text, size: Math.round(Number(edge) || 96) }
  }

  function releaseArtworkFor(key, edge) {
    const parsed = artwork._artParseKey(key, edge)
    if (parsed.url !== "") artwork.releaseArtworkDemand(parsed.url, parsed.size)
  }

  function invalidateArtworkFor(key, edge) {
    const parsed = artwork._artParseKey(key, edge)
    if (parsed.url !== "") artwork.invalidateArtwork(parsed.url, parsed.size)
  }

  function ensureArtwork(url, size) {
    const u = String(url ?? "")
    if (u === "" || controller.backend === null) return
    const sz = Math.round(Number(size) || 96)
    const key = artwork._artKey(u, sz)
    const previous = artwork._artworkWanted[key]
    if (previous !== undefined) previous.refs += 1
    else artwork._artworkWanted[key] = { url: u, size: sz, refs: 1 }
    if (artwork._artworkPaths[key] !== undefined) {
      artwork._artTouch(key)
      return
    }
    if (artwork._artworkPending[key] === true) return
    const failed = artwork._artworkFailed[key]
    if (failed !== undefined && Date.now() < failed.nextAt) {
      artwork._armArtworkRetry()
      return
    }
    artwork._fetchArtwork(key, u, sz)
  }

  function _fetchArtwork(key, url, size) {
    if (artwork._artworkPending[key] === true) return
    artwork._artworkPending[key] = true
    controller._call("artwork", { url: url, size: size },
      function(result) {
        delete artwork._artworkPending[key]
        const path = String(result?.path ?? "")
        if (path !== "") artwork._storeArtwork(key, path)
        else artwork._failArtwork(key)
      },
      function() {
        delete artwork._artworkPending[key]
        artwork._failArtwork(key)
      })
  }

  function _failArtwork(key) {
    if (artwork._artworkWanted[key] === undefined) return
    const attempts = (artwork._artworkFailed[key]?.attempts ?? 0) + 1
    const delays = [1000, 4000, 15000, 60000]
    const delay = delays[Math.min(attempts - 1, delays.length - 1)]
    const next = Object.assign({}, artwork._artworkFailed)
    next[key] = { at: Date.now(), nextAt: Date.now() + delay,
      attempts: attempts }
    artwork._artworkFailed = next
    artwork._armArtworkRetry()
  }

  function _armArtworkRetry() {
    let earliest = Infinity
    for (const key of Object.keys(artwork._artworkFailed)) {
      if (artwork._artworkWanted[key] === undefined) continue
      earliest = Math.min(earliest, artwork._artworkFailed[key].nextAt)
    }
    if (!isFinite(earliest)) {
      artworkRetryTimer.stop()
      return
    }
    artworkRetryTimer.interval = Math.max(50, earliest - Date.now())
    artworkRetryTimer.restart()
  }

  function _artworkRetryDue() {
    const now = Date.now()
    const next = Object.assign({}, artwork._artworkFailed)
    let changed = false
    for (const key of Object.keys(next)) {
      if (artwork._artworkWanted[key] === undefined
          || artwork._artworkPaths[key] !== undefined) {
        delete next[key]
        changed = true
        continue
      }
      if (next[key].nextAt > now) continue
      delete next[key]
      changed = true
      if (artwork._artworkPending[key] !== true) {
        const w = artwork._artworkWanted[key]
        artwork._fetchArtwork(key, w.url, w.size)
      }
    }
    if (changed) artwork._artworkFailed = next
    artwork._armArtworkRetry()
  }

  // Queues an arriving path; _flushArtwork publishes the whole burst
  // once per event loop turn (Qt.callLater coalesces).
  function _storeArtwork(key, path) {
    if (key === "" || path === "") return
    artwork._artworkIncoming[key] = path
    if (artwork._artworkFlushQueued) return
    artwork._artworkFlushQueued = true
    Qt.callLater(artwork._flushArtwork)
  }

  function _flushArtwork() {
    artwork._artworkFlushQueued = false
    const incoming = artwork._artworkIncoming
    artwork._artworkIncoming = ({})
    const keys = Object.keys(incoming)
    if (keys.length === 0) return
    const failed = Object.assign({}, artwork._artworkFailed)
    const paths = Object.assign({}, artwork._artworkPaths)
    const fresh = {}
    for (let i = 0; i < keys.length; i++) {
      delete failed[keys[i]]
      BoundedCache.remove(artwork._artworkInvalidated, keys[i])
      paths[keys[i]] = incoming[keys[i]]
      fresh[keys[i]] = true
    }
    // Recency: stored keys move to the back (one pass, no per-key filter).
    const order = artwork._artworkOrder.filter(function(k) { return fresh[k] !== true })
    for (let i = 0; i < keys.length; i++) order.push(keys[i])
    // Evict least-recently-demanded unwanted keys; wanted keys stay.
    let over = order.length - artwork.artworkCacheLimit
    const kept = []
    for (let i = 0; i < order.length; i++) {
      const k = order[i]
      if (over > 0 && artwork._artworkWanted[k] === undefined) {
        delete paths[k]
        over--
        continue
      }
      kept.push(k)
    }
    artwork._artworkFailed = failed
    artwork._artworkOrder = kept
    artwork._publishArtworkPaths(paths)
  }

  function releaseArtworkDemand(url, size) {
    const key = artwork._artKey(url, size)
    const want = artwork._artworkWanted[key]
    if (want === undefined) return
    want.refs -= 1
    if (want.refs > 0) return
    delete artwork._artworkWanted[key]
    if (artwork._artworkFailed[key] !== undefined) {
      delete artwork._artworkFailed[key]
      artwork._armArtworkRetry()
    }
  }

  // An Image that failed to load a remembered path (backend disk
  // eviction): drop it and re-request, at most once a minute per key.
  function invalidateArtwork(url, size) {
    const u = String(url ?? "")
    if (u === "") return
    const requestedKey = artwork._artKey(u, size)
    const stalePath = artwork.artworkSourceForUrl(u, size)
    if (stalePath === "") return
    const now = Date.now()
    if (now - (BoundedCache.get(artwork._artworkInvalidated, requestedKey) ?? 0) < 60000
        && artwork._artworkFailed[requestedKey] === undefined
        && artwork._artworkPaths[requestedKey] !== undefined) return
    // The Image may be showing a fallback tier (bare URL or another
    // size) rather than the requested key: drop every cache key for
    // this URL that resolves to the same dead file.
    const suffix = ":" + u
    const deadKeys = Object.keys(artwork._artworkPaths).filter(function(k) {
      return (k === u || k.endsWith(suffix))
        && artwork._artworkPaths[k] === stalePath
    })
    if (deadKeys.length === 0) return
    const wantedKeys = Object.keys(artwork._artworkWanted).filter(function(k) {
      return artwork._artworkWanted[k].url === u
    })
    const rateKeys = [requestedKey].concat(deadKeys, wantedKeys)
    for (let i = 0; i < rateKeys.length; i++) {
      const invalidatedAt = BoundedCache.get(artwork._artworkInvalidated, rateKeys[i])
      if (invalidatedAt !== undefined && now - invalidatedAt < 60000)
        return
    }
    const failed = Object.assign({}, artwork._artworkFailed)
    for (let i = 0; i < rateKeys.length; i++) {
      BoundedCache.put(artwork._artworkInvalidated, rateKeys[i], now)
      delete failed[rateKeys[i]]
    }
    artwork._artworkFailed = failed
    const paths = Object.assign({}, artwork._artworkPaths)
    for (let i = 0; i < deadKeys.length; i++) {
      delete paths[deadKeys[i]]
      delete artwork._artworkIncoming[deadKeys[i]]
    }
    artwork._publishArtworkPaths(paths)
    artwork._artworkOrder = artwork._artworkOrder.filter(function(k) {
      return deadKeys.indexOf(k) < 0
    })
    for (let i = 0; i < wantedKeys.length; i++) {
      const key = wantedKeys[i]
      if (artwork._artworkPaths[key] === undefined
          && artwork._artworkPending[key] !== true) {
        const w = artwork._artworkWanted[key]
        artwork._fetchArtwork(key, w.url, w.size)
      }
    }
  }

  function _reRequestWantedArtwork() {
    let failed = null
    for (const key of Object.keys(artwork._artworkWanted)) {
      if (artwork._artworkPaths[key] !== undefined
          || artwork._artworkPending[key] === true) continue
      if (artwork._artworkFailed[key] !== undefined) {
        if (failed === null)
          failed = Object.assign({}, artwork._artworkFailed)
        delete failed[key]
      }
      const w = artwork._artworkWanted[key]
      artwork._fetchArtwork(key, w.url, w.size)
    }
    if (failed !== null) artwork._artworkFailed = failed
  }

  function _onArtworkReady(url, size, path) {
    const u = String(url ?? "")
    const p = String(path ?? "")
    if (u === "" || p === "") return
    const key = artwork._artKey(u, size)
    if (artwork._artworkWanted[key] === undefined
        || artwork._artworkPaths[key] !== undefined) return
    delete artwork._artworkPending[key]
    artwork._storeArtwork(key, p)
  }

  // Reset every cached path and failure after cacheClear. Both the
  // browse cache and the artwork cache are cleared together; the
  // retry timer stops here so no stale backoff can refetch a key.
  function _resetForCacheClear() {
    artwork._artworkIncoming = ({})
    artwork._publishArtworkPaths(({}))
    artwork._artworkOrder = []
    artwork._artworkPending = ({})
    artwork._artworkFailed = ({})
    BoundedCache.clear(artwork._artworkInvalidated)
    artworkRetryTimer.stop()
  }
}
