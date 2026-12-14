pragma Singleton

// qmllint disable signal-handler-parameters
import QtQml
import Quickshell
import Quickshell.Io
import qs.common
import "../collections/BoundedCache.js" as BoundedCache
import "AppIconProbe.js" as AppIconProbe

// App and window identity -> a loadable icon URL. This is the one place the
// two-step lookup lives: the shell's own themed asset set first
// (Icons.url, so a shipped glyph recolors with the palette), then the
// platform icon theme (Quickshell.iconPath, for every app the shell does
// not ship an icon for).
//
// Icons.url alone cannot serve this. It resolves only the SVGs its boot scan
// read from assets/icons and returns "" for anything else, and an arbitrary
// application is not a member of that set. Quickshell.iconPath alone would
// miss every glyph the shell does ship, because the shipped set is not
// installed into the user's icon theme. A caller needs both, in that order.
//
// Why the memo: the inputs are few and the callers are many. Every bar
// instance renders every workspace on every output, so the same dozen
// appIds are asked for once per output per repaint, and the platform lookup
// walks the icon theme on each miss. Keyed on the resolved inputs, so a
// caller that passes no fallback and one that passes an explicit generic
// cannot read each other's answer.
//
// Keyed on the raw name, the fallback and the tone, NOT on any theme state:
// the memo keeps the RESOLUTION (a shipped asset name or a platform URL), not
// the themed data URL. Icons.url re-runs on every call against the live palette,
// so a theme switch recolors a shipped glyph without invalidating the entry -
// and reading Theme.color there is what makes caller bindings depend on the
// palette and re-evaluate on a switch. Caching the data URL instead would pin
// the first palette's color into every entry (a dark-theme icon stays white
// after switching to a light theme).
//
// An app installed mid-session is the one case the platform leg cannot
// serve: Qt indexes the icon theme once per process and never refreshes it,
// so a package's icon stays invisible until the shell restarts, whatever
// this memo holds. A theme miss therefore queues the name for a filesystem
// probe (AppIconProbe: hicolor and pixmaps, where packages install). A hit
// replaces the cached miss and bumps `rev`, which every caller binding reads
// through url(), so the icon appears in place. A new desktop entry clears
// the probe's memory of earlier misses, so a name that had no icon before an
// install is looked for again after it.
Singleton {
  id: root

  readonly property string tag: "appIcons"

  // name + fallback + tone -> resolution descriptor: `{ asset: "<name>" }` for
  // a shipped glyph, `{ url: "<url>" }` for a platform icon, a file path or a
  // miss. The themed data URL is deliberately NOT stored here - it is rebuilt
  // through Icons.url on every call so it tracks the live palette. Mutated in
  // place for the reason BoundedCache documents: a caller binding calls url()
  // while it evaluates, so replacing this map would notify the very bindings
  // that are mid-evaluation and loop. Size and diagnostics are functions for
  // that same reason, not properties.
  //
  // Bounded at 128: a session's distinct window identities are counted in
  // tens (every app the user has open, plus the few that share a name with
  // a non-window surface). The bound covers every app that is open at once
  // with room to spare, so the steady state is all hits, and a bound is
  // what keeps a long-lived shell from accumulating an entry per app ever
  // seen.
  readonly property int urlCacheCap: 128
  property var _cache: BoundedCache.create(root.urlCacheCap)

  // Moved only when the filesystem probe changes an answer; url() reads it so
  // every caller binding re-evaluates then and at no other time.
  property int rev: 0
  // name -> file: URL the probe found. Read before queueing a probe, so a
  // resolved name never probes twice. Bounded by the names that ever missed
  // the theme AND have an icon on disk - a handful per session.
  property var _probeHits: Object.create(null)
  // name -> true for names probed with no result, so a genuinely iconless
  // window class costs one probe per desktop-entry change, not one per
  // repaint. Cleared when the application set changes.
  property var _probeMisses: Object.create(null)
  // name -> candidate list, waiting for the next probe run. Mutated in place
  // from inside caller bindings (see _cache for why that must not notify).
  property var _probeQueue: Object.create(null)
  property bool _probeScheduled: false
  // Cache keys whose entry is a theme miss (see _noteMiss).
  property var _missKeys: ({})

  // Resolved URL for one app or window identity, or "" when nothing
  // resolves. `fallback` is an optional icon name returned instead of ""
  // on a miss; without it a miss is "" so a caller can show a letter tile
  // or nothing rather than a broken texture. `colorKey` is an optional
  // palette key the shipped glyph is painted in, and "" and undefined are
  // the same leg of it: Icons.url paints foreground_0 by default but reads
  // "" as a real key and resolves Theme.color("") to #000000, so an absent
  // tone must reach it as undefined.
  function url(name, fallback, colorKey): string {
    // Read first, so a caller binding depends on it even when the name is
    // already cached: a probe hit moves it to re-run exactly these bindings.
    void root.rev
    const n = String(name ?? "").trim()
    if (n === "") return ""
    const fb = String(fallback ?? "")
    const tone = String(colorKey ?? "").trim()
    const key = tone === "" ? undefined : tone
    // NUL-separated, and NUL is the one character neither an app name, a theme
    // icon name nor a palette key can contain, so two inputs that differ in any
    // field always produce different keys. A plain separator would let
    // ("a-b", "") and ("a", "b") collide on one entry. The tone is a field of
    // its own because the resolved value depends on it: ("app", "", "red") must
    // not be served the entry cached for ("app", ""). Normalized to "" here so
    // "red" and " red " are one entry rather than two, and so the "" and
    // undefined spellings of "no tone" share the entry they both resolve to.
    const ck = n + "\u0000" + fb + "\u0000" + tone
    let resolved = BoundedCache.get(root._cache, ck)
    if (resolved === undefined) {
      resolved = root._resolve(n, fb, tone)
      BoundedCache.put(root._cache, ck, resolved)
      if (resolved.miss === true) root._noteMiss(ck)
    }
    // Regenerate the themed URL on every call. Icons.url keys its data URL on
    // the resolved palette hex, so a theme switch rebuilds a shipped glyph's
    // URL while the identity above stays cached; the Theme.color read inside
    // Icons.url is what binds every caller to Theme.colors so it re-evaluates
    // on that switch. Platform icons keep their own artwork and bypass this.
    return resolved.asset ? Icons.url(resolved.asset, key) : resolved.url
  }

  function _resolve(name, fallback, colorKey) {
    // A desktop entry may carry an absolute path or a file: URL as its
    // Icon= value rather than a theme name. Neither leg below can serve
    // one - Icons.url looks in the shipped set and iconPath looks in the
    // theme - so the path is its own answer. Both legs ignore `colorKey`: the
    // file is drawn exactly as it shipped, because a sender's own artwork is
    // not a glyph this shell recolors.
    if (name.startsWith("file:")) return { url: name }
    if (name.startsWith("/")) return { url: "file://" + name }
    // Icon themes and the shipped asset set both key on lower-case names,
    // but a window class is whatever the app's binary called itself
    // ("Firefox", "Code"), so each lookup is tried in lower case first and
    // in the original spelling second. The retry only ever adds a hit.
    const lower = name.toLowerCase()
    // Theme files are frequently mixed-case where senders are not:
    // "org.nicotine_plus.nicotine" arrives lower-case while the theme
    // ships "org.nicotine_plus.Nicotine", and neither spelling above can
    // see the other (theme lookup is case-sensitive). Each dot-separated
    // segment with an upper-cased first letter is therefore tried too -
    // the reverse-DNS TailCase convention - which turns that whole class
    // of miss into a hit instead of a provider warning per requesting
    // slot. Bounded by the segment count (names are short), memoized with
    // the entry, and the extra probes only ever add a hit.
    const cands = [lower]
    if (name !== lower) cands.push(name)
    const segs = name.split(".")
    for (let i = 0; i < segs.length; i++) {
      // Upper-case the first letter and any letter following a separator,
      // preserving each separator in place ("nicotine" -> "Nicotine",
      // "a-b_c" -> "A-B_C").
      const titled = segs[i].replace(/(^|[-_:+])([a-zA-Z])/g,
        (m, sep, ch) => sep + ch.toUpperCase())
      if (titled === segs[i]) continue
      const cand = segs.slice(0, i).join(".") + (i > 0 ? "." : "")
        + titled + (i + 1 < segs.length ? "." + segs.slice(i + 1).join(".") : "")
      if (cands.indexOf(cand) < 0) cands.push(cand)
    }
    // Icons.url resolves a palette key against the live palette, so a caller
    // passing a KEY stays correctly toned across a theme switch. undefined
    // rather than "" for the no-tone case: Icons.url reads "" as a key and
    // Theme.color("") is #000000, so an empty tone would paint the glyph
    // black instead of leaving it on the default foreground_0.
    const key = colorKey === "" ? undefined : colorKey
    // Probe the recolor once to pick the shipped asset; url() re-runs it on
    // the live palette for every served call, so the cached value holds only
    // the name that resolved and never a palette-specific data URL.
    for (const candidate of cands) {
      if (Icons.url(candidate, key) !== "") return { asset: candidate }
    }
    // The checked overload is the one that returns "" on a miss instead of
    // a missing-texture URL, so a caller can tell "no icon" from "icon".
    // Probed per candidate for the same case reason as above: a hit here
    // returns the plain URL, so a mixed-case theme file resolves without
    // ever reaching the fallback leg (and its load-time warning).
    for (const candidate of cands) {
      const hit = String(Quickshell.iconPath(candidate, true))
      if (hit !== "") return { url: hit }
    }
    // The theme missed. A file the probe already found is the answer;
    // otherwise queue one probe and serve the miss until it lands. `miss`
    // marks the entry so a probe hit or a new desktop entry can drop it.
    const found = root._probeHits[name]
    if (found !== undefined) return { url: found }
    root._queueProbe(name, cands)
    if (fallback !== "") return { url: String(Quickshell.iconPath(lower, fallback)), miss: true }
    return { url: "", miss: true }
  }

  // --- mid-session installs (see the header and AppIconProbe.js) ---

  function _queueProbe(name, cands) {
    if (root._probeMisses[name] === true || root._probeQueue[name] !== undefined
      || probeProc._asked.indexOf(name) >= 0) return
    root._probeQueue[name] = cands
    if (root._probeScheduled) return
    root._probeScheduled = true
    // Out of the caller's binding evaluation, and one run per batch: a
    // launcher open asks for every row in the same frame.
    Qt.callLater(root._startProbe)
  }

  function _startProbe() {
    root._probeScheduled = false
    if (probeProc.running) {
      // The queue is kept and drained when the run in flight exits.
      root._probeScheduled = true
      return
    }
    const names = Object.keys(root._probeQueue)
    if (names.length === 0) return
    const records = names.map(k => ({ key: k, cands: root._probeQueue[k] }))
    root._probeQueue = ({})
    const argv = AppIconProbe.argv(AppIconProbe.roots(
      Quickshell.env("XDG_DATA_HOME"), Quickshell.env("XDG_DATA_DIRS"), Paths.home), records)
    if (argv === null) {
      for (const k of names) root._probeMisses[k] = true
      return
    }
    probeProc._asked = names
    probeProc._found = ({})
    probeProc.command = argv
    probeProc.running = true
  }

  function _onProbed() {
    const found = probeProc._found
    let changed = false
    for (const k of probeProc._asked) {
      const url = found[k]
      if (url) {
        root._probeHits[k] = url
        changed = true
      } else {
        root._probeMisses[k] = true
      }
    }
    probeProc._asked = []
    if (changed) root._dropMisses(n => !!found[n])
    if (root._probeScheduled) Qt.callLater(root._startProbe)
  }

  // Drop the cached misses whose raw name passes `test` (every miss when
  // none is given) and move `rev`, so the bindings that served them resolve
  // again.
  function _dropMisses(test) {
    let dropped = false
    for (const ck of Object.keys(root._missKeys)) {
      if (test && !test(ck.substring(0, ck.indexOf("\u0000")))) continue
      delete root._missKeys[ck]
      if (BoundedCache.remove(root._cache, ck)) dropped = true
    }
    if (dropped) root.rev++
  }

  // Remember a cached miss by its cache key. Kept beside the cache rather
  // than read out of it, because a sweep is not a use and BoundedCache.get
  // would refresh recency. Keys the cache has since evicted are pruned once
  // the set outgrows the cache, so it stays bounded by the cache's own cap.
  function _noteMiss(ck) {
    root._missKeys[ck] = true
    const keys = Object.keys(root._missKeys)
    if (keys.length <= root.urlCacheCap) return
    for (const k of keys)
      if (!BoundedCache.has(root._cache, k)) delete root._missKeys[k]
  }

  Process {
    id: probeProc

    property var _asked: []
    property var _found: ({})

    stdout: SplitParser {
      onRead: data => {
        const rec = AppIconProbe.parseLine(data)
        if (rec !== null) probeProc._found[rec.key] = rec.url
      }
    }

    onExited: root._onProbed()
  }

  // A new or changed desktop entry is the signal that something was
  // installed: forget which names had no icon on disk and re-resolve every
  // cached miss, which queues a fresh probe for the ones still missing.
  Connections {
    target: DesktopEntries

    function onApplicationsChanged() {
      root._probeMisses = ({})
      root._dropMisses(null)
    }
  }

  // Live entry count of the URL cache. A function and not a property: the
  // map is mutated in place, so a binding over the count would evaluate
  // once against an empty cache and then report that number forever.
  function cacheSize() {
    return BoundedCache.size(root._cache)
  }

  // The bound as a fact rather than a claim. A count above zero is this
  // cache paying for its own ceiling, not an error.
  function diagnostics() {
    const cache = BoundedCache.diagnostics(root._cache)
    return {
      tag: root.tag,
      urlCacheSize: cache.size,
      urlCacheCap: cache.capacity,
      urlCacheHits: cache.hits,
      urlCacheMisses: cache.misses,
      urlCacheStores: cache.stores,
      urlCacheEvictions: cache.evictions
    }
  }
}
